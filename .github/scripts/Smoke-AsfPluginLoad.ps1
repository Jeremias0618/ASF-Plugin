#!/usr/bin/env pwsh
# Downloads the official ASF binary for ExpectedAsfVersion, loads PluginDll in a temporary
# headless instance (no Steam accounts), and requires BOTH:
# 1) ASF discovers ASFBotSocial
# 2) GET /Api/BotSocial/{bot}/Status returns a valid contract payload
# IPC/TypeLoadException/timeout => exit 1 (do not soft-pass).
param(
	[Parameter(Mandatory = $true)][string] $PluginDll,
	[Parameter(Mandatory = $true)][string] $ExpectedAsfVersion,
	[Parameter(Mandatory = $false)][string] $WorkRoot = "",
	[Parameter(Mandatory = $false)][int] $IpcPort = 0,
	[Parameter(Mandatory = $false)][int] $TimeoutSec = 120
)

$ErrorActionPreference = "Stop"
$exitCode = 1

$PluginDll = (Resolve-Path -LiteralPath $PluginDll).Path
if (-not (Test-Path -LiteralPath $PluginDll)) {
	throw "Plugin DLL not found: $PluginDll"
}

$expected = [version]$ExpectedAsfVersion
Write-Host "Smoke load: plugin=$PluginDll ASF=$ExpectedAsfVersion"

$runningOnWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
	[System.Runtime.InteropServices.OSPlatform]::Windows
)
$asset = if ($runningOnWindows) { "ASF-win-x64.zip" } else { "ASF-linux-x64.zip" }
$downloadUrl = "https://github.com/JustArchiNET/ArchiSteamFarm/releases/download/$ExpectedAsfVersion/$asset"

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
	$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("asf-smoke-" + [guid]::NewGuid().ToString("n"))
}
New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null
$zipPath = Join-Path $WorkRoot $asset
$asfHome = Join-Path $WorkRoot "asf"
$ipcPassword = "ci-smoke-" + [guid]::NewGuid().ToString("n").Substring(0, 12)
$botName = "Smoke"
if ($IpcPort -le 0) {
	$IpcPort = Get-Random -Minimum 18000 -Maximum 28000
}

$asfProcess = $null
$stdoutLog = Join-Path $WorkRoot "asf-stdout.log"
$stderrLog = Join-Path $WorkRoot "asf-stderr.log"

function Get-LogTail([string] $path, [int] $lines = 100) {
	if (-not (Test-Path -LiteralPath $path)) { return "" }
	return ((Get-Content -LiteralPath $path -Tail $lines -ErrorAction SilentlyContinue) | Out-String)
}

function Write-TypeLoadDetails([string] $logText) {
	if ([string]::IsNullOrWhiteSpace($logText)) { return }
	if ($logText -notmatch 'TypeLoadException') { return }

	Write-Host "::error::TypeLoadException while starting IPC (MapControllers). Official ASF may have trimmed unused MVC attributes (e.g. HttpPut)."
	$typeMatch = [regex]::Match($logText, "Could not load type '([^']+)'")
	$asmMatch = [regex]::Match($logText, "from assembly '([^']+)'")
	if ($typeMatch.Success) {
		Write-Host "::error::Missing type: $($typeMatch.Groups[1].Value)"
	}
	if ($asmMatch.Success) {
		Write-Host "::error::Missing assembly: $($asmMatch.Groups[1].Value)"
	}
	# Fallback: print the exception block
	$block = [regex]::Match($logText, '(?s)TypeLoadException.{0,1500}')
	if ($block.Success) {
		Write-Host $block.Value
	}
}

try {
	Write-Host "Downloading $downloadUrl"
	Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -UseBasicParsing
	New-Item -ItemType Directory -Force -Path $asfHome | Out-Null
	Expand-Archive -LiteralPath $zipPath -DestinationPath $asfHome -Force

	$exeName = if ($runningOnWindows) { "ArchiSteamFarm.exe" } else { "ArchiSteamFarm" }
	$exe = Get-ChildItem -Path $asfHome -Filter $exeName -Recurse -File |
		Where-Object { $_.DirectoryName -notmatch '[\\/]config([\\/]|$)' } |
		Select-Object -First 1
	if (-not $exe) {
		throw "Official ASF binary '$exeName' not found after extracting $asset"
	}

	$configDir = Join-Path $exe.DirectoryName "config"
	$pluginsDir = Join-Path $exe.DirectoryName (Join-Path "plugins" "ASFBotSocial")
	New-Item -ItemType Directory -Force -Path $configDir, $pluginsDir | Out-Null
	# Official ASF rejects shipping framework/OpenApi DLLs beside the plugin ("…dll is invalid").
	Copy-Item -Force -LiteralPath $PluginDll (Join-Path $pluginsDir "ASFBotSocial.dll")

	$asfJson = @"
{
  "Headless": true,
  "IPC": true,
  "IPCPassword": "$ipcPassword",
  "UpdateChannel": 0,
  "AutoRestart": false
}
"@
	Set-Content -LiteralPath (Join-Path $configDir "ASF.json") -Value $asfJson -Encoding utf8

	$ipcConfig = @"
{
  "Kestrel": {
    "Endpoints": {
      "HTTP": { "Url": "http://127.0.0.1:$IpcPort" }
    }
  }
}
"@
	Set-Content -LiteralPath (Join-Path $configDir "IPC.config") -Value $ipcConfig -Encoding utf8

	$botJson = @"
{
  "Enabled": false
}
"@
	Set-Content -LiteralPath (Join-Path $configDir "$botName.json") -Value $botJson -Encoding utf8

	if (-not $runningOnWindows) {
		& chmod +x $exe.FullName
	}

	Write-Host "Starting temporary ASF at $($exe.DirectoryName) (IPC :$IpcPort)"
	$startParams = @{
		FilePath               = $exe.FullName
		WorkingDirectory       = $exe.DirectoryName
		PassThru               = $true
		RedirectStandardOutput = $stdoutLog
		RedirectStandardError  = $stderrLog
	}
	if ($runningOnWindows) {
		$startParams.WindowStyle = 'Hidden'
	}
	$asfProcess = Start-Process @startParams

	$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
	$pluginsOk = $false
	$statusOk = $false
	$lastError = ""
	$authHeaders = @{ Authentication = $ipcPassword }
	$base = "http://127.0.0.1:$IpcPort"

	while ([DateTime]::UtcNow -lt $deadline) {
		Start-Sleep -Seconds 2
		if ($asfProcess.HasExited) {
			$tail = Get-LogTail $stdoutLog
			Write-TypeLoadDetails $tail
			throw "ASF exited early with code $($asfProcess.ExitCode). Log tail:`n$tail"
		}

		$logText = Get-Content $stdoutLog -Raw -ErrorAction SilentlyContinue
		if ($logText -match 'TypeLoadException') {
			Write-TypeLoadDetails $logText
			throw "ASF reported TypeLoadException while starting IPC. Plugin API is unreachable."
		}

		if (-not $pluginsOk -and $logText -match 'ASFBotSocial has been loaded successfully') {
			$pluginsOk = $true
			Write-Host "OK: ASF log reports ASFBotSocial loaded successfully"
		}

		try {
			$plugins = Invoke-RestMethod -Uri "$base/Api/Plugins?official=false&custom=true" -Headers $authHeaders -TimeoutSec 5
			$list = @()
			if ($null -ne $plugins.Result) { $list = @($plugins.Result) }
			elseif ($plugins -is [System.Array]) { $list = @($plugins) }
			$hit = $list | Where-Object {
				$name = [string]($_.Name)
				$name -eq "ASFBotSocial" -or $name -like "*ASFBotSocial*"
			} | Select-Object -First 1
			if ($hit) {
				$pluginsOk = $true
				Write-Host "OK: ASF discovered plugin $($hit.Name) $($hit.Version)"
			}
		} catch {
			$lastError = $_.Exception.Message
		}

		if (-not $pluginsOk) { continue }

		try {
			$response = Invoke-WebRequest -Uri "$base/Api/BotSocial/$botName/Status" -Headers $authHeaders -TimeoutSec 5 -UseBasicParsing
			$code = [int]$response.StatusCode
			if ($code -lt 200 -or $code -ge 300) {
				$lastError = "Status HTTP $code"
				continue
			}

			$payload = $response.Content | ConvertFrom-Json
			$botStatus = $null
			if ($null -ne $payload.Result) {
				$botStatus = $payload.Result.$botName
				if ($null -eq $botStatus -and $payload.Result -is [System.Collections.IDictionary]) {
					$botStatus = $payload.Result[$botName]
				}
			}

			if ($null -eq $botStatus) {
				$lastError = "Status JSON missing Result.$botName (body=$($response.Content))"
				continue
			}

			$version = [string]$botStatus.Version
			if ([string]::IsNullOrWhiteSpace($version)) {
				$lastError = "Status payload missing Version for bot '$botName'"
				continue
			}

			$statusOk = $true
			Write-Host "OK: BotSocial Status HTTP $code version=$version for bot '$botName'"
			break
		} catch {
			$resp = $_.Exception.Response
			if ($resp) {
				$lastError = "Status HTTP $([int]$resp.StatusCode): $($_.Exception.Message)"
			} else {
				$lastError = $_.Exception.Message
			}
		}
	}

	$tail = Get-LogTail $stdoutLog
	Write-TypeLoadDetails $tail

	if (-not $pluginsOk) {
		throw "Official ASF did not discover ASFBotSocial within ${TimeoutSec}s. Last error: $lastError`n$tail"
	}

	if (-not $statusOk) {
		throw "ASFBotSocial /Status did not return a valid contract within ${TimeoutSec}s. Last error: $lastError`n$tail"
	}

	# Stop ASF before inspecting/extracting its single-file executable on Windows (avoids file-share locks).
	if ($asfProcess -and -not $asfProcess.HasExited) {
		try { Stop-Process -Id $asfProcess.Id -Force -ErrorAction SilentlyContinue } catch { }
		Start-Sleep -Seconds 1
	}

	$handlerSmoke = Join-Path $PSScriptRoot "Verify-AsfHandlerSmoke.ps1"
	& $handlerSmoke -PluginDll $PluginDll -OfficialAsfExecutable $exe.FullName
	if ($LASTEXITCODE -ne 0) {
		throw "Simulated SteamKit2 handler & trim regression check failed against official ASF $expected"
	}

	Write-Host "OK: official ASF $expected loaded the plugin, Status answered, and simulated SteamKit2 handler regression checks passed."
	$exitCode = 0
}
catch {
	Write-Host "::error::$($_.Exception.Message)"
	$exitCode = 1
	throw
}
finally {
	if ($asfProcess -and -not $asfProcess.HasExited) {
		try { Stop-Process -Id $asfProcess.Id -Force -ErrorAction SilentlyContinue } catch { }
		Start-Sleep -Seconds 1
	}

	if (Test-Path -LiteralPath $WorkRoot) {
		Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
	}
}

exit $exitCode
