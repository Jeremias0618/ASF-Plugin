#!/usr/bin/env pwsh
# Regression harness against the OFFICIAL trimmed ArchiSteamFarm single-file binary (no Steam accounts):
# 1) Extracts bundled assemblies from the official ASF executable (Windows PE or Linux ELF).
# 2) Audits EVERY TypeRef, MemberRef (methods/ctors with exact parameter types) and field reference of the
#    whole ASFBotSocial.dll metadata table (closures, async state machines and attribute ctors included)
#    against the official trimmed bundle. Any missing reference fails the run (blocks CI / release).
# 3) Loads ASFBotSocial.dll + official trimmed SteamKit2.dll/ArchiSteamFarm.dll and runs
#    simulated packet-dispatch, round-trip serialization, corrupt-packet exception isolation,
#    pending-request lifecycle, friends cache and HTML entity decoding tests.
param(
	[Parameter(Mandatory = $true)][string] $PluginDll,
	[Parameter(Mandatory = $true)][string] $OfficialAsfExecutable
)

$ErrorActionPreference = "Stop"

$PluginDll = (Resolve-Path -LiteralPath $PluginDll).Path
$OfficialAsfExecutable = (Resolve-Path -LiteralPath $OfficialAsfExecutable).Path

if (-not (Test-Path -LiteralPath $PluginDll)) {
	throw "Plugin DLL not found: $PluginDll"
}
if (-not (Test-Path -LiteralPath $OfficialAsfExecutable)) {
	throw "Official ASF executable not found: $OfficialAsfExecutable"
}

Write-Host "Handler regression check: plugin=$PluginDll officialAsf=$OfficialAsfExecutable"

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("asf-handler-smoke-" + [guid]::NewGuid().ToString("n"))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
	Push-Location $work
	dotnet new console -n HandlerSmoke -f net11.0 --force | Out-Null
	Set-Location (Join-Path $work "HandlerSmoke")
	dotnet add package System.Reflection.MetadataLoadContext --version 10.0.0 | Out-Null

	@'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Immutable;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.Metadata.Ecma335;
using System.Reflection.PortableExecutable;
using System.Runtime.Loader;
using System.Text;
using System.Threading.Tasks;

static class Program {
	private static readonly byte[] BundleSignature = [
		0x8b, 0x12, 0x02, 0xb9, 0x6a, 0x61, 0x20, 0x38,
		0x72, 0x7b, 0x93, 0x02, 0x14, 0xd7, 0xa0, 0x32,
		0x13, 0xf5, 0xb9, 0xe6, 0xef, 0xae, 0x33, 0x18,
		0xee, 0x3b, 0x2d, 0xce, 0x24, 0xb3, 0x6a, 0xae,
	];

	static async Task<int> Main(string[] args) {
		if (args.Length != 3) {
			Console.Error.WriteLine("Usage: HandlerSmoke <plugin.dll> <official-asf-exe> <extract-dir>");
			return 2;
		}

		string pluginPath = Path.GetFullPath(args[0]);
		string asfExePath = Path.GetFullPath(args[1]);
		string bundleDir = Path.GetFullPath(args[2]);
		Directory.CreateDirectory(bundleDir);

		int extracted = ExtractSingleFileBundle(asfExePath, bundleDir);
		Console.WriteLine($"OK: extracted {extracted} files from official ASF single-file bundle");

		string trimmedSk2 = Path.Combine(bundleDir, "SteamKit2.dll");
		if (!File.Exists(trimmedSk2)) {
			Console.Error.WriteLine("FAIL: SteamKit2.dll not found in official ASF bundle");
			return 1;
		}

		int metadataErrors = VerifyTrimmedMetadata(pluginPath, bundleDir);
		if (metadataErrors > 0) {
			Console.Error.WriteLine($"FAIL: {metadataErrors} missing/trimmed host reference(s) detected in ASFBotSocial.dll");
			return 1;
		}
		Console.WriteLine("OK: 0 trimmed/missing TypeRefs, MemberRefs or fields in the whole ASFBotSocial.dll");

		await RunSimulatedHandlerTestsAsync(pluginPath, bundleDir).ConfigureAwait(false);
		Console.WriteLine("OK: simulated SteamKit2 packet dispatch, round-trip stats, exception isolation, and pending-request cleanup passed");

		RunFriendsCacheTests(pluginPath, bundleDir);
		Console.WriteLine("OK: friends cache (full/incremental list, persona state, clan filter, corrupt packet, reset) passed");

		RunHtmlEntitiesTests(pluginPath, bundleDir);
		Console.WriteLine("OK: HtmlEntities.Decode parity cases passed");
		return 0;
	}

	private static int ExtractSingleFileBundle(string exePath, string outDir) {
		byte[] data = File.ReadAllBytes(exePath);
		int sigIndex = data.AsSpan().IndexOf(BundleSignature);
		if (sigIndex < 8) {
			throw new InvalidDataException("Single-file .NET bundle signature not found in " + exePath);
		}

		long headerOffset = BitConverter.ToInt64(data, sigIndex - 8);
		int pos = checked((int) headerOffset);
		uint major = BitConverter.ToUInt32(data, pos); pos += 4;
		uint minor = BitConverter.ToUInt32(data, pos); pos += 4;
		int numFiles = BitConverter.ToInt32(data, pos); pos += 4;
		_ = Read7BitString(data, ref pos); // bundle ID

		if (major >= 2) {
			pos += 16 + 16 + 8; // depsJson + runtimeconfigJson + flags
		}

		int count = 0;
		for (int i = 0; i < numFiles; i++) {
			long offset = BitConverter.ToInt64(data, pos); pos += 8;
			long size = BitConverter.ToInt64(data, pos); pos += 8;
			long compressedSize = 0;
			if (major >= 6) {
				compressedSize = BitConverter.ToInt64(data, pos); pos += 8;
			}
			_ = data[pos++]; // file type
			string relPath = Read7BitString(data, ref pos);

			string dest = Path.Combine(outDir, relPath.Replace('/', Path.DirectorySeparatorChar));
			Directory.CreateDirectory(Path.GetDirectoryName(dest)!);

			if (compressedSize > 0) {
				using MemoryStream src = new(data, checked((int) offset), checked((int) compressedSize), writable: false);
				using DeflateStream deflate = new(src, CompressionMode.Decompress);
				using FileStream dst = File.Create(dest);
				deflate.CopyTo(dst);
			} else {
				using FileStream dst = File.Create(dest);
				dst.Write(data, checked((int) offset), checked((int) size));
			}
			count++;
		}

		return count;
	}

	private static string Read7BitString(byte[] buf, ref int pos) {
		int length = 0;
		int shift = 0;
		while (true) {
			byte b = buf[pos++];
			length |= (b & 0x7F) << shift;
			if ((b & 0x80) == 0) break;
			shift += 7;
		}
		string s = Encoding.UTF8.GetString(buf, pos, length);
		pos += length;
		return s;
	}

	private static int VerifyTrimmedMetadata(string pluginPath, string bundleDir) {
		List<string> dlls = Directory.GetFiles(bundleDir, "*.dll").ToList();
		dlls.Add(pluginPath);

		using MetadataLoadContext mlc = new(new PathAssemblyResolver(dlls), "System.Private.CoreLib");
		Dictionary<string, Assembly> asmByName = new(StringComparer.OrdinalIgnoreCase);
		foreach (string dll in Directory.GetFiles(bundleDir, "*.dll")) {
			try {
				Assembly a = mlc.LoadFromAssemblyPath(dll);
				if (a.GetName().Name is { } n) asmByName[n] = a;
			} catch { }
		}

		Type? ResolveType(string asmName, string fullName) {
			if (asmByName.TryGetValue(asmName, out Assembly? a)) {
				Type? t = a.GetType(fullName, throwOnError: false);
				if (t != null) return t;
			}
			foreach (Assembly a2 in asmByName.Values) {
				Type? t = a2.GetType(fullName, throwOnError: false);
				if (t != null) return t;
			}
			return null;
		}

		using FileStream pfs = File.OpenRead(pluginPath);
		using PEReader ppe = new(pfs);
		MetadataReader mr = ppe.GetMetadataReader();
		SigTypeProvider sigDecoder = new();
		int errors = 0;

		// IL scan of EVERY method body (including compiler-generated closures, lambdas, iterators and async
		// state machines, which are nested TypeDefinitions) only to annotate which plugin code uses each reference.
		Dictionary<MemberReferenceHandle, SortedSet<string>> users = [];
		int scannedTypes = 0;
		int compilerGeneratedTypes = 0;

		foreach (TypeDefinitionHandle tdh in mr.TypeDefinitions) {
			string callerType = GetTypeDefDisplay(mr, tdh);
			scannedTypes++;
			if (callerType.Contains('<')) compilerGeneratedTypes++;

			foreach (MethodDefinitionHandle mdh in mr.GetTypeDefinition(tdh).GetMethods()) {
				MethodDefinition md = mr.GetMethodDefinition(mdh);
				if (md.RelativeVirtualAddress == 0) continue;
				string caller = callerType + "." + mr.GetString(md.Name);
				byte[] il = ppe.GetMethodBody(md.RelativeVirtualAddress).GetILBytes()!;

				for (int i = 0; i < il.Length;) {
					byte op = il[i++];
					int? tok = null;
					if (op == 0xFE) {
						byte op2 = il[i++];
						if (op2 is 0x06 or 0x07 or 0x15 or 0x16 or 0x1C) { tok = BitConverter.ToInt32(il, i); i += 4; }
						else if (op2 is >= 0x09 and <= 0x0E) i += 2;
					} else if (op is 0x28 or 0x29 or 0x6F or 0x70 or 0x71 or 0x73 or 0x74 or 0x75 or 0x79 or 0x7B or 0x7C or 0x7D or 0x7E or 0x7F or 0x80 or 0x81 or 0x8C or 0x8D or 0x8F or 0xA3 or 0xA4 or 0xA5 or 0xC2 or 0xC6 or 0xD0) {
						tok = BitConverter.ToInt32(il, i); i += 4;
					} else {
						i += op switch {
							0x0E or 0x0F or 0x10 or 0x11 or 0x12 or 0x13 or 0x1F or >= 0x2B and <= 0x37 or 0xDE => 1,
							0x20 or 0x22 or >= 0x38 and <= 0x44 or 0x72 or 0xDD => 4,
							0x21 or 0x23 => 8,
							0x45 => 4 + BitConverter.ToInt32(il, i) * 4,
							_ => 0,
						};
					}

					if (tok is not { } token) continue;
					EntityHandle eh = MetadataTokens.EntityHandle(token);
					if (eh.Kind == HandleKind.MethodSpecification) eh = mr.GetMethodSpecification((MethodSpecificationHandle) eh).Method;
					if (eh.Kind != HandleKind.MemberReference) continue;
					MemberReferenceHandle key = (MemberReferenceHandle) eh;
					if (!users.TryGetValue(key, out SortedSet<string>? set)) users[key] = set = new(StringComparer.Ordinal);
					set.Add(caller);
				}
			}
		}

		// 1) Every TypeRef in the metadata table (signatures, attributes, generic arguments, casts, locals).
		// Forwarded types (System.Runtime -> System.Private.CoreLib, etc.) are resolved by searching all bundle assemblies.
		int typeRefs = 0;
		foreach (TypeReferenceHandle trh in mr.TypeReferences) {
			(string asmName, string fullName) = Helpers.GetTypeRefInfo(mr, trh);
			if (string.IsNullOrEmpty(asmName) || asmName == "ASFBotSocial") continue;
			typeRefs++;
			if (ResolveType(asmName, fullName) == null) {
				Console.Error.WriteLine($"  MISSING TYPE: [{asmName}] {fullName}");
				errors++;
			}
		}

		// 2) Every MemberRef in the metadata table: methods, constructors (incl. custom attribute ctors) and fields,
		// with exact parameter types. Generic parameters are wildcards and generic instantiations compare by definition.
		int memberRefs = 0;
		foreach (MemberReferenceHandle mrh in mr.MemberReferences) {
			MemberReference mref = mr.GetMemberReference(mrh);
			(string asmName, string ownerFullName) = GetParentTypeInfo(mr, mref.Parent);
			if (string.IsNullOrEmpty(ownerFullName) || asmName == "ASFBotSocial") continue;
			Type? t = ResolveType(asmName, ownerFullName);
			if (t == null) continue; // reported as MISSING TYPE above
			memberRefs++;

			string mname = mr.GetString(mref.Name);
			string where = users.TryGetValue(mrh, out SortedSet<string>? callers)
				? string.Join(", ", callers.Take(4)) + (callers.Count > 4 ? $" (+{callers.Count - 4})" : "")
				: "<metadata/attribute>";

			if (mref.GetKind() == MemberReferenceKind.Field) {
				bool found = false;
				for (Type? cur = t; cur != null && !found; cur = cur.BaseType) {
					found = cur.GetFields(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static | BindingFlags.DeclaredOnly)
						.Any(f => f.Name == mname);
				}
				if (!found) {
					Console.Error.WriteLine($"  [{where}] MISSING FIELD: {ownerFullName}::{mname}");
					errors++;
				}
				continue;
			}

			MethodSignature<string> sig = mref.DecodeMethodSignature(sigDecoder, 0);
			string[] wanted = sig.ParameterTypes.ToArray();

			if (mname == ".ctor") {
				bool ok = t.GetConstructors(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance)
					.Any(c => ParamsMatch(c.GetParameters(), wanted));
				if (!ok) {
					Console.Error.WriteLine($"  [{where}] MISSING CTOR: {ownerFullName}::.ctor({string.Join(", ", wanted)})");
					errors++;
				}
			} else if (!MethodExists(t, mname, sig.GenericParameterCount, wanted)) {
				Console.Error.WriteLine($"  [{where}] MISSING METHOD: {ownerFullName}::{mname}({string.Join(", ", wanted)})");
				errors++;
			}
		}

		Console.WriteLine($"INFO: audited {typeRefs} TypeRefs and {memberRefs} MemberRefs used by {scannedTypes} plugin types ({compilerGeneratedTypes} compiler-generated)");
		return errors;
	}

	private static (Assembly SteamKit2, Assembly Plugin)? officialLoad;

	// One shared ALC: DispatchProxy cannot implement SteamKit2.IPacketMsg loaded from a second context.
	private static (Assembly SteamKit2, Assembly Plugin) LoadOfficial(string pluginPath, string bundleDir) {
		if (officialLoad is { } loaded) return loaded;
		OfficialBundleLoadContext alc = new(bundleDir);
		Assembly sk2 = alc.LoadFromAssemblyPath(Path.Combine(bundleDir, "SteamKit2.dll"));
		Assembly plugin = alc.LoadFromAssemblyPath(pluginPath);
		officialLoad = (sk2, plugin);
		return (sk2, plugin);
	}

	private static async Task RunSimulatedHandlerTestsAsync(string pluginPath, string bundleDir) {
		(Assembly sk2, Assembly pluginAsm) = LoadOfficial(pluginPath, bundleDir);

		Type handlerType = pluginAsm.GetType("ASFBotSocial.Services.AchievementHandler", throwOnError: true)!;
		Type packetIface = sk2.GetType("SteamKit2.IPacketMsg", throwOnError: true)!;
		Type emsgType = sk2.GetType("SteamKit2.EMsg", throwOnError: true)!;
		Type skProtobuf = sk2.GetType("SteamKit2.Internal.SteamKitProtobuf", throwOnError: true)!;
		object model = skProtobuf.GetProperty("Model", BindingFlags.Public | BindingFlags.Static)!.GetValue(null)!;

		ConstructorInfo handlerCtor = handlerType.GetConstructors(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance)[0];
		object handler = handlerCtor.GetParameters().Length == 1
			? handlerCtor.Invoke(["SmokeBot"])
			: handlerCtor.Invoke([]);

		MethodInfo handleMsg = handlerType.GetMethod("HandleMsg", BindingFlags.Public | BindingFlags.Instance)!;

		// 1) Null + login/unrelated Steam packets MUST NOT throw (catches JIT MissingMethodException in v1.1.53!).
		handleMsg.Invoke(handler, [null]);
		foreach (string name in new[] { "Multi", "ChannelEncryptRequest", "ClientLogOnResponse", "ClientAccountInfo", "ClientPersonaState" }) {
			object emsg = Enum.Parse(emsgType, name);
			object fakePkt = FakePacketProxy.Create(packetIface, emsg, isProto: true, targetJobId: 0UL, data: [0x08, 0x00]);
			handleMsg.Invoke(handler, [fakePkt]);
		}

		// 2) Outgoing request serialization check against trimmed SteamKit2.dll.
		Type cmpGeneric = sk2.GetType("SteamKit2.ClientMsgProtobuf`1", throwOnError: true)!;
		Type getReqBodyType = sk2.GetType("SteamKit2.Internal.CMsgClientGetUserStats", throwOnError: true)!;
		Type storeReqBodyType = sk2.GetType("SteamKit2.Internal.CMsgClientStoreUserStats2", throwOnError: true)!;
		object getReqMsg = Activator.CreateInstance(
			cmpGeneric.MakeGenericType(getReqBodyType),
			Enum.Parse(emsgType, "ClientGetUserStats"),
			model,
			64
		)!;
		byte[] getReqBytes = (byte[]) getReqMsg.GetType().GetMethod("Serialize")!.Invoke(getReqMsg, null)!;
		if (getReqBytes.Length == 0) throw new InvalidOperationException("Serialized CMsgClientGetUserStats was empty");

		object storeReqMsg = Activator.CreateInstance(
			cmpGeneric.MakeGenericType(storeReqBodyType),
			Enum.Parse(emsgType, "ClientStoreUserStats2"),
			model,
			64
		)!;
		byte[] storeReqBytes = (byte[]) storeReqMsg.GetType().GetMethod("Serialize")!.Invoke(storeReqMsg, null)!;
		if (storeReqBytes.Length == 0) throw new InvalidOperationException("Serialized CMsgClientStoreUserStats2 was empty");

		// 3) Simulated ClientGetUserStatsResponse + ParseAchievements + BuildStatsToSet round-trip!
		Type getRespBodyType = sk2.GetType("SteamKit2.Internal.CMsgClientGetUserStatsResponse", throwOnError: true)!;
		Type packetProtoType = sk2.GetType("SteamKit2.PacketClientMsgProtobuf", throwOnError: true)!;
		Type jobIdType = sk2.GetType("SteamKit2.JobID", throwOnError: true)!;

		object getRespMsg = Activator.CreateInstance(
			cmpGeneric.MakeGenericType(getRespBodyType),
			Enum.Parse(emsgType, "ClientGetUserStatsResponse"),
			model,
			64
		)!;
		ulong testJobId = 424242UL;
		getRespMsg.GetType().GetProperty("TargetJobID")!.SetValue(getRespMsg, Activator.CreateInstance(jobIdType, testJobId));
		object respBody = getRespMsg.GetType().GetProperty("Body")!.GetValue(getRespMsg)!;
		respBody.GetType().GetProperty("game_id")!.SetValue(respBody, 440UL);
		respBody.GetType().GetProperty("eresult")!.SetValue(respBody, 1); // EResult.OK
		respBody.GetType().GetProperty("schema")!.SetValue(respBody, BuildMinimalBinaryVdfSchema());

		Type respStatsItemType = getRespBodyType.GetNestedType("Stats")!;
		object statEntry = Activator.CreateInstance(respStatsItemType)!;
		statEntry.GetType().GetProperty("stat_id")!.SetValue(statEntry, 1U);
		statEntry.GetType().GetProperty("stat_value")!.SetValue(statEntry, 1U); // bit 0 unlocked
		IList respStatsList = (IList) respBody.GetType().GetProperty("stats")!.GetValue(respBody)!;
		respStatsList.Add(statEntry);

		byte[] rawRespBytes = (byte[]) getRespMsg.GetType().GetMethod("Serialize")!.Invoke(getRespMsg, null)!;
		object realIncomingGetPkt = Activator.CreateInstance(
			packetProtoType,
			Enum.Parse(emsgType, "ClientGetUserStatsResponse"),
			rawRespBytes
		)!;

		// Register pending TCS in AchievementHandler if present (new architecture) and verify completion + ParseAchievements!
		FieldInfo? pendingGetField = handlerType.GetField("pendingGetStats", BindingFlags.NonPublic | BindingFlags.Instance);
		if (pendingGetField == null) {
			throw new InvalidOperationException("AchievementHandler is missing isolated pendingGetStats tracking");
		}
		object pendingGetDict = pendingGetField.GetValue(handler)!;
		Type tcsGetType = typeof(TaskCompletionSource<>).MakeGenericType(getRespBodyType);
		object tcsGet = Activator.CreateInstance(tcsGetType, TaskCreationOptions.RunContinuationsAsynchronously)!;
		pendingGetDict.GetType().GetProperty("Item")!.SetValue(pendingGetDict, tcsGet, [testJobId]);

		handleMsg.Invoke(handler, [realIncomingGetPkt]);

		Task getTask = (Task) tcsGetType.GetProperty("Task")!.GetValue(tcsGet)!;
		if (!getTask.IsCompletedSuccessfully) {
			throw new InvalidOperationException("Simulated ClientGetUserStatsResponse did not complete pending task");
		}
		object? parsedResp = getTask.GetType().GetProperty("Result")!.GetValue(getTask);
		if (parsedResp == null) {
			throw new InvalidOperationException("Simulated ClientGetUserStatsResponse resolved to null");
		}

		MethodInfo parseMethod = handlerType.GetMethod("ParseAchievements", BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Static)!;
		IList? parsedList = (IList?) parseMethod.Invoke(null, [parsedResp]);
		if (parsedList == null || parsedList.Count != 1) {
			throw new InvalidOperationException($"ParseAchievements expected 1 achievement, got {parsedList?.Count ?? -1}");
		}

		MethodInfo buildStatsMethod = handlerType.GetMethod("BuildStatsToSet", BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Static)!;
		Type storeStatsItemType = storeReqBodyType.GetNestedType("Stats")!;
		IList storeBuffer = (IList) Activator.CreateInstance(typeof(List<>).MakeGenericType(storeStatsItemType))!;
		IEnumerable toSet = (IEnumerable) buildStatsMethod.Invoke(null, [storeBuffer, parsedList[0], false])!;
		int emitted = 0;
		foreach (object item in toSet) {
			storeBuffer.Add(item);
			emitted++;
		}
		if (emitted != 1) {
			throw new InvalidOperationException($"BuildStatsToSet expected 1 stat mutation, got {emitted}");
		}

		// 3b) Simulated ClientStoreUserStatsResponse round-trip!
		Type storeRespBodyType = sk2.GetType("SteamKit2.Internal.CMsgClientStoreUserStatsResponse", throwOnError: true)!;
		object storeRespMsg = Activator.CreateInstance(
			cmpGeneric.MakeGenericType(storeRespBodyType),
			Enum.Parse(emsgType, "ClientStoreUserStatsResponse"),
			model,
			64
		)!;
		ulong storeJobId = 424243UL;
		storeRespMsg.GetType().GetProperty("TargetJobID")!.SetValue(storeRespMsg, Activator.CreateInstance(jobIdType, storeJobId));
		object storeRespBody = storeRespMsg.GetType().GetProperty("Body")!.GetValue(storeRespMsg)!;
		storeRespBody.GetType().GetProperty("game_id")!.SetValue(storeRespBody, 440UL);
		storeRespBody.GetType().GetProperty("eresult")!.SetValue(storeRespBody, 1);
		byte[] rawStoreRespBytes = (byte[]) storeRespMsg.GetType().GetMethod("Serialize")!.Invoke(storeRespMsg, null)!;
		object realIncomingStorePkt = Activator.CreateInstance(
			packetProtoType,
			Enum.Parse(emsgType, "ClientStoreUserStatsResponse"),
			rawStoreRespBytes
		)!;

		FieldInfo pendingStoreField = handlerType.GetField("pendingStoreStats", BindingFlags.NonPublic | BindingFlags.Instance)!;
		object pendingStoreDict = pendingStoreField.GetValue(handler)!;
		TaskCompletionSource<bool> tcsStore = new(TaskCreationOptions.RunContinuationsAsynchronously);
		pendingStoreDict.GetType().GetProperty("Item")!.SetValue(pendingStoreDict, tcsStore, [storeJobId]);
		handleMsg.Invoke(handler, [realIncomingStorePkt]);
		if (!tcsStore.Task.IsCompletedSuccessfully || !tcsStore.Task.Result) {
			throw new InvalidOperationException("Simulated ClientStoreUserStatsResponse did not resolve to true");
		}

		// 4) Corrupt/throwing packet exception isolation: MUST NOT throw and MUST clear pending request!
		ulong corruptJobId = 999001UL;
		object tcsCorrupt = Activator.CreateInstance(tcsGetType, TaskCreationOptions.RunContinuationsAsynchronously)!;
		pendingGetDict.GetType().GetProperty("Item")!.SetValue(pendingGetDict, tcsCorrupt, [corruptJobId]);
		object throwingPkt = FakePacketProxy.Create(
			packetIface,
			Enum.Parse(emsgType, "ClientGetUserStatsResponse"),
			isProto: true,
			targetJobId: corruptJobId,
			data: null,
			throwOnGetData: true
		);
		handleMsg.Invoke(handler, [throwingPkt]); // must NOT throw!
		Task corruptTask = (Task) tcsGetType.GetProperty("Task")!.GetValue(tcsCorrupt)!;
		await corruptTask.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);
		if (tcsCorrupt.GetType().GetProperty("Task")!.GetValue(tcsCorrupt)!.GetType().GetProperty("Result")!.GetValue(corruptTask) != null) {
			throw new InvalidOperationException("Corrupt packet should resolve pending GetUserStats to null");
		}

		// 5) Disconnect / destroy pending cleanup (CancelAllPending)
		ulong disconnectJobId = 999002UL;
		object tcsDisc = Activator.CreateInstance(tcsGetType, TaskCreationOptions.RunContinuationsAsynchronously)!;
		pendingGetDict.GetType().GetProperty("Item")!.SetValue(pendingGetDict, tcsDisc, [disconnectJobId]);
		MethodInfo cancelAll = handlerType.GetMethod("CancelAllPending", BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)!;
		cancelAll.Invoke(handler, null);
		Task discTask = (Task) tcsGetType.GetProperty("Task")!.GetValue(tcsDisc)!;
		await discTask.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);

		int remaining = (int) handlerType.GetProperty("PendingCount", BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance)!.GetValue(handler)!;
		if (remaining != 0) {
			throw new InvalidOperationException($"Expected PendingCount == 0 after cleanup, got {remaining}");
		}
	}

	private static void RunFriendsCacheTests(string pluginPath, string bundleDir) {
		(Assembly sk2, Assembly pluginAsm) = LoadOfficial(pluginPath, bundleDir);

		Type handlerType = pluginAsm.GetType("ASFBotSocial.Services.FriendsCacheHandler", throwOnError: true)!;
		Type packetIface = sk2.GetType("SteamKit2.IPacketMsg", throwOnError: true)!;
		Type emsgType = sk2.GetType("SteamKit2.EMsg", throwOnError: true)!;
		Type flagType = sk2.GetType("SteamKit2.EClientPersonaStateFlag", throwOnError: true)!;
		Type cmpGeneric = sk2.GetType("SteamKit2.ClientMsgProtobuf`1", throwOnError: true)!;
		Type packetProtoType = sk2.GetType("SteamKit2.PacketClientMsgProtobuf", throwOnError: true)!;
		object model = sk2.GetType("SteamKit2.Internal.SteamKitProtobuf", throwOnError: true)!
			.GetProperty("Model", BindingFlags.Public | BindingFlags.Static)!.GetValue(null)!;

		const BindingFlags Any = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
		object handler = handlerType.GetConstructors(Any)[0].Invoke(["SmokeBot"]);
		MethodInfo handleMsg = handlerType.GetMethod("HandleMsg", BindingFlags.Public | BindingFlags.Instance)!;
		MethodInfo getPersona = handlerType.GetMethod("GetPersona", Any)!;
		bool IsReady() => (bool) handlerType.GetProperty("IsReady", Any)!.GetValue(handler)!;
		int Relationships() => (int) handlerType.GetProperty("RelationshipCount", Any)!.GetValue(handler)!;
		int Personas() => (int) handlerType.GetProperty("PersonaCount", Any)!.GetValue(handler)!;
		void Expect(bool condition, string message) { if (!condition) throw new InvalidOperationException("FriendsCache: " + message); }

		object Packet(string emsgName, string bodyTypeName, Action<object> fill) {
			Type bodyType = sk2.GetType(bodyTypeName, throwOnError: true)!;
			object msg = Activator.CreateInstance(cmpGeneric.MakeGenericType(bodyType), Enum.Parse(emsgType, emsgName), model, 64)!;
			fill(msg.GetType().GetProperty("Body")!.GetValue(msg)!);
			byte[] raw = (byte[]) msg.GetType().GetMethod("Serialize")!.Invoke(msg, null)!;
			return Activator.CreateInstance(packetProtoType, Enum.Parse(emsgType, emsgName), raw)!;
		}

		object FriendsList(bool incremental, params (ulong Id, uint Relationship)[] entries) => Packet("ClientFriendsList", "SteamKit2.Internal.CMsgClientFriendsList", body => {
			body.GetType().GetProperty("bincremental")!.SetValue(body, incremental);
			IList list = (IList) body.GetType().GetProperty("friends")!.GetValue(body)!;
			Type friendType = sk2.GetType("SteamKit2.Internal.CMsgClientFriendsList+Friend", throwOnError: true)!;
			foreach ((ulong id, uint relationship) in entries) {
				object friend = Activator.CreateInstance(friendType)!;
				friendType.GetProperty("ulfriendid")!.SetValue(friend, id);
				friendType.GetProperty("efriendrelationship")!.SetValue(friend, relationship);
				list.Add(friend);
			}
		});

		uint Flags(params string[] names) => names.Aggregate(0U, (acc, n) => acc | Convert.ToUInt32(Enum.Parse(flagType, n)));

		object PersonaState(uint flags, ulong id, uint state, string? name, byte[]? avatar) => Packet("ClientPersonaState", "SteamKit2.Internal.CMsgClientPersonaState", body => {
			body.GetType().GetProperty("status_flags")!.SetValue(body, flags);
			IList list = (IList) body.GetType().GetProperty("friends")!.GetValue(body)!;
			Type friendType = sk2.GetType("SteamKit2.Internal.CMsgClientPersonaState+Friend", throwOnError: true)!;
			object friend = Activator.CreateInstance(friendType)!;
			friendType.GetProperty("friendid")!.SetValue(friend, id);
			friendType.GetProperty("persona_state")!.SetValue(friend, state);
			if (name != null) friendType.GetProperty("player_name")!.SetValue(friend, name);
			if (avatar != null) friendType.GetProperty("avatar_hash")!.SetValue(friend, avatar);
			list.Add(friend);
		});

		(string? Name, string? Avatar, string State, bool HasState)? Persona(ulong id) {
			object? p = getPersona.Invoke(handler, [id]);
			if (p == null) return null;
			Type pt = p.GetType();
			return ((string?) pt.GetProperty("Name")!.GetValue(p), (string?) pt.GetProperty("AvatarHash")!.GetValue(p),
				pt.GetProperty("State")!.GetValue(p)!.ToString()!, (bool) pt.GetProperty("HasState")!.GetValue(p)!);
		}

		const ulong A = 76561197960265729UL, B = A + 1, C = A + 2, E = A + 3;
		const ulong Clan = 103582791429521408UL;

		// Login / unrelated packets must never throw.
		handleMsg.Invoke(handler, [null]);
		foreach (string name in new[] { "Multi", "ChannelEncryptRequest", "ClientLogOnResponse", "ClientAccountInfo", "ClientGetUserStatsResponse" }) {
			handleMsg.Invoke(handler, [FakePacketProxy.Create(packetIface, Enum.Parse(emsgType, name), isProto: true, targetJobId: 0UL, data: [0x08, 0x00])]);
		}
		Expect(!IsReady(), "must not be ready before the first full friends list");

		handleMsg.Invoke(handler, [FriendsList(false, (A, 3), (B, 2), (C, 4), (Clan, 3))]);
		Expect(IsReady(), "full list must mark cache ready");
		Expect(Relationships() == 3, $"full list expected 3 individual entries (clan filtered), got {Relationships()}");

		handleMsg.Invoke(handler, [FriendsList(true, (C, 0), (E, 3))]);
		Expect(Relationships() == 3, $"incremental update expected 3 entries, got {Relationships()}");

		byte[] avatar = Enumerable.Range(1, 20).Select(static i => (byte) i).ToArray();
		handleMsg.Invoke(handler, [PersonaState(Flags("Status", "PlayerName", "Presence"), A, 1, "  Alice  ", avatar)]);
		var alice = Persona(A);
		Expect(alice is { Name: "Alice", State: "Online", HasState: true }, $"persona A mismatch: {alice}");
		Expect(alice!.Value.Avatar == Convert.ToHexStringLower(avatar), "avatar hash must be lowercase hex");

		handleMsg.Invoke(handler, [PersonaState(Flags("PlayerName"), A, 0, "Alice2", null)]);
		alice = Persona(A);
		Expect(alice is { Name: "Alice2", State: "Online" }, $"name-only update must keep state/avatar: {alice}");
		Expect(alice!.Value.Avatar == Convert.ToHexStringLower(avatar), "name-only update must keep avatar");

		handleMsg.Invoke(handler, [PersonaState(Flags("Status", "Presence"), B, 0, null, new byte[20])]);
		var bob = Persona(B);
		Expect(bob is { Name: null, Avatar: null, State: "Offline", HasState: true }, $"persona B mismatch: {bob}");

		// Corrupt packets are isolated and keep existing data.
		handleMsg.Invoke(handler, [FakePacketProxy.Create(packetIface, Enum.Parse(emsgType, "ClientFriendsList"), isProto: true, targetJobId: 0UL, data: null, throwOnGetData: true)]);
		handleMsg.Invoke(handler, [FakePacketProxy.Create(packetIface, Enum.Parse(emsgType, "ClientPersonaState"), isProto: true, targetJobId: 0UL, data: [0xFF, 0xFF, 0xFF])]);
		Expect(IsReady() && Relationships() == 3 && Personas() == 2, "corrupt packets must not alter cache");

		handlerType.GetMethod("Reset", Any)!.Invoke(handler, null);
		Expect(!IsReady() && Relationships() == 0 && Personas() == 0, "Reset must clear readiness and data");
	}

	private static void RunHtmlEntitiesTests(string pluginPath, string bundleDir) {
		Assembly pluginAsm = LoadOfficial(pluginPath, bundleDir).Plugin;
		Type entities = pluginAsm.GetType("ASFBotSocial.Services.HtmlEntities", throwOnError: true)!;
		MethodInfo decode = entities.GetMethod("Decode", BindingFlags.NonPublic | BindingFlags.Static)!;
		string Decode(string s) => (string) decode.Invoke(null, [s])!;

		List<string> cases = [
			"", "plain text", "a &amp; b", "&lt;b&gt;bold&lt;/b&gt;", "&quot;x&quot; &#39;y&#39; &apos;z&apos;",
			"&#x41;&#66;&#X43;", "caf&eacute; &ntilde; &Ntilde; &uuml;", "a&nbsp;b", "&hellip;&mdash;&ndash;&euro;&trade;&copy;",
			"&unknown; & &amp &;", "&#128512; emoji", "&Omega;&sigmaf;&alpha;", "&&amp;&", "&#;&#x;&#abc;",
		];
		foreach (KeyValuePair<string, char> entry in (Dictionary<string, char>) entities.GetField("Named", BindingFlags.NonPublic | BindingFlags.Static)!.GetValue(null)!) {
			cases.Add($"[&{entry.Key};]");
		}

		foreach (string input in cases) {
			string expected = System.Net.WebUtility.HtmlDecode(input);
			string actual = Decode(input);
			if (!string.Equals(expected, actual, StringComparison.Ordinal)) {
				throw new InvalidOperationException($"HtmlEntities.Decode({input}) = '{actual}', WebUtility = '{expected}'");
			}
		}
	}

	// Builds a valid binary KeyValue schema with 1 achievement ("TEST_ACH", stat 1 bit 0).
	private static byte[] BuildMinimalBinaryVdfSchema() {
		using MemoryStream ms = new();
		using BinaryWriter bw = new(ms, Encoding.UTF8, leaveOpen: true);
		void WriteMapStart(string name) { bw.Write((byte) 0x00); WriteCString(bw, name); }
		void WriteStr(string name, string val) { bw.Write((byte) 0x01); WriteCString(bw, name); WriteCString(bw, val); }
		void WriteEnd() => bw.Write((byte) 0x08);

		WriteMapStart("UserGameStatsSchema");
		WriteMapStart("stats");
		WriteMapStart("1");
		WriteStr("type", "4");
		WriteMapStart("bits");
		WriteMapStart("0");
		WriteStr("name", "TEST_ACH");
		WriteMapStart("display");
		WriteMapStart("name");
		WriteStr("english", "Test Achievement");
		WriteStr("spanish", "Logro de Prueba");
		WriteEnd();
		WriteMapStart("desc");
		WriteStr("english", "Desc");
		WriteEnd();
		WriteEnd(); // display
		WriteEnd(); // 0
		WriteEnd(); // bits
		WriteEnd(); // 1
		WriteEnd(); // stats
		WriteEnd(); // root
		WriteEnd(); // stream end
		bw.Flush();
		return ms.ToArray();
	}

	private static void WriteCString(BinaryWriter bw, string s) {
		bw.Write(Encoding.UTF8.GetBytes(s));
		bw.Write((byte) 0);
	}

	private static bool MethodExists(Type? t, string name, int genArity, string[] wanted) {
		for (Type? cur = t; cur != null; cur = cur.BaseType) {
			foreach (MethodInfo m in cur.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static | BindingFlags.DeclaredOnly)) {
				if (m.Name != name) continue;
				int ga = m.IsGenericMethodDefinition ? m.GetGenericArguments().Length : 0;
				if (ga == genArity && ParamsMatch(m.GetParameters(), wanted)) return true;
			}
		}
		if (t != null) {
			foreach (Type iface in t.GetInterfaces()) {
				foreach (MethodInfo m in iface.GetMethods()) {
					int ga = m.IsGenericMethodDefinition ? m.GetGenericArguments().Length : 0;
					if (m.Name == name && ga == genArity && ParamsMatch(m.GetParameters(), wanted)) return true;
				}
			}
		}
		return false;
	}

	private static bool ParamsMatch(ParameterInfo[] actual, string[] wanted) {
		if (actual.Length != wanted.Length) return false;
		for (int i = 0; i < actual.Length; i++) {
			if (wanted[i] == "*") continue;
			if (NormalizeParamType(actual[i].ParameterType) != wanted[i]) return false;
		}
		return true;
	}

	private static string NormalizeParamType(Type pt) {
		if (pt.IsGenericParameter) return "*";
		if (pt.IsByRef) return NormalizeParamType(pt.GetElementType()!) + "&";
		if (pt.IsArray) return NormalizeParamType(pt.GetElementType()!) + "[]";
		if (pt.IsGenericType) {
			Type def = pt.GetGenericTypeDefinition();
			return def.FullName ?? def.Name;
		}
		return pt.FullName ?? pt.Name;
	}

	private static (string Asm, string FullName) GetParentTypeInfo(MetadataReader mr, EntityHandle h) {
		if (h.Kind == HandleKind.TypeReference) return Helpers.GetTypeRefInfo(mr, (TypeReferenceHandle) h);
		if (h.Kind == HandleKind.TypeSpecification) {
			BlobReader br = mr.GetBlobReader(mr.GetTypeSpecification((TypeSpecificationHandle) h).Signature);
			if (br.ReadByte() == 0x15) {
				br.ReadByte();
				EntityHandle def = br.ReadTypeHandle();
				if (def.Kind == HandleKind.TypeReference) return Helpers.GetTypeRefInfo(mr, (TypeReferenceHandle) def);
			}
		}
		return ("", "");
	}

	private static string GetTypeDefDisplay(MetadataReader mr, TypeDefinitionHandle h) {
		TypeDefinition td = mr.GetTypeDefinition(h);
		string n = mr.GetString(td.Name);
		return td.IsNested ? GetTypeDefDisplay(mr, td.GetDeclaringType()) + "+" + n : n;
	}
}

static class Helpers {
	public static (string Asm, string FullName) GetTypeRefInfo(MetadataReader mr, TypeReferenceHandle trh) {
		TypeReference tr = mr.GetTypeReference(trh);
		string n = mr.GetString(tr.Name);
		if (tr.ResolutionScope.Kind == HandleKind.TypeReference) {
			(string a, string p) = GetTypeRefInfo(mr, (TypeReferenceHandle) tr.ResolutionScope);
			return (a, p + "+" + n);
		}
		string ns = mr.GetString(tr.Namespace);
		string fn = string.IsNullOrEmpty(ns) ? n : ns + "." + n;
		string asm = tr.ResolutionScope.Kind == HandleKind.AssemblyReference
			? mr.GetString(mr.GetAssemblyReference((AssemblyReferenceHandle) tr.ResolutionScope).Name)
			: "";
		return (asm, fn);
	}
}

sealed class OfficialBundleLoadContext(string bundleDir) : AssemblyLoadContext(isCollectible: false) {
	protected override Assembly? Load(AssemblyName assemblyName) {
		if (assemblyName.Name is null) return null;
		// Keep core runtime unified with host ALC so Task/Reflection types match; load app/SteamKit2/ASF/ProtoBuf from trimmed bundle!
		if (assemblyName.Name.StartsWith("System.", StringComparison.Ordinal)
			&& !assemblyName.Name.StartsWith("System.Composition", StringComparison.Ordinal)) {
			return null;
		}
		if (assemblyName.Name is "netstandard" or "mscorlib") return null;

		string candidate = Path.Combine(bundleDir, assemblyName.Name + ".dll");
		return File.Exists(candidate) ? LoadFromAssemblyPath(candidate) : null;
	}
}

public class FakePacketProxy : DispatchProxy {
	private object? msgType;
	private bool isProto;
	private ulong targetJobId;
	private byte[]? data;
	private bool throwOnGetData;

	public static object Create(Type packetIface, object msgType, bool isProto, ulong targetJobId, byte[]? data, bool throwOnGetData = false) {
		MethodInfo create = typeof(DispatchProxy).GetMethod(nameof(DispatchProxy.Create), 2, Type.EmptyTypes)!
			.MakeGenericMethod(packetIface, typeof(FakePacketProxy));
		FakePacketProxy proxy = (FakePacketProxy) create.Invoke(null, null)!;
		proxy.msgType = msgType;
		proxy.isProto = isProto;
		proxy.targetJobId = targetJobId;
		proxy.data = data;
		proxy.throwOnGetData = throwOnGetData;
		return proxy;
	}

	protected override object? Invoke(MethodInfo? targetMethod, object?[]? args) {
		return targetMethod?.Name switch {
			"get_MsgType" => msgType,
			"get_IsProto" => isProto,
			"get_TargetJobID" => targetJobId,
			"get_SourceJobID" => 0UL,
			"GetData" => throwOnGetData ? throw new InvalidOperationException("Simulated corrupt packet") : (data ?? []),
			_ => null,
		};
	}
}

sealed class SigTypeProvider : ISignatureTypeProvider<string, int> {
	public string GetPrimitiveType(PrimitiveTypeCode typeCode) => typeCode switch {
		PrimitiveTypeCode.Boolean => "System.Boolean",
		PrimitiveTypeCode.Byte => "System.Byte",
		PrimitiveTypeCode.SByte => "System.SByte",
		PrimitiveTypeCode.Char => "System.Char",
		PrimitiveTypeCode.Int16 => "System.Int16",
		PrimitiveTypeCode.UInt16 => "System.UInt16",
		PrimitiveTypeCode.Int32 => "System.Int32",
		PrimitiveTypeCode.UInt32 => "System.UInt32",
		PrimitiveTypeCode.Int64 => "System.Int64",
		PrimitiveTypeCode.UInt64 => "System.UInt64",
		PrimitiveTypeCode.Single => "System.Single",
		PrimitiveTypeCode.Double => "System.Double",
		PrimitiveTypeCode.IntPtr => "System.IntPtr",
		PrimitiveTypeCode.UIntPtr => "System.UIntPtr",
		PrimitiveTypeCode.String => "System.String",
		PrimitiveTypeCode.Object => "System.Object",
		PrimitiveTypeCode.Void => "System.Void",
		_ => "*",
	};
	public string GetTypeFromDefinition(MetadataReader r, TypeDefinitionHandle h, byte rawTypeKind) => "*";
	public string GetTypeFromReference(MetadataReader r, TypeReferenceHandle h, byte rawTypeKind) => Helpers.GetTypeRefInfo(r, h).FullName;
	public string GetSZArrayType(string elementType) => elementType + "[]";
	public string GetByReferenceType(string elementType) => elementType + "&";
	public string GetPointerType(string elementType) => elementType + "*";
	public string GetGenericInstantiation(string genericType, ImmutableArray<string> typeArguments) => genericType;
	public string GetGenericMethodParameter(int genericContext, int index) => "*";
	public string GetGenericTypeParameter(int genericContext, int index) => "*";
	public string GetModifiedType(string modifier, string unmodifiedType, bool isRequired) => unmodifiedType;
	public string GetPinnedType(string elementType) => elementType;
	public string GetFunctionPointerType(MethodSignature<string> signature) => "*";
	public string GetArrayType(string elementType, ArrayShape shape) => elementType + "[]";
	public string GetTypeFromSpecification(MetadataReader r, int genericContext, TypeSpecificationHandle h, byte rawTypeKind) => "*";
}
'@ | Set-Content -LiteralPath Program.cs -Encoding utf8

	$extractDir = Join-Path $work "bundle"
	dotnet run -c Release -- $PluginDll $OfficialAsfExecutable $extractDir
	if ($LASTEXITCODE -ne 0) {
		throw "Verify-AsfHandlerSmoke failed (exit $LASTEXITCODE)"
	}
}
finally {
	Pop-Location -ErrorAction SilentlyContinue
	Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
