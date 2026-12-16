#!/usr/bin/env pwsh
# Probes POST /Api/BotSocial/{bot}/OwnReviews/{appId}/Edit against official ASF + plugin DLL.
# Uses a disabled (disconnected) bot so the controller must return the domain 503
# "Bot is not connected" — proves the new route is wired without mutating a real review.
param(
	[Parameter(Mandatory = $true)][string] $PluginDll,
	[Parameter(Mandatory = $true)][string] $ExpectedAsfVersion,
	[Parameter(Mandatory = $false)][int] $AppId = 570,
	[Parameter(Mandatory = $false)][int] $TimeoutSec = 120
)

$ErrorActionPreference = "Stop"
$PluginDll = (Resolve-Path -LiteralPath $PluginDll).Path
$runningOnWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
	[System.Runtime.InteropServices.OSPlatform]::Windows
)
$asset = if ($runningOnWindows) { "ASF-win-x64.zip" } else { "ASF-linux-x64.zip" }
$downloadUrl = "https://github.com/JustArchiNET/ArchiSteamFarm/releases/download/$ExpectedAsfVersion/$asset"
$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("asf-edit-probe-" + [guid]::NewGuid().ToString("n"))
$ipcPassword = "ci-edit-" + [guid]::NewGuid().ToString("n").Substring(0, 12)
$botName = "Smoke"
$IpcPort = Get-Random -Minimum 18000 -Maximum 28000
$asfProcess = $null

try {
	New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null
	$zipPath = Join-Path $WorkRoot $asset
	Write-Host "Downloading $downloadUrl"
	Invoke-WebRequest -Uri $downloadUrl -OutFile $zipPath -UseBasicParsing
	$asfHome = Join-Path $WorkRoot "asf"
	Expand-Archive -LiteralPath $zipPath -DestinationPath $asfHome -Force

	$exeName = if ($runningOnWindows) { "ArchiSteamFarm.exe" } else { "ArchiSteamFarm" }
	$exe = Get-ChildItem -Path $asfHome -Filter $exeName -Recurse -File |
		Where-Object { $_.DirectoryName -notmatch '[\\/]config([\\/]|$)' } |
		Select-Object -First 1
	if (-not $exe) { throw "ASF binary not found" }

	$configDir = Join-Path $exe.DirectoryName "config"
	$pluginsDir = Join-Path $exe.DirectoryName (Join-Path "plugins" "ASFBotSocial")
	New-Item -ItemType Directory -Force -Path $configDir, $pluginsDir | Out-Null
	Copy-Item -Force -LiteralPath $PluginDll (Join-Path $pluginsDir "ASFBotSocial.dll")

	Set-Content (Join-Path $configDir "ASF.json") -Encoding utf8 -Value @"
{ "Headless": true, "IPC": true, "IPCPassword": "$ipcPassword", "UpdateChannel": 0, "AutoRestart": false }
"@
	Set-Content (Join-Path $configDir "IPC.config") -Encoding utf8 -Value @"
{ "Kestrel": { "Endpoints": { "HTTP": { "Url": "http://127.0.0.1:$IpcPort" } } } }
"@
	Set-Content (Join-Path $configDir "$botName.json") -Encoding utf8 -Value '{ "Enabled": false }'

	if (-not $runningOnWindows) { & chmod +x $exe.FullName }

	$stdoutLog = Join-Path $WorkRoot "stdout.log"
	$stderrLog = Join-Path $WorkRoot "stderr.log"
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

	$auth = @{ Authentication = $ipcPassword }
	$base = "http://127.0.0.1:$IpcPort"
	$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
	$ready = $false
	while ([DateTime]::UtcNow -lt $deadline) {
		Start-Sleep -Seconds 2
		if ($asfProcess.HasExited) { throw "ASF exited early $($asfProcess.ExitCode)" }
		try {
			$null = Invoke-WebRequest -Uri "$base/Api/BotSocial/$botName/Status" -Headers $auth -TimeoutSec 5 -UseBasicParsing
			$ready = $true
			break
		} catch { }
	}
	if (-not $ready) { throw "Status not ready within ${TimeoutSec}s" }

	$body = @{
		Recommended = $true
		Text = "probe edit route - disconnected bot"
		ConfirmRatingReset = $false
	} | ConvertTo-Json

	$uri = "$base/Api/BotSocial/$botName/OwnReviews/$AppId/Edit"
	Write-Host "POST $uri"
	try {
		$response = Invoke-WebRequest -Uri $uri -Method Post -Headers $auth -Body $body -ContentType "application/json" -TimeoutSec 15 -UseBasicParsing
		throw "Expected domain error for disconnected bot, got HTTP $([int]$response.StatusCode): $($response.Content)"
	} catch {
		$resp = $_.Exception.Response
		if (-not $resp) { throw }
		$code = [int]$resp.StatusCode
		$reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
		$text = $reader.ReadToEnd()
		Write-Host "HTTP $code body=$text"
		if ($code -ne 503) {
			throw "Expected HTTP 503 (bot not connected), got $code"
		}
		if ($text -notmatch 'not connected|Bot is not connected') {
			throw "Expected disconnected-bot domain message, got: $text"
		}
	}

	# Legacy PUT must not be the edit contract anymore (404 or method not allowed is fine).
	try {
		$legacy = Invoke-WebRequest -Uri "$base/Api/BotSocial/$botName/OwnReviews/$AppId" -Method Put -Headers $auth -Body $body -ContentType "application/json" -TimeoutSec 10 -UseBasicParsing
		Write-Host "::warning::Legacy PUT unexpectedly succeeded HTTP $([int]$legacy.StatusCode)"
	} catch {
		$legacyCode = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
		Write-Host "OK: legacy PUT not accepted (HTTP $legacyCode)"
	}

	Write-Host "OK: POST /OwnReviews/{appId}/Edit reached the controller (domain 503 for disconnected bot)."
}
finally {
	if ($asfProcess -and -not $asfProcess.HasExited) {
		Stop-Process -Id $asfProcess.Id -Force -ErrorAction SilentlyContinue
	}
	if (Test-Path $WorkRoot) {
		Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
	}
}
