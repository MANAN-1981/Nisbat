param(
    [Parameter(Mandatory)][string]$Apk,
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$SignerSha256,
    [string]$ApkSigner = 'apksigner'
)
$ErrorActionPreference = 'Stop'
$result = & $ApkSigner verify --print-certs $Apk
if ($LASTEXITCODE -ne 0) { throw 'APK signature verification failed' }
$digests = @($result | Select-String '^Signer #\d+ certificate SHA-256 digest: ([a-fA-F0-9]{64})$')
if ($digests.Count -ne 1 -or $digests[0].Matches[0].Groups[1].Value -ne $SignerSha256 -or
    ($result -match 'certificate DN: .*CN=Android Debug')) {
    throw 'Unapproved APK signer'
}
