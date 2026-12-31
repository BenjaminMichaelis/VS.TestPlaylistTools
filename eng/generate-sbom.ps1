#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Generates a CycloneDX SBOM (JSON) for each published package.

.DESCRIPTION
    Writes <PackageId>.cdx.json to -Output for each package, listing its NuGet dependencies, direct and transitive.

    The trx-to-vsplaylist SBOM includes the two library projects as components. The tool package
    bundles them (and Native AOT compiles everything into one binary), so a consumer's NuGet
    dependency graph cannot show them.

    Build-only packages (SourceLink, ILLink tasks) are referenced with PrivateAssets=all and never
    ship, so they are excluded along with their transitive dependencies.

    The project version comes from the Version environment variable, which MSBuild reads as a
    property during the tool's restore. That keeps project-reference components at the package version
    instead of 1.0.0.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Version,

    [Parameter(Mandatory)]
    [string]$Output,

    [string]$Configuration = 'Release'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$repoRoot = Split-Path -Parent $PSScriptRoot
$buildOnlyPackages = @(
    'Microsoft.SourceLink.GitHub'
    'Microsoft.SourceLink.Common'
    'Microsoft.Build.Tasks.Git'
    'Microsoft.NET.ILLink.Tasks'
) -join ','
$packages = @(
    @{ Project = 'VSTestPlaylistTools'; Type = 'Library' }
    @{ Project = 'VSTestPlaylistTools.TrxToPlaylistConverter'; Type = 'Library' }
    @{ Project = 'trx-to-vsplaylist'; Type = 'Application' }
)

New-Item -ItemType Directory -Force -Path $Output | Out-Null
$Output = (Resolve-Path $Output).Path

Push-Location $repoRoot
$previousVersion = $env:Version
try {
    dotnet tool restore
    $env:Version = $Version
    foreach ($package in $packages) {
        $packageId = $package.Project
        dotnet tool run dotnet-CycloneDX (Join-Path $repoRoot "$($package.Project)/$($package.Project).csproj") `
            --output $Output `
            --filename "$packageId.cdx.json" `
            --output-format Json `
            --configuration $Configuration `
            --set-name $packageId `
            --set-version $Version `
            --set-type $package.Type `
            --include-project-references `
            --set-nuget-purl `
            --exclude-filter $buildOnlyPackages
    }
}
finally {
    $env:Version = $previousVersion
    Pop-Location
}

foreach ($package in $packages) {
    $path = Join-Path $Output "$($package.Project).cdx.json"
    $bom = Get-Content $path -Raw | ConvertFrom-Json
    $expectedPurl = "pkg:nuget/$($package.Project)@$Version"
    if ($bom.metadata.component.purl -ne $expectedPurl) {
        throw "$path has metadata purl '$($bom.metadata.component.purl)', expected '$expectedPurl'"
    }
    $staleReferences = @($bom.components | Where-Object { $_.name -like 'VSTestPlaylistTools*' -and $_.version -ne $Version })
    if ($staleReferences.Count) {
        throw "$path has project references at the wrong version: $(($staleReferences | ForEach-Object { "$($_.name)@$($_.version)" }) -join ', ')"
    }
    Write-Host "$($package.Project): $(@($bom.components).Count) components -> $path"
    $bom.components | Sort-Object name | ForEach-Object { Write-Host "  $($_.purl)" }
}
