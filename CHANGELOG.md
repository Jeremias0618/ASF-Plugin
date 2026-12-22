# Changelog

All notable changes to **ASFBotSocial** are documented in this file.

### [1.1.55] - 2026-12-22

- **Fix `GET /Friends` HTTP 500 on official trimmed ASF 7 (`MissingMethodException`):** the official `7.0.0.12` binary trims `SteamFriends.GetFriendCount`, `GetFriendByIndex`, `GetFriendPersonaName`, `GetFriendPersonaState`, `GetFriendAvatar` and `AddFriend` (and the `PersonaStateCallback.State` getter). A new per-bot `FriendsCacheHandler` (`ClientMsgHandler`, same isolation rules as `AchievementHandler`) keeps relationships and persona data (name, avatar hash, state) from the raw `ClientFriendsList` / `ClientPersonaState` packets; full lists replace the cache, incremental lists patch it, clans are ignored. The cache is reset on `OnBotDisconnected` and dropped on `OnBotDestroy`. Friends, sent and received requests, names, avatars and states keep the same JSON contract. Until Steam has delivered the friends list of the current session, `GET /Friends` waits up to 5 s and then answers `503` instead of an empty list. Missing names/states are requested with `RequestFriendInfo` (bounded wait). `Friends/Add` keeps `Player.AddFriend` first; its legacy `ClientAddFriend` fallback is now sent by the handler. Rate limits are unchanged.
- **Trade offers:** partner names and avatars come from the same cache (missing partners are requested once per listing, bounded wait), replacing the trimmed `GetFriendPersonaName` / `GetFriendAvatar`.
- **Own reviews:** `System.Net.WebUtility` is not present in the official binary; HTML entities are decoded by a built-in `HtmlEntities` decoder (HTML 4 named entities + numeric references, parity-tested against `WebUtility.HtmlDecode`). Trimmed `Regex.Match(string, int, int)` and static `Regex.Replace` overloads were replaced by instance overloads that exist in the official build. Parsed output is identical to `1.1.53` on real review pages.
- **CI gate (`Verify-AsfHandlerSmoke.ps1`):** the trimmed-reference audit now covers the **whole** DLL: every `TypeRef`, every `MemberRef` (methods and constructors with exact parameter types, fields, custom attribute constructors) including compiler-generated closures and async state machines, with type forwarders resolved across the bundle. Added simulated `FriendsCacheHandler` tests (full/incremental lists, persona updates, clan filter, corrupt packets, reset) and an `HtmlEntities` parity test. Any failure blocks CI and both release workflows.

### [1.1.54] - 2026-12-21

- **Fix Steam login disconnect loop on official trimmed ASF 7 (`AchievementHandler`):** official single-file ASF `7.0.0.12` (`PublishTrimmed`) trims the `ClientMsgProtobuf<T>(IPacketMsg)` and `ClientMsgProtobuf<T>(EMsg, int)` overloads (retaining the `TypeModel` overloads backed by `SteamKitProtobuf.Model`), `List<T>.Find(Predicate<T>)`, and thin `UnifiedService` wrappers (`Player.GetGameAchievements`, `Player.GetAchievementsProgress`, `FamilyGroups.GetSharedLibraryApps`). In `1.1.53`, JIT-compiling `AchievementHandler.HandleMsg(IPacketMsg)` on the first login packet threw `MissingMethodException` inside `SteamClient.OnClientMsgReceived`, causing SteamKit2 to disconnect the bot silently unless `Debug` was enabled.
- **Handler & exception isolation + lifecycle:** `AchievementHandler.HandleMsg` now inspects only `IPacketMsg.MsgType` on the hot path and delegates protobuf deserialization/serialization to `[MethodImpl(MethodImplOptions.NoInlining)]` methods inside `try/catch`, using `SteamKitProtobuf.Model` and `SteamUnifiedMessages.SendMessage(..., service.Model)`. Any runtime/trimming or malformed-packet failure is logged once, fails the affected request cleanly, and surfaces via HTTP `503` without ever disconnecting the bot. `ASFBotSocialPlugin` now implements `IBotConnection` and `IBot` to cancel in-flight stats requests on `OnBotDisconnected` and unregister per-bot handlers on `OnBotDestroy`.
- **CI regression gate (`Verify-AsfHandlerSmoke.ps1`):** `Smoke-AsfPluginLoad.ps1` now extracts the official trimmed ASF single-file bundle, verifies zero missing `TypeRef`/`MemberRef` signatures in the plugin/achievement subsystem, and runs simulated `SteamKit2` login packets, `ClientGetUserStatsResponse` / `ClientStoreUserStatsResponse` round-trips, `ParseAchievements`, corrupt-packet fault isolation, and disconnect cleanup without Steam credentials.

### [1.1.53] - 2026-12-16

- **ASF 7 / net11.0:** target framework `net11.0`; packages aligned with ASF `7.0.0.12` (`Microsoft.AspNetCore.OpenApi` / `System.Composition.AttributedModel` **11.0.0**, `SteamKit2` **4.0.0-beta.2**); plugin interfaces take `CancellationToken`; `GetRequiredHandler` / `EWebRequestOptions`; CI/release SDK **11.0.x** and DLL paths under `bin/Release/net11.0`.

### [1.1.52] - 2026-12-16

- **CI/CD (ASF update + release):** daily updater opens a PR only when the stable ASF tag is **numerically greater** than `ASFTargetVersion` on `main`; an existing PR for that version is reported and left unchanged (no daily force-push). Plugin CI builds against the exact ASF tag, verifies assembly bind, and smoke-loads the official ASF binary without Steam accounts — discovery **and** a valid `/Status` contract are mandatory (IPC/TypeLoadException fails the check). `release-on-bump` remains the primary publisher (validates existing releases for matching SHA + `ASFBotSocial.zip`; incomplete releases fail). `release.yml` is recovery-only: resolves the tag before checkout so a historical tag never gets a build of `main` tip. Prefer repository **variable** `ASF_UPDATER_APP_ID` + **secret** `ASF_UPDATER_APP_PRIVATE_KEY` (never secrets in `if:`; same App token for `git push` and `gh pr create`); legacy `ASF_UPDATER_TOKEN` still accepted. `dry_run` prints current target vs GitHub latest without write auth. Releases attach `asf-compatibility.json` (also inside the ZIP); README installers keep the existing DLL when installed ASF ≠ `asfTargetVersion`. After push, run Update ASF with `dry_run=true` then `dry_run=false` to open the ASF bump PR; merge/release still require green build + smoke against the exact ASF tag.
- **OwnReviews edit contract:** capability `reviews.own.edit.post` replaces legacy `reviews.own.edit` (PUT). Pair the next plugin release with an ASF-ui build that gates Edit on `reviews.own.edit.post`.
- **OwnReviews:** paged list and detail (capability `reviews.own.read`) plus **edit** (`POST /OwnReviews/{appId}/Edit`, `GET /OwnReviews/{appId}/Editor`, capability `reviews.own.edit`) and **publish** (`POST /OwnReviews`, capability `reviews.own.publish`) for the bot's own reviews. Edit uses POST instead of PUT so official trimmed ASF builds keep IPC alive (`HttpPutAttribute` is not present in those binaries). Edit checks ownership server-side, asks for `ConfirmRatingReset` before changing the recommendation, and success is only reported after Steam confirms by read-back; publish answers `409 review_exists` when the product already has a review. **Verified:** editing the text of a real review and restoring it, Unicode round trip, guard errors. **Not verified:** publishing a new review and changing the recommendation of an existing one. Delete is not implemented. `Reviews/Vote` is unchanged.

### [1.1.51] - 2026-10-02

- **ASF target:** bump **6.3.8.4 → 6.3.10.3** (exact strong-name match with current stable ASF).
- **NuGet:** align with ASF 6.3.10.3 — `Microsoft.AspNetCore.OpenApi` / `System.Composition.AttributedModel` **10.0.12**, `Microsoft.OpenApi` **2.12.0**.
- **Versioning:** `ASFTargetVersion` lives only in `Directory.Build.props`; CI/Release read it from there.
- **Automation:** daily `update-asf` workflow opens PRs when [ArchiSteamFarm](https://github.com/JustArchiNET/ArchiSteamFarm) publishes a new stable release; `release-on-bump` tags and publishes `ASFBotSocial.zip` after a green build.
- **Hardening:** CI verifies ASF git tag + DLL assembly bind; release tags only after successful build; write workflows never run on untrusted PR code; CODEOWNERS for workflow paths.

### [2026-08-15] Install CLI

- **README:** `cd` to the ArchiSteamFarm folder and extract `ASFBotSocial.zip` into `plugins/ASFBotSocial/`. (`README.md`, `README-ESP.md`)

### [2026-08-15] Repo hygiene

- **Dependabot:** removed `.github/dependabot.yml` so weekly version-update PRs are no longer opened.
- **OpenApi:** pin `Microsoft.OpenApi` 2.7.5 (GHSA-v5pm-xwqc-g5wc).

### [1.1.50] - 2026-08-14

- **Wishlist:** `EndpointRateLimiter` on `Wishlist/Add` and `Wishlist/Remove` (3s).
- **Repo layout:** services grouped by domain (`Friends/`, `Games/`, `Inventory/`, …); removed scratch `tmp-*` / dead `IpcConfig`.
- **CI / hooks:** GitHub Actions build + release workflows; local `.githooks` + `scripts/validate.ps1`.

### [1.1.49] - 2026-08-14

- **Friends:** rate limits on `Friends/Add` (4s) and `Friends/Remove` (3s).

### Earlier

See git history for prior IPC endpoints (games, discovery queue, shared files, curators, reviews, inventory transfer).
