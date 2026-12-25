param(
    [Parameter(Mandatory = $false)]
    [string]$Version = "1.0.0",

    [Parameter(Mandatory = $false)]
    [int]$BuildNumber = 1,

    [Parameter(Mandatory = $false)]
    [string]$ReleaseNotes = "Mobile release",

    [Parameter(Mandatory = $false)]
    [string]$AppProjectPath = (Join-Path $PSScriptRoot '..\nisbat'),

    [Parameter(Mandatory = $false)]
    [string]$DeployDepotPath = (Join-Path $PSScriptRoot '..\..\Deploy_Depot'),

    [Parameter(Mandatory = $false)]
    [string]$ApkFileName = "Nisbat.apk",

    [string]$SignerSha256 = $env:NISBAT_RELEASE_SHA256,
    [string]$ApkSigner = "apksigner",
    [switch]$SkipClean,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

function Invoke-Step {
    param(
        [string]$Label,
        [scriptblock]$Action
    )

    Write-Host "[STEP] $Label" -ForegroundColor Cyan

    if ($DryRun) {
        Write-Host "       DRY RUN: skipped execution" -ForegroundColor Yellow
        return
    }

    & $Action
}

function Ensure-Path {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

$apkOutPath = Join-Path $AppProjectPath "build\app\outputs\flutter-apk\app-release.apk"
$deployAppPath = Join-Path $DeployDepotPath "apps\nisbat"
$deployApkPath = Join-Path $deployAppPath $ApkFileName
$versionJsonPath = Join-Path $deployAppPath "version.json"

Write-Host "=== Mobile Release Pipeline (APK) ===" -ForegroundColor Green
Write-Host "Project:      $AppProjectPath"
Write-Host "Deploy depot: $DeployDepotPath"
Write-Host "Target APK:   $deployApkPath"
Write-Host "Version:      $Version+$BuildNumber"

if (-not (Test-Path -LiteralPath $AppProjectPath)) {
    throw "App project path not found: $AppProjectPath"
}

if (-not $DryRun -and $SignerSha256 -notmatch '^[a-fA-F0-9]{64}$') {
    throw "Set NISBAT_RELEASE_SHA256 to the approved signing certificate SHA-256 (64 hex digits)."
}

Push-Location $AppProjectPath
try {
    if (-not $SkipClean) {
        Invoke-Step -Label "flutter clean" -Action { flutter clean
            if ($LASTEXITCODE -ne 0) { throw 'Flutter clean failed' }
        }
    }

    Invoke-Step -Label "flutter pub get" -Action { flutter pub get
        if ($LASTEXITCODE -ne 0) { throw 'Dependency resolution failed' }
    }
    Invoke-Step -Label "flutter build apk --release" -Action { flutter build apk --release
        if ($LASTEXITCODE -ne 0) { throw 'Release build failed' }
    }

    if (-not $DryRun) {
        if (-not (Test-Path -LiteralPath $apkOutPath)) {
            throw "Build finished but APK not found: $apkOutPath"
        }

        & "$PSScriptRoot/verify_apk.ps1" -Apk $apkOutPath -SignerSha256 $SignerSha256 -ApkSigner $ApkSigner
        Ensure-Path -Path $deployAppPath
        Invoke-Step -Label "Copy APK to deploy depot" -Action {
            Copy-Item -LiteralPath $apkOutPath -Destination $deployApkPath -Force
        }

        $versionObject = [ordered]@{
            version   = $Version
            build     = $BuildNumber
            updatedAt = (Get-Date).ToUniversalTime().ToString("o")
            file      = $ApkFileName
            notes     = $ReleaseNotes
        }

        Invoke-Step -Label "Write version.json" -Action {
            $json = $versionObject | ConvertTo-Json -Depth 4
            Set-Content -LiteralPath $versionJsonPath -Value $json -Encoding UTF8
        }
    }
    else {
        Write-Host "[DRY RUN] Would copy $apkOutPath -> $deployApkPath"
        Write-Host "[DRY RUN] Would write $versionJsonPath"
    }
}
finally {
    Pop-Location
}

Write-Host "Release pipeline finished successfully." -ForegroundColor Green
