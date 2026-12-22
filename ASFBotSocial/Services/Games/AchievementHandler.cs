using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using ArchiSteamFarm.Core;
using ArchiSteamFarm.Steam;
using SteamKit2;
using SteamKit2.Internal;

namespace ASFBotSocial.Services;

/// <summary>
/// SteamKit handler for ClientGetUserStats / ClientStoreUserStats2 (same protocol path as SAM / ASFAchievementManager).
/// Isolates protobuf serialization behind NoInlining boundaries so handler exceptions or trimmed host APIs
/// can never propagate to SteamClient.OnClientMsgReceived and disconnect the bot.
/// </summary>
internal sealed class AchievementHandler : ClientMsgHandler {
	private static readonly TimeSpan RequestTimeout = TimeSpan.FromSeconds(15);
	private static readonly ConcurrentDictionary<Bot, AchievementHandler> Handlers = new();

	private readonly string botName;
	private readonly ConcurrentDictionary<ulong, TaskCompletionSource<CMsgClientGetUserStatsResponse?>> pendingGetStats = new();
	private readonly ConcurrentDictionary<ulong, TaskCompletionSource<bool>> pendingStoreStats = new();
	private volatile string? unavailableReason;

	internal AchievementHandler(string botName = "") {
		this.botName = botName ?? "";
	}

	internal string? UnavailableReason => unavailableReason;

	internal static void Register(Bot bot, AchievementHandler handler) {
		ArgumentNullException.ThrowIfNull(bot);
		ArgumentNullException.ThrowIfNull(handler);

		if (Handlers.TryGetValue(bot, out AchievementHandler? previous) && !ReferenceEquals(previous, handler)) {
			previous.CancelAllPending();
		}

		Handlers[bot] = handler;
	}

	internal static void Unregister(Bot? bot) {
		if ((bot != null) && Handlers.TryRemove(bot, out AchievementHandler? handler)) {
			handler.CancelAllPending();
		}
	}

	internal static void CancelPending(Bot? bot) {
		if ((bot != null) && Handlers.TryGetValue(bot, out AchievementHandler? handler)) {
			handler.CancelAllPending();
		}
	}

	internal static AchievementHandler? For(Bot bot) => Handlers.TryGetValue(bot, out AchievementHandler? handler) ? handler : null;

	internal int PendingCount => pendingGetStats.Count + pendingStoreStats.Count;

	internal void CancelAllPending() {
		foreach (KeyValuePair<ulong, TaskCompletionSource<CMsgClientGetUserStatsResponse?>> entry in pendingGetStats) {
			if (pendingGetStats.TryRemove(entry.Key, out TaskCompletionSource<CMsgClientGetUserStatsResponse?>? tcs)) {
				tcs.TrySetResult(null);
			}
		}

		foreach (KeyValuePair<ulong, TaskCompletionSource<bool>> entry in pendingStoreStats) {
			if (pendingStoreStats.TryRemove(entry.Key, out TaskCompletionSource<bool>? tcs)) {
				tcs.TrySetResult(false);
			}
		}
	}

	/// <summary>
	/// Hot path invoked for every incoming Steam packet (including login).
	/// Must not reference protobuf message types or serializers directly so JIT compilation of HandleMsg
	/// cannot fail even if host protobuf APIs change or are trimmed.
	/// </summary>
	public override void HandleMsg(IPacketMsg packetMsg) {
		if (packetMsg == null) {
			return;
		}

		switch (packetMsg.MsgType) {
			case EMsg.ClientGetUserStatsResponse:
				TryHandleGetUserStatsResponse(packetMsg);
				break;
			case EMsg.ClientStoreUserStatsResponse:
				TryHandleStoreUserStatsResponse(packetMsg);
				break;
		}
	}

	private void TryHandleGetUserStatsResponse(IPacketMsg packetMsg) {
		try {
			HandleGetUserStatsResponseCore(packetMsg);
		} catch (Exception e) {
			HandleDispatchFailure(EMsg.ClientGetUserStatsResponse, packetMsg, e);
		}
	}

	private void TryHandleStoreUserStatsResponse(IPacketMsg packetMsg) {
		try {
			HandleStoreUserStatsResponseCore(packetMsg);
		} catch (Exception e) {
			HandleDispatchFailure(EMsg.ClientStoreUserStatsResponse, packetMsg, e);
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void HandleGetUserStatsResponseCore(IPacketMsg packetMsg) {
		ulong targetJobId = packetMsg.TargetJobID;

		if (!pendingGetStats.TryRemove(targetJobId, out TaskCompletionSource<CMsgClientGetUserStatsResponse?>? tcs)) {
			return;
		}

		try {
			ClientMsgProtobuf<CMsgClientGetUserStatsResponse> message = new(packetMsg, SteamKitProtobuf.Model);
			bool ok = (EResult) message.Body.eresult == EResult.OK;
			tcs.TrySetResult(ok ? message.Body : null);
		} catch {
			tcs.TrySetResult(null);
			throw;
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void HandleStoreUserStatsResponseCore(IPacketMsg packetMsg) {
		ulong targetJobId = packetMsg.TargetJobID;

		if (!pendingStoreStats.TryRemove(targetJobId, out TaskCompletionSource<bool>? tcs)) {
			return;
		}

		try {
			ClientMsgProtobuf<CMsgClientStoreUserStatsResponse> message = new(packetMsg, SteamKitProtobuf.Model);
			tcs.TrySetResult((EResult) message.Body.eresult == EResult.OK);
		} catch {
			tcs.TrySetResult(false);
			throw;
		}
	}

	private void HandleDispatchFailure(EMsg msgType, IPacketMsg packetMsg, Exception e) {
		try {
			ulong targetJobId = packetMsg.TargetJobID;

			if (pendingGetStats.TryRemove(targetJobId, out TaskCompletionSource<CMsgClientGetUserStatsResponse?>? getTcs)) {
				getTcs.TrySetResult(null);
			}

			if (pendingStoreStats.TryRemove(targetJobId, out TaskCompletionSource<bool>? storeTcs)) {
				storeTcs.TrySetResult(false);
			}
		} catch {
			// Ignore secondary failures when reading TargetJobID from a mocked/corrupt packet.
		}

		RecordHandlerException($"HandleMsg({msgType})", e);
	}

	private void RecordHandlerException(string stage, Exception e) {
		if (e is TypeLoadException or MissingMemberException) {
			unavailableReason ??= $"Achievements unavailable in this ASF build ({e.GetType().Name})";
		}

		string prefix = string.IsNullOrEmpty(botName) ? nameof(AchievementHandler) : $"{botName}/{nameof(AchievementHandler)}";

		try {
			ASF.ArchiLogger.LogGenericWarning($"{prefix} {stage} error (isolated; bot connection preserved): {e.GetType().Name}: {e.Message}");
		} catch {
			// Logger may be uninitialized in standalone unit/smoke harnesses.
		}
	}

	internal async Task<CMsgClientGetUserStatsResponse?> GetUserStatsAsync(Bot bot, uint appId, CancellationToken cancellationToken = default) {
		ArgumentNullException.ThrowIfNull(bot);

		if ((unavailableReason != null) || (Client == null) || !Client.IsConnected) {
			return null;
		}

		JobID jobId = Client.GetNextJobID();
		ulong key = jobId;
		TaskCompletionSource<CMsgClientGetUserStatsResponse?> tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
		pendingGetStats[key] = tcs;

		try {
			SendGetUserStatsCore(jobId, bot.SteamID, appId);

			return await tcs.Task.WaitAsync(RequestTimeout, cancellationToken).ConfigureAwait(false);
		} catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) {
			throw;
		} catch (TimeoutException) {
			bot.ArchiLogger.LogGenericWarning($"GetUserStats timed out for app {appId}");

			return null;
		} catch (Exception e) {
			RecordHandlerException(nameof(GetUserStatsAsync), e);

			return null;
		} finally {
			pendingGetStats.TryRemove(key, out _);
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void SendGetUserStatsCore(JobID jobId, ulong steamId, uint appId) {
		ClientMsgProtobuf<CMsgClientGetUserStats> request = new(EMsg.ClientGetUserStats, SteamKitProtobuf.Model) {
			SourceJobID = jobId,
			Body = {
				game_id = appId,
				steam_id_for_user = steamId,
			},
		};

		Client.Send(request);
	}

	internal async Task<bool> StoreUserStatsAsync(
		Bot bot,
		uint appId,
		uint crcStats,
		IReadOnlyCollection<CMsgClientStoreUserStats2.Stats> stats,
		CancellationToken cancellationToken = default
	) {
		ArgumentNullException.ThrowIfNull(bot);

		if ((unavailableReason != null) || (Client == null) || !Client.IsConnected || (stats == null) || (stats.Count == 0)) {
			return false;
		}

		JobID jobId = Client.GetNextJobID();
		ulong key = jobId;
		TaskCompletionSource<bool> tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
		pendingStoreStats[key] = tcs;

		try {
			SendStoreUserStatsCore(jobId, bot.SteamID, appId, crcStats, stats);

			return await tcs.Task.WaitAsync(RequestTimeout, cancellationToken).ConfigureAwait(false);
		} catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) {
			throw;
		} catch (TimeoutException) {
			bot.ArchiLogger.LogGenericWarning($"StoreUserStats timed out for app {appId}");

			return false;
		} catch (Exception e) {
			RecordHandlerException(nameof(StoreUserStatsAsync), e);

			return false;
		} finally {
			pendingStoreStats.TryRemove(key, out _);
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void SendStoreUserStatsCore(
		JobID jobId,
		ulong steamId,
		uint appId,
		uint crcStats,
		IReadOnlyCollection<CMsgClientStoreUserStats2.Stats> stats
	) {
		ClientMsgProtobuf<CMsgClientStoreUserStats2> request = new(EMsg.ClientStoreUserStats2, SteamKitProtobuf.Model) {
			SourceJobID = jobId,
			Body = {
				game_id = appId,
				settor_steam_id = steamId,
				settee_steam_id = steamId,
				explicit_reset = false,
				crc_stats = crcStats,
			},
		};

		request.Body.stats.AddRange(stats);
		Client.Send(request);
	}

	internal sealed class AchievementStat {
		internal uint Index { get; init; }
		internal uint StatNum { get; init; }
		internal int BitNum { get; init; }
		internal bool IsSet { get; init; }
		internal bool Restricted { get; set; }
		internal uint StatValue { get; init; }
		internal uint Dependancy { get; set; }
		internal uint DependancyValue { get; init; }
		internal string? DependancyName { get; init; }
		internal string Name { get; init; } = "";
		internal string Description { get; init; } = "";
		internal string? ApiName { get; init; }
		internal string? Icon { get; init; }
		internal string? IconGray { get; init; }
	}

	internal static List<AchievementStat>? ParseAchievements(CMsgClientGetUserStatsResponse response) {
		if (response.schema == null) {
			return null;
		}

		KeyValue keyValues = new();

		using (MemoryStream stream = new(response.schema)) {
			if (!keyValues.TryReadAsBinary(stream)) {
				return null;
			}
		}

		List<AchievementStat> result = [];
		uint index = 0;
		List<KeyValue>? statsNodes = FindChild(keyValues, "stats")?.Children;

		if (statsNodes == null) {
			return result;
		}

		foreach (KeyValue stat in statsNodes) {
			string? type = FindChild(stat, "type")?.Value?.ToUpperInvariant();

			if ((type != "4") && (type != "ACHIEVEMENTS")) {
				continue;
			}

			if (!uint.TryParse(stat.Name, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint statNum)) {
				continue;
			}

			uint? statValue = TryGetResponseStatValue(response.stats, statNum);
			List<KeyValue>? bitsNodes = FindChild(stat, "bits")?.Children;

			if (bitsNodes == null) {
				continue;
			}

			foreach (KeyValue achievement in bitsNodes) {
				if (!int.TryParse(achievement.Name, NumberStyles.Integer, CultureInfo.InvariantCulture, out int bitNum)) {
					continue;
				}

				bool isSet = (statValue != null) && ((statValue & ((uint) 1 << bitNum)) != 0);
				KeyValue? permissionNode = FindChild(achievement, "permission");
				bool restricted = permissionNode?.Value != null;
				KeyValue? progress = FindChild(achievement, "progress");
				string? dependancyName = FindChild(FindChild(progress, "value"), "operand1")?.Value;
				_ = uint.TryParse(FindChild(progress, "max_val")?.Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint dependancyValue);

				KeyValue? display = FindChild(achievement, "display");
				string name = ReadLocalized(FindChild(display, "name")) ?? ("Achievement " + (index + 1).ToString(CultureInfo.InvariantCulture));
				string description = ReadLocalized(FindChild(display, "desc")) ?? "";
				string? icon = FindChild(display, "icon")?.Value;
				string? iconGray = FindChild(display, "icon_gray")?.Value
					?? FindChild(display, "icongray")?.Value;
				string? apiName = FindChild(achievement, "name")?.Value;

				result.Add(
					new AchievementStat {
						Index = ++index,
						StatNum = statNum,
						BitNum = bitNum,
						IsSet = isSet,
						Restricted = restricted,
						StatValue = statValue ?? 0,
						DependancyValue = dependancyValue,
						DependancyName = dependancyName,
						Name = name,
						Description = description,
						ApiName = apiName,
						Icon = icon,
						IconGray = iconGray,
					}
				);
			}
		}

		foreach (KeyValue stat in statsNodes) {
			string? type = FindChild(stat, "type")?.Value?.ToUpperInvariant();

			if ((type != "1") && (type != "INT")) {
				continue;
			}

			if (!uint.TryParse(stat.Name, NumberStyles.Integer, CultureInfo.InvariantCulture, out uint statNum)) {
				continue;
			}

			bool restricted = int.TryParse(FindChild(stat, "permission")?.Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out int permission) && (permission > 1);
			string? name = FindChild(stat, "name")?.Value;

			if (string.IsNullOrEmpty(name)) {
				continue;
			}

			AchievementStat? parent = FindByDependencyName(result, name);

			if (parent == null) {
				continue;
			}

			parent.Dependancy = statNum;

			if (restricted && !parent.Restricted) {
				parent.Restricted = true;
			}
		}

		return result;
	}

	internal static IEnumerable<CMsgClientStoreUserStats2.Stats> BuildStatsToSet(
		List<CMsgClientStoreUserStats2.Stats> buffer,
		AchievementStat achievement,
		bool unlock
	) {
		CMsgClientStoreUserStats2.Stats? current = FindBufferedStat(buffer, achievement.StatNum);

		if (current == null) {
			current = new CMsgClientStoreUserStats2.Stats {
				stat_id = achievement.StatNum,
				stat_value = achievement.StatValue,
			};

			yield return current;
		}

		uint mask = (uint) 1 << achievement.BitNum;

		if (unlock) {
			current.stat_value |= mask;
		} else {
			current.stat_value &= ~mask;
		}

		if (string.IsNullOrEmpty(achievement.DependancyName) || (achievement.Dependancy == 0)) {
			yield break;
		}

		if (FindBufferedStat(buffer, achievement.Dependancy) != null) {
			yield break;
		}

		yield return new CMsgClientStoreUserStats2.Stats {
			stat_id = achievement.Dependancy,
			stat_value = unlock ? achievement.DependancyValue : 0,
		};
	}

	private static KeyValue? FindChild(KeyValue? node, string name) {
		List<KeyValue>? children = node?.Children;

		if (children == null) {
			return null;
		}

		for (int i = 0; i < children.Count; i++) {
			KeyValue child = children[i];

			if (string.Equals(child.Name, name, StringComparison.Ordinal)) {
				return child;
			}
		}

		return null;
	}

	private static uint? TryGetResponseStatValue(List<CMsgClientGetUserStatsResponse.Stats>? stats, uint statNum) {
		if (stats == null) {
			return null;
		}

		for (int i = 0; i < stats.Count; i++) {
			CMsgClientGetUserStatsResponse.Stats item = stats[i];

			if (item.stat_id == statNum) {
				return item.stat_value;
			}
		}

		return null;
	}

	private static AchievementStat? FindByDependencyName(List<AchievementStat> list, string dependencyName) {
		for (int i = 0; i < list.Count; i++) {
			AchievementStat item = list[i];

			if (string.Equals(item.DependancyName, dependencyName, StringComparison.Ordinal)) {
				return item;
			}
		}

		return null;
	}

	private static CMsgClientStoreUserStats2.Stats? FindBufferedStat(List<CMsgClientStoreUserStats2.Stats> buffer, uint statId) {
		for (int i = 0; i < buffer.Count; i++) {
			CMsgClientStoreUserStats2.Stats stat = buffer[i];

			if (stat.stat_id == statId) {
				return stat;
			}
		}

		return null;
	}

	private static string? ReadLocalized(KeyValue? node) {
		List<KeyValue>? children = node?.Children;

		if ((children == null) || (children.Count == 0)) {
			return null;
		}

		string? spanish = null;
		string? english = null;

		for (int i = 0; i < children.Count; i++) {
			KeyValue child = children[i];

			if ((spanish == null) && (child.Name is "spanish" or "latam")) {
				spanish = child.Value;
			} else if ((english == null) && (child.Name == "english")) {
				english = child.Value;
			}
		}

		return !string.IsNullOrWhiteSpace(spanish) ? spanish : english ?? children[0].Value;
	}
}
