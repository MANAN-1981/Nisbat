param(
    [Parameter(Mandatory)][string]$BuildTools,
    [string]$Apk = "$PSScriptRoot/../nisbat/build/app/outputs/flutter-apk/app-debug.apk"
)
$ErrorActionPreference = 'Stop'
$signer = Join-Path $BuildTools 'apksigner.bat'
$aapt = Join-Path $BuildTools 'aapt2.exe'
$verify = Join-Path $PSScriptRoot 'verify_apk.ps1'

function Get-TestCertificateHash([string]$Path) {
    $output = & $signer verify --print-certs $Path
    if ($LASTEXITCODE -ne 0) { throw 'APK does not verify' }
    $line = $output | Select-String '^Signer #1 certificate SHA-256 digest: ([a-fA-F0-9]{64})$'
    if (!$line) { throw 'No certificate found' }
    return $line.Matches[0].Groups[1].Value
}

function Assert-RejectedSigner([string]$Path, [string]$Pin) {
    try {
        & $verify -Apk $Path -SignerSha256 $Pin -ApkSigner $signer
    } catch {
        if ($_.Exception.Message -eq 'Unapproved APK signer') { return }
        throw
    }
    throw 'Unexpected signer accepted'
}

$manifest = & $aapt dump xmltree --file AndroidManifest.xml $Apk
if ($LASTEXITCODE -ne 0 -or !($manifest -match 'usesCleartextTraffic.*=false') -or
    !($manifest -match 'networkSecurityConfig.*=@')) { throw 'Unexpected network manifest' }
$policy = & $aapt dump xmltree --file res/xml/network_security_config.xml $Apk
if ($LASTEXITCODE -ne 0 -or !($policy -match 'cleartextTrafficPermitted=false') -or
    ($policy -match 'cleartextTrafficPermitted=true')) { throw 'Unexpected network policy' }
Write-Output 'PASS packaged manifest and cleartext policy'
Assert-RejectedSigner $Apk (Get-TestCertificateHash $Apk)
Write-Output 'PASS debug APK verifies and the release gate rejects its certificate'

# The fixture contains just the manifest. No app code, real keystore or depot is used.
$dir = [System.IO.Directory]::CreateTempSubdirectory('nisbat-cert-')
try {
    $source = Join-Path $dir.FullName 'fixture.zip'
    $signed = Join-Path $dir.FullName 'fixture.apk'
    $store = Join-Path $dir.FullName 'fixture.p12'
    $archive = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Apk).Path)
    $fixture = [System.IO.Compression.ZipFile]::Open($source, 'Create')
    try {
        $inputFile = $archive.GetEntry('AndroidManifest.xml').Open()
        $outputFile = $fixture.CreateEntry('AndroidManifest.xml').Open()
        try { $inputFile.CopyTo($outputFile) } finally { $inputFile.Dispose()
            $outputFile.Dispose()
        }
    } finally { $fixture.Dispose()
        $archive.Dispose()
    }
    $password = [Guid]::NewGuid().ToString('N')
    & "$env:JAVA_HOME/bin/keytool.exe" -genkeypair -alias fixture -keystore $store -storetype PKCS12 -storepass $password -dname 'CN=Nisbat Local Test' -keyalg RSA -keysize 2048 -validity 1
    if ($LASTEXITCODE -ne 0) { throw 'Fixture certificate creation failed' }
    & $signer sign --ks $store --ks-pass "pass:$password" --in $source --out $signed
    if ($LASTEXITCODE -ne 0) { throw 'Fixture signing failed' }
    $expected = Get-TestCertificateHash $signed
    & $verify -Apk $signed -ApkSigner $signer -SignerSha256 $expected
    Assert-RejectedSigner $signed ('0' * 64)
    Write-Output 'PASS disposable signer accepted only with matching certificate pin'
} finally {
    foreach ($file in @($store, $signed, "$signed.idsig", $source)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
    }
    $dir.Delete()
}
