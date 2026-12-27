param(
    [string]$BuildTools = "$env:LOCALAPPDATA\Android\Sdk\build-tools\36.1.0",
    [switch]$EnablePushWakeups
)
$ErrorActionPreference = 'Stop'
$signing = Join-Path $env:LOCALAPPDATA 'Nisbat\Signing'
$pin = (Get-Content -LiteralPath "$signing\certificate.sha256" -Raw).Trim()
if ($pin -notmatch '^[a-fA-F0-9]{64}$' -or
    (Get-FileHash -LiteralPath "$signing\nisbat-release.cer").Hash -ne $pin) {
    throw 'Unexpected Nisbat release certificate'
}
$password = ConvertTo-SecureString (Get-Content -LiteralPath "$signing\keystore-password.dpapi" -Raw)
$previous = $env:NISBAT_RELEASE_STORE_PASSWORD
Push-Location "$PSScriptRoot\..\nisbat"
try {
    $env:NISBAT_RELEASE_STORE_PASSWORD = [Net.NetworkCredential]::new('', $password).Password
    $options = @()
    if ($EnablePushWakeups) { $options += '--dart-define=ENABLE_PUSH_WAKEUPS=true' }
    flutter build apk --release --no-pub --target-platform 'android-arm,android-arm64' @options
    if ($LASTEXITCODE -ne 0) { throw 'Android release build failed' }
} finally {
    $env:NISBAT_RELEASE_STORE_PASSWORD = $previous
    $password.Dispose()
    Pop-Location
}
$apk = (Resolve-Path "$PSScriptRoot\..\nisbat\build\app\outputs\flutter-apk\app-release.apk").Path
& "$PSScriptRoot\verify_apk.ps1" -Apk $apk -SignerSha256 $pin -ApkSigner "$BuildTools\apksigner.bat"
$info = & "$BuildTools\aapt.exe" dump badging $apk
if ($LASTEXITCODE -ne 0 -or ($info -match '^application-debuggable') -or
    !($info -match "^package: name='com\.example\.nisbat' ") -or
    !($info -match "^native-code: 'arm64-v8a' 'armeabi-v7a'\s*$")) {
    throw 'Unexpected release package, debug flag or phone architectures'
}
Get-FileHash -LiteralPath $apk -Algorithm SHA256
