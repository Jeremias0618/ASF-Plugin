# Contributing

## Prerequisites

- .NET SDK **10**
- ArchiSteamFarm sources matching `ASFTargetVersion` in **`Directory.Build.props`** (single source of truth)

### ASF reference

| Layout | Path |
|--------|------|
| Monorepo sibling | `../ArchiSteamFarm` (preferred when developing next to ASF-ui / ASF-BOT) |
| Standalone | Clone [JustArchiNET/ArchiSteamFarm](https://github.com/JustArchiNET/ArchiSteamFarm) into `./ArchiSteamFarm` at the matching tag |

```powershell
# Example: sync local ASF checkout to the version this plugin targets
$ver = (Select-String -Path Directory.Build.props -Pattern '<ASFTargetVersion>([^<]+)').Matches.Groups[1].Value
git -C .\ArchiSteamFarm fetch --tags
git -C .\ArchiSteamFarm checkout $ver
```

## Local validation

```powershell
dotnet restore ASFBotSocial/ASFBotSocial.csproj
dotnet build ASFBotSocial/ASFBotSocial.csproj -c Debug
dotnet build ASFBotSocial/ASFBotSocial.csproj -c Release
# Optional bind check (same script as CI):
# .\.github\scripts\Verify-AsfBind.ps1 -PluginDll ... -ExpectedAsfVersion $ver -AsfCheckoutPath .\ArchiSteamFarm
```

## Pull requests

1. Branch from `main` (`feature/*` or `bugfix/*`).
2. Keep PRs focused; update `CHANGELOG.md` for user-visible IPC / behavior changes.
3. CI (`Plugin CI`) must pass (Release build + ASF bind verify + official ASF load smoke on Ubuntu).

## ASF version updates

Do **not** hardcode ASF versions in `ci.yml` / `release.yml`.

| Mechanism | Role |
|-----------|------|
| `Directory.Build.props` → `ASFTargetVersion` | Only place to set the ASF tag |
| Workflow **Update ASF target** | Daily 06:00 UTC; opens **one** PR when stable ASF is numerically greater than `main`; existing PR is reported and not rewritten |
| Workflow **Release on version bump** | Primary publisher on merge to `main`: build `GITHUB_SHA`, verify, tag `vX.Y.Z`, publish ZIP |
| Workflow **Plugin Release** | Manual recovery only: resolve tag **before** checkout; repair incomplete releases |
| `.github/scripts/Verify-AsfBind.ps1` | Asserts ASF git tag + plugin DLL references `ArchiSteamFarm` at that version |
| `.github/scripts/Smoke-AsfPluginLoad.ps1` | Temporary official ASF instance (no accounts): plugin discovery + `/Status` |

Default policy: **manual merge** of `asf-bump` PRs after CI is green.

Manual runs (Actions → Update ASF target):

- `dry_run`: report current vs candidate without opening a PR
- `force_version`: e.g. `6.3.10.3`
- `include_prereleases`: include ASF release candidates (separate from the stable daily path)

Prefer repository **variable** `ASF_UPDATER_APP_ID` + **secret** `ASF_UPDATER_APP_PRIVATE_KEY` (Contents + Pull requests): the updater mints a **fresh installation token every run** and uses it for both `git push` and `gh pr create`. Do not put secrets in workflow `if:` expressions (use `vars.ASF_UPDATER_APP_ID`). A pasted token in `ASF_UPDATER_TOKEN` expires and will break the cron. First validate detection with `workflow_dispatch` + `dry_run=true` (read-only; prints current target vs GitHub latest).

`renovate.json` can update NuGet / GitHub Actions. The ASF custom manager is **disabled** there so it does not duplicate `update-asf.yml`.

## Branch protection (required for production)

In GitHub → Settings → Branches → rule for `main`:

1. **Require a pull request before merging**.
2. **Require status checks**: confirm the exact check name from a PR (usually `Build (Release)` from Plugin CI), then mark it required.
3. **Require review from Code Owners** (`.github/CODEOWNERS`) when another reviewer is available.
4. Restrict who can push to `main` / bypass protections if your plan allows.
5. Never switch CI to `pull_request_target`. Keep write workflows off untrusted PR code.

Write-capable workflows (`update-asf`, `release-on-bump`, `release`) run only on `schedule` / `workflow_dispatch` / `push` to `main`. `update-asf` only commits allowlisted files (never `.github/workflows`).

## Releases

1. Prefer merging an `asf-bump` PR (auto patch bump) **or** manually bump `<Version>` in `ASFBotSocial.csproj`.
2. Push/merge to `main` → `release-on-bump` builds the merge SHA, verifies bind + smoke, then creates `vX.Y.Z` if missing and publishes ZIP.
3. Complete release (matching SHA + `ASFBotSocial.zip`) is left alone on re-run; tag pointing at another commit is refused; incomplete release (no ZIP) fails until repaired via **Plugin Release**.

Keep older GitHub Releases so users on older ASF builds can download a matching plugin DLL.
