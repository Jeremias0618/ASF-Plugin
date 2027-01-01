#!/usr/bin/env pwsh
# Aligns ASFBotSocial PackageReference versions with ArchiSteamFarm Directory.Packages.props
# from an exact ASF tag. Updates only packages the plugin already references.
# Required shared packages must exist in both the plugin and ASF. Independent packages
# such as JetBrains.Annotations stay untouched. Stops if a version cannot be read reliably.
param(
	[Parameter(Mandatory = $true)][string] $AsfVersion,
	[Parameter(Mandatory = $false)][string] $CsprojPath = "",
	[Parameter(Mandatory = $false)][string] $PackagesPropsPath = "",
	[Parameter(Mandatory = $false)][string] $SummaryPath = "",
	[Parameter(Mandatory = $false)][switch] $DryRun
)

$ErrorActionPreference = "Stop"

# Compile-against-host packages that must stay aligned with ArchiSteamFarm.
$RequiredSharedPackages = @(
	"Microsoft.AspNetCore.OpenApi",
	"SteamKit2",
	"System.Composition.AttributedModel"
)

function Fail([string] $Message) {
	Write-Host "::error::$Message"
	throw $Message
}

function Test-AsfTag([string] $Version) {
	return $Version -match '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
}

function Test-ReliableNuGetVersion([string] $Version) {
	if ([string]::IsNullOrWhiteSpace($Version)) { return $false }
	if ($Version -match '\$\(') { return $false }
	if ($Version -match '[\[\]\(\),\*\s]') { return $false }
	# Exact NuGet versions only, including prereleases such as 4.0.0-beta.3 and 4.0.0-Beta.4.
	return $Version -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\.(0|[1-9]\d*))?(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
}

function Test-RequiredSharedPackage([string] $Name) {
	foreach ($required in $RequiredSharedPackages) {
		if ($Name -ieq $required) { return $true }
	}
	return $false
}

function Get-XmlDocument([string] $Path) {
	$xml = New-Object System.Xml.XmlDocument
	$xml.PreserveWhitespace = $true
	try {
		$xml.Load($Path)
	} catch {
		Fail "Could not parse XML file '$Path': $($_.Exception.Message)"
	}
	if ($null -eq $xml.DocumentElement) {
		Fail "XML file '$Path' has no document element"
	}
	return $xml
}

function Get-AsfPackageMap([string] $PropsPath) {
	$xml = Get-XmlDocument $PropsPath
	$nodes = $xml.SelectNodes("//*[local-name()='PackageVersion']")
	if ($null -eq $nodes -or $nodes.Count -eq 0) {
		Fail "No PackageVersion entries found in '$PropsPath'"
	}

	$map = @{}
	foreach ($node in $nodes) {
		$name = [string]$node.GetAttribute("Include")
		if ([string]::IsNullOrWhiteSpace($name)) {
			$name = [string]$node.GetAttribute("Update")
		}
		$version = [string]$node.GetAttribute("Version")
		if ([string]::IsNullOrWhiteSpace($version) -and $node.HasChildNodes) {
			$versionNode = $node.SelectSingleNode("*[local-name()='Version']")
			if ($null -ne $versionNode) { $version = [string]$versionNode.InnerText }
		}

		if ([string]::IsNullOrWhiteSpace($name)) {
			Fail "PackageVersion entry in '$PropsPath' is missing Include/Update"
		}
		if (-not (Test-ReliableNuGetVersion $version)) {
			Fail "ASF package '$name' has an unreliable version '$version' in '$PropsPath'"
		}
		if ($map.ContainsKey($name) -and $map[$name] -cne $version) {
			Fail "ASF package '$name' is defined more than once with conflicting versions"
		}
		$map[$name] = $version
	}
	return $map
}

function Get-PluginPackageRefs([string] $ProjectPath) {
	$xml = Get-XmlDocument $ProjectPath
	$nodes = $xml.SelectNodes("//*[local-name()='PackageReference']")
	if ($null -eq $nodes -or $nodes.Count -eq 0) {
		Fail "No PackageReference entries found in '$ProjectPath'"
	}

	$refs = @()
	$seen = @{}
	foreach ($node in $nodes) {
		$name = [string]$node.GetAttribute("Include")
		if ([string]::IsNullOrWhiteSpace($name)) {
			$name = [string]$node.GetAttribute("Update")
		}
		$version = [string]$node.GetAttribute("Version")
		if ([string]::IsNullOrWhiteSpace($version) -and $node.HasChildNodes) {
			$versionNode = $node.SelectSingleNode("*[local-name()='Version']")
			if ($null -ne $versionNode) { $version = [string]$versionNode.InnerText }
		}
		if ([string]::IsNullOrWhiteSpace($name)) {
			Fail "PackageReference in '$ProjectPath' is missing Include/Update"
		}
		if ($seen.ContainsKey($name)) {
			Fail "PackageReference '$name' is declared more than once in '$ProjectPath'"
		}
		$seen[$name] = $true
		$refs += [pscustomobject]@{
			Name    = $name
			Version = $version
		}
	}
	return $refs
}

$originalCsproj = $null
$csprojWritten = $false
$downloadedProps = $false
$PackagesPropsPathResolved = $PackagesPropsPath

try {
	if (-not (Test-AsfTag $AsfVersion)) {
		Fail "ASF version '$AsfVersion' is not an exact four-part tag"
	}

	$repoRoot = (Resolve-Path -LiteralPath (Join-Path (Join-Path $PSScriptRoot "..") "..")).Path
	if ([string]::IsNullOrWhiteSpace($CsprojPath)) {
		$CsprojPath = Join-Path (Join-Path $repoRoot "ASFBotSocial") "ASFBotSocial.csproj"
	}
	$CsprojPath = (Resolve-Path -LiteralPath $CsprojPath).Path
	$originalCsproj = [System.IO.File]::ReadAllText($CsprojPath)

	if ([string]::IsNullOrWhiteSpace($PackagesPropsPathResolved)) {
		$PackagesPropsPathResolved = Join-Path ([System.IO.Path]::GetTempPath()) ("asf-packages-" + [guid]::NewGuid().ToString("n") + ".props")
		$downloadedProps = $true
		$url = "https://raw.githubusercontent.com/JustArchiNET/ArchiSteamFarm/$AsfVersion/Directory.Packages.props"
		Write-Host "Downloading $url"
		try {
			[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
			Invoke-WebRequest -Uri $url -OutFile $PackagesPropsPathResolved -UseBasicParsing
		} catch {
			Fail "Could not download Directory.Packages.props for ASF tag '$AsfVersion': $($_.Exception.Message)"
		}
	} else {
		$PackagesPropsPathResolved = (Resolve-Path -LiteralPath $PackagesPropsPathResolved).Path
	}

	$asfPackages = Get-AsfPackageMap $PackagesPropsPathResolved
	$pluginRefs = Get-PluginPackageRefs $CsprojPath
	$pluginNames = @{}
	foreach ($ref in $pluginRefs) {
		$pluginNames[$ref.Name] = $true
	}

	foreach ($requiredName in $RequiredSharedPackages) {
		if (-not $pluginNames.ContainsKey($requiredName)) {
			Fail "Required shared package '$requiredName' is missing from '$CsprojPath'"
		}
		if (-not $asfPackages.ContainsKey($requiredName)) {
			Fail "Required shared package '$requiredName' is not defined by ASF $AsfVersion Directory.Packages.props"
		}
	}

	$updatedText = $originalCsproj
	$changed = @()
	$unchanged = @()
	$skipped = @()

	foreach ($ref in $pluginRefs) {
		if (-not $asfPackages.ContainsKey($ref.Name)) {
			if (Test-RequiredSharedPackage $ref.Name) {
				Fail "Required shared package '$($ref.Name)' is not defined by ASF $AsfVersion Directory.Packages.props"
			}
			$skipped += $ref
			Write-Host "SKIP: $($ref.Name) $($ref.Version) is not defined by ASF $AsfVersion"
			continue
		}

		$required = [string]$asfPackages[$ref.Name]
		if (-not (Test-ReliableNuGetVersion $ref.Version)) {
			Fail "Plugin package '$($ref.Name)' has an unreliable version '$($ref.Version)'"
		}

		if ($ref.Version -ceq $required) {
			$unchanged += [pscustomobject]@{ Name = $ref.Name; Version = $required }
			Write-Host "OK: $($ref.Name) already $required"
			continue
		}

		$pattern = '(<PackageReference\b[^>]*\bInclude="' + [regex]::Escape($ref.Name) + '"[^>]*\bVersion=")(' + [regex]::Escape($ref.Version) + ')(")'
		$found = [regex]::Matches($updatedText, $pattern)
		if ($found.Count -ne 1) {
			Fail "Could not uniquely update $($ref.Name) Version=`"$($ref.Version)`" in '$CsprojPath' (matches=$($found.Count))"
		}

		$updatedText = [regex]::Replace($updatedText, $pattern, ('${1}' + $required + '${3}'))
		$changed += [pscustomobject]@{
			Name     = $ref.Name
			Previous = $ref.Version
			Required = $required
		}
		Write-Host "UPDATE: $($ref.Name) $($ref.Version) -> $required"
	}

	if (-not $DryRun -and $changed.Count -gt 0) {
		$utf8 = New-Object System.Text.UTF8Encoding $false
		[System.IO.File]::WriteAllText($CsprojPath, $updatedText, $utf8)
		$csprojWritten = $true
	} elseif ($DryRun) {
		Write-Host "DryRun: csproj left unchanged"
	}

	$summary = New-Object System.Text.StringBuilder
	[void]$summary.AppendLine("## Shared NuGet dependencies")
	[void]$summary.AppendLine("Aligned with ArchiSteamFarm ``Directory.Packages.props`` at tag ``$AsfVersion``.")
	[void]$summary.AppendLine("Required shared packages: $($RequiredSharedPackages -join ', ').")
	[void]$summary.AppendLine("Only packages already referenced by ASFBotSocial are considered.")
	[void]$summary.AppendLine("")
	if ($changed.Count -eq 0) {
		[void]$summary.AppendLine("- Shared NuGet dependencies already match ASF ``$AsfVersion``.")
	} else {
		[void]$summary.AppendLine("| Package | Previous | ASF $AsfVersion |")
		[void]$summary.AppendLine("|---------|----------|----------------|")
		foreach ($item in $changed) {
			[void]$summary.AppendLine("| ``$($item.Name)`` | ``$($item.Previous)`` | ``$($item.Required)`` |")
		}
	}
	if ($unchanged.Count -gt 0) {
		[void]$summary.AppendLine("")
		[void]$summary.AppendLine("Unchanged shared packages:")
		foreach ($item in $unchanged) {
			[void]$summary.AppendLine("- ``$($item.Name)`` ``$($item.Version)``")
		}
	}
	if ($skipped.Count -gt 0) {
		[void]$summary.AppendLine("")
		[void]$summary.AppendLine("Left untouched (not defined by ASF):")
		foreach ($item in $skipped) {
			[void]$summary.AppendLine("- ``$($item.Name)`` ``$($item.Version)``")
		}
	}

	$summaryText = $summary.ToString().TrimEnd() + [Environment]::NewLine
	Write-Host $summaryText
	if (-not [string]::IsNullOrWhiteSpace($SummaryPath)) {
		$summaryDir = Split-Path -Parent $SummaryPath
		if (-not [string]::IsNullOrWhiteSpace($summaryDir) -and -not (Test-Path -LiteralPath $summaryDir)) {
			New-Item -ItemType Directory -Force -Path $summaryDir | Out-Null
		}
		$utf8 = New-Object System.Text.UTF8Encoding $false
		[System.IO.File]::WriteAllText($SummaryPath, $summaryText, $utf8)
	}
}
catch {
	if ($csprojWritten -and $null -ne $originalCsproj -and -not [string]::IsNullOrWhiteSpace($CsprojPath) -and (Test-Path -LiteralPath $CsprojPath)) {
		$utf8 = New-Object System.Text.UTF8Encoding $false
		[System.IO.File]::WriteAllText($CsprojPath, $originalCsproj, $utf8)
		Write-Host "Restored '$CsprojPath' after a failed update"
	}
	if ($_.Exception.Message) {
		Write-Host "::error::$($_.Exception.Message)"
	}
	exit 1
}
finally {
	if ($downloadedProps -and -not [string]::IsNullOrWhiteSpace($PackagesPropsPathResolved) -and (Test-Path -LiteralPath $PackagesPropsPathResolved)) {
		Remove-Item -LiteralPath $PackagesPropsPathResolved -Force -ErrorAction SilentlyContinue
	}
}

exit 0
