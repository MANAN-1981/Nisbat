param(
    [Parameter(Mandatory)][string]$EmulatorJar,
    [string]$Java = 'java'
)
$ErrorActionPreference = 'Stop'
$jar = (Resolve-Path -LiteralPath $EmulatorJar).Path
if ((Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash -ne 'b70d99344caf17c98b6f910fa8f6edf32a7c016cb1035e8915f70d38901eb97f') {
    throw 'Expected the official Realtime Database emulator v4.11.2'
}
$previous = $env:FIREBASE_DATABASE_EMULATOR_HOST
$process = $null
Push-Location $PSScriptRoot
try {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $options = @{}
    if ($env:OS -eq 'Windows_NT') { $options.WindowStyle = 'Hidden' }
    $process = Start-Process -FilePath $Java @options -PassThru -ArgumentList @(
        '-jar', ('"' + $jar + '"'), '--host', '127.0.0.1', '--port', $port
    )
    for ($i=0; $i -lt 80; $i++) {
        if ($process.HasExited) { throw 'Realtime Database emulator exited during startup' }
        try {
            $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $port)
            $client.Dispose()
            break
        } catch { Start-Sleep -Milliseconds 250 }
    }
    if ($i -eq 80) { throw 'Realtime Database emulator startup timed out' }
    $env:FIREBASE_DATABASE_EMULATOR_HOST = "127.0.0.1:$port"
    # The database emulator accepts rules over its local REST API.
    Invoke-RestMethod -Method Put -Uri "http://127.0.0.1:$port/.settings/rules.json?ns=demo-nisbat" `
        -Headers @{ Authorization = 'Bearer owner' } -ContentType 'application/json' `
        -InFile '../database.rules.json' -TimeoutSec 15 | Out-Null
    node --test database.test.js
    if ($LASTEXITCODE -ne 0) { throw 'Realtime Database tests failed' }
} finally {
    $env:FIREBASE_DATABASE_EMULATOR_HOST = $previous
    Pop-Location
    if ($process -and !$process.HasExited) {
        # The Windows Java launcher can start the JVM as a child process.
        $process.Kill($true)
        $process.WaitForExit()
    }
}
