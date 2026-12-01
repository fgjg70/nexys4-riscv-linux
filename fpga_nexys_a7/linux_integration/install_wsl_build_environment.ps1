$ErrorActionPreference = 'Stop'
$evidence = Join-Path $PSScriptRoot 'hardware_90f62b5'
New-Item -ItemType Directory -Path $evidence -Force | Out-Null
$log = Join-Path $evidence 'wsl_install.log'
Start-Transcript -LiteralPath $log -Append
try {
    & wsl.exe --install --distribution Ubuntu-24.04 --web-download --no-launch
    $result = $LASTEXITCODE
    @{ exit_code = $result; time = (Get-Date).ToString('o'); automatic_restart_requested = $false } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $evidence 'wsl_install_status.json') -Encoding UTF8
    if ($result -ne 0 -and $result -ne 3010) { throw "WSL installation returned $result" }
} finally { Stop-Transcript }
