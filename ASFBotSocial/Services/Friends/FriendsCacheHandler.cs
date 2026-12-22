using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using ArchiSteamFarm.Core;
using ArchiSteamFarm.Steam;
using SteamKit2;
using SteamKit2.Internal;

namespace ASFBotSocial.Services;

/// <summary>
/// Per-bot friends / persona cache fed by raw ClientFriendsList and ClientPersonaState packets.
/// The official ASF build trims SteamFriends.GetFriendCount/GetFriendByIndex/GetFriendPersonaName/
/// GetFriendPersonaState/GetFriendAvatar/AddFriend (and the PersonaStateCallback.State getter), so the
/// plugin keeps its own copy of the data SteamKit receives. HandleMsg follows the same isolation rules as
/// AchievementHandler: no protobuf types in the hot path and no exception can reach SteamClient.
/// </summary>
internal sealed class FriendsCacheHandler : ClientMsgHandler {
	internal const int MaxPersonaEntries = 10000;

	private const EClientPersonaStateFlag PersonaRequestFlags = EClientPersonaStateFlag.Status | EClientPersonaStateFlag.PlayerName | EClientPersonaStateFlag.Presence;

	private static readonly ConcurrentDictionary<Bot, FriendsCacheHandler> Handlers = new();

	private readonly string botName;
	private readonly ConcurrentDictionary<ulong, PersonaInfo> personas = new();
	private readonly ConcurrentDictionary<ulong, EFriendRelationship> relationships = new();
	private readonly object listLock = new();
	private volatile bool listReceived;
	private volatile string? unavailableReason;

	internal FriendsCacheHandler(string botName = "") {
		this.botName = botName ?? "";
	}

	/// <summary>True once Steam delivered the full (non-incremental) friends list for the current session.</summary>
	internal bool IsReady => listReceived;

	internal int PersonaCount => personas.Count;

	internal int RelationshipCount => relationships.Count;

	internal string? UnavailableReason => unavailableReason;

	internal static FriendsCacheHandler? For(Bot bot) => Handlers.TryGetValue(bot, out FriendsCacheHandler? handler) ? handler : null;

	internal static void Register(Bot bot, FriendsCacheHandler handler) {
		ArgumentNullException.ThrowIfNull(bot);
		ArgumentNullException.ThrowIfNull(handler);

		if (Handlers.TryGetValue(bot, out FriendsCacheHandler? previous) && !ReferenceEquals(previous, handler)) {
			previous.Reset();
		}

		Handlers[bot] = handler;
	}

	internal static void Unregister(Bot? bot) {
		if ((bot != null) && Handlers.TryRemove(bot, out FriendsCacheHandler? handler)) {
			handler.Reset();
		}
	}

	internal static void ResetFor(Bot? bot) {
		if ((bot != null) && Handlers.TryGetValue(bot, out FriendsCacheHandler? handler)) {
			handler.Reset();
		}
	}

	internal void Reset() {
		lock (listLock) {
			listReceived = false;
			relationships.Clear();
			personas.Clear();
		}
	}

	internal List<KeyValuePair<ulong, EFriendRelationship>> SnapshotRelationships() {
		lock (listLock) {
			return [.. relationships];
		}
	}

	internal PersonaInfo? GetPersona(ulong steamId) => personas.TryGetValue(steamId, out PersonaInfo? persona) ? persona : null;

	public override void HandleMsg(IPacketMsg packetMsg) {
		if (packetMsg == null) {
			return;
		}

		switch (packetMsg.MsgType) {
			case EMsg.ClientFriendsList:
				TryHandleFriendsList(packetMsg);
				break;
			case EMsg.ClientPersonaState:
				TryHandlePersonaState(packetMsg);
				break;
		}
	}

	private void TryHandleFriendsList(IPacketMsg packetMsg) {
		try {
			HandleFriendsListCore(packetMsg);
		} catch (Exception e) {
			RecordHandlerException($"HandleMsg({EMsg.ClientFriendsList})", e);
		}
	}

	private void TryHandlePersonaState(IPacketMsg packetMsg) {
		try {
			HandlePersonaStateCore(packetMsg);
		} catch (Exception e) {
			RecordHandlerException($"HandleMsg({EMsg.ClientPersonaState})", e);
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void HandleFriendsListCore(IPacketMsg packetMsg) {
		ClientMsgProtobuf<CMsgClientFriendsList> message = new(packetMsg, SteamKitProtobuf.Model);
		CMsgClientFriendsList body = message.Body;
		List<CMsgClientFriendsList.Friend> friends = body.friends;

		lock (listLock) {
			if (!body.bincremental) {
				relationships.Clear();
			}

			for (int i = 0; i < friends.Count; i++) {
				ulong steamId = friends[i].ulfriendid;

				if (!IsIndividual(steamId)) {
					continue;
				}

				EFriendRelationship relationship = (EFriendRelationship) friends[i].efriendrelationship;

				if (relationship == EFriendRelationship.None) {
					relationships.TryRemove(steamId, out _);
				} else {
					relationships[steamId] = relationship;
				}
			}

			if (!body.bincremental) {
				listReceived = true;
			}
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void HandlePersonaStateCore(IPacketMsg packetMsg) {
		ClientMsgProtobuf<CMsgClientPersonaState> message = new(packetMsg, SteamKitProtobuf.Model);
		EClientPersonaStateFlag flags = (EClientPersonaStateFlag) message.Body.status_flags;
		List<CMsgClientPersonaState.Friend> friends = message.Body.friends;

		for (int i = 0; i < friends.Count; i++) {
			CMsgClientPersonaState.Friend friend = friends[i];
			ulong steamId = friend.friendid;

			if (!IsIndividual(steamId)) {
				continue;
			}

			personas.TryGetValue(steamId, out PersonaInfo? previous);

			string? name = previous?.Name;

			if (!string.IsNullOrWhiteSpace(friend.player_name)) {
				name = friend.player_name.Trim();
			}

			string? avatarHash = previous?.AvatarHash;
			byte[]? avatar = friend.avatar_hash;

			if ((avatar != null) && (avatar.Length > 0)) {
				avatarHash = IsAllZero(avatar) ? null : Convert.ToHexStringLower(avatar);
			}

			EPersonaState state = previous?.State ?? EPersonaState.Offline;
			bool hasState = previous?.HasState ?? false;

			if ((flags & EClientPersonaStateFlag.Status) != 0) {
				state = (EPersonaState) friend.persona_state;
				hasState = true;
			}

			if ((previous == null) && (personas.Count >= MaxPersonaEntries)) {
				PrunePersonas();
			}

			personas[steamId] = new PersonaInfo(name, avatarHash, state, hasState);
		}
	}

	/// <summary>
	/// Asks Steam for persona data of ids missing a name (or a persona state when <paramref name="requireState"/>)
	/// and waits (bounded) until the cache fills them in. Returns silently on timeout so callers can fall back
	/// to SteamID strings.
	/// </summary>
	internal async Task EnsurePersonasAsync(Bot bot, IReadOnlyCollection<ulong> steamIds, TimeSpan maxWait, CancellationToken cancellationToken = default, bool requireState = false) {
		ArgumentNullException.ThrowIfNull(bot);
		ArgumentNullException.ThrowIfNull(steamIds);

		bool IsMissing(ulong steamId) => !personas.TryGetValue(steamId, out PersonaInfo? info) || string.IsNullOrEmpty(info.Name) || (requireState && !info.HasState);

		List<SteamID> missing = [];

		foreach (ulong steamId in steamIds) {
			if (IsIndividual(steamId) && IsMissing(steamId)) {
				missing.Add(new SteamID(steamId));
			}
		}

		if ((missing.Count == 0) || !bot.IsConnectedAndLoggedOn) {
			return;
		}

		try {
			bot.SteamFriends.RequestFriendInfo(missing, PersonaRequestFlags);
		} catch (Exception e) {
			RecordHandlerException(nameof(EnsurePersonasAsync), e);

			return;
		}

		DateTime deadline = DateTime.UtcNow + maxWait;

		while (DateTime.UtcNow < deadline) {
			try {
				await Task.Delay(150, cancellationToken).ConfigureAwait(false);
			} catch (OperationCanceledException) {
				return;
			}

			bool allKnown = true;

			foreach (SteamID steamId in missing) {
				if (IsMissing(steamId)) {
					allKnown = false;

					break;
				}
			}

			if (allKnown) {
				return;
			}
		}
	}

	/// <summary>Waits (bounded) for the initial friends list of the current session.</summary>
	internal async Task<bool> WaitUntilReadyAsync(TimeSpan maxWait, CancellationToken cancellationToken = default) {
		DateTime deadline = DateTime.UtcNow + maxWait;

		while (!listReceived && (DateTime.UtcNow < deadline)) {
			await Task.Delay(200, cancellationToken).ConfigureAwait(false);
		}

		return listReceived;
	}

	/// <summary>Legacy ClientAddFriend (what the trimmed SteamFriends.AddFriend used to send).</summary>
	internal bool SendLegacyAddFriend(ulong steamId) {
		if ((Client == null) || !Client.IsConnected) {
			return false;
		}

		try {
			SendLegacyAddFriendCore(steamId);

			return true;
		} catch (Exception e) {
			RecordHandlerException(nameof(SendLegacyAddFriend), e);

			return false;
		}
	}

	[MethodImpl(MethodImplOptions.NoInlining)]
	private void SendLegacyAddFriendCore(ulong steamId) {
		ClientMsgProtobuf<CMsgClientAddFriend> request = new(EMsg.ClientAddFriend, SteamKitProtobuf.Model) {
			Body = {
				steamid_to_add = steamId,
			},
		};

		Client.Send(request);
	}

	private void PrunePersonas() {
		foreach (ulong steamId in personas.Keys) {
			if (!relationships.ContainsKey(steamId)) {
				personas.TryRemove(steamId, out _);
			}
		}
	}

	private void RecordHandlerException(string stage, Exception e) {
		if (e is TypeLoadException or MissingMemberException) {
			unavailableReason ??= $"Friends cache unavailable in this ASF build ({e.GetType().Name})";
		}

		string prefix = string.IsNullOrEmpty(botName) ? nameof(FriendsCacheHandler) : $"{botName}/{nameof(FriendsCacheHandler)}";

		try {
			ASF.ArchiLogger.LogGenericWarning($"{prefix} {stage} error (isolated; bot connection preserved): {e.GetType().Name}: {e.Message}");
		} catch {
			// Logger may be uninitialized in standalone unit/smoke harnesses.
		}
	}

	private static bool IsAllZero(byte[] bytes) {
		foreach (byte b in bytes) {
			if (b != 0) {
				return false;
			}
		}

		return true;
	}

	internal static bool IsIndividual(ulong steamId) => (steamId != 0) && (((steamId >> 52) & 0xF) == (ulong) EAccountType.Individual);

	internal sealed record PersonaInfo(string? Name, string? AvatarHash, EPersonaState State, bool HasState);
}
