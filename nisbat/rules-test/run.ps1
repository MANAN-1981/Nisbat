param(
    [Parameter(Mandatory)][string]$EmulatorJar,
    [string]$Java = 'java'
)
$ErrorActionPreference = 'Stop'
$jar = (Resolve-Path -LiteralPath $EmulatorJar).Path
Push-Location $PSScriptRoot
try {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $options = @{}
    if ($env:OS -eq 'Windows_NT') { $options.WindowStyle = 'Hidden' }
    $process = Start-Process -FilePath $Java @options -PassThru -ArgumentList @(
        '-jar', ('"' + $jar + '"'), '--host', '127.0.0.1', '--port', $port,
        '--project_id', 'demo-nisbat', '--rules', '../firestore.rules'
    )
    $env:NISBAT_TEST_PORT = "$port"
    for ($i=0; $i -lt 80; $i++) {
        if ($process.HasExited) { throw "Emulator exited during startup" }
        try {
            $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $port)
            $client.Dispose()
            break
        } catch { Start-Sleep -Milliseconds 250 }
    }
    if ($i -eq 80) { throw "Emulator startup timed out" }
    node --test policy.test.js
    if ($LASTEXITCODE -ne 0) { throw "Policy tests failed" }
} finally {
    if ($process -and !$process.HasExited) {
        $process.Kill($true)
        $process.WaitForExit()
    }
    Remove-Item Env:NISBAT_TEST_PORT -ErrorAction SilentlyContinue
    Pop-Location
}
