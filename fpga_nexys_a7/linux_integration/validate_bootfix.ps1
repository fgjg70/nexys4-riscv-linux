param(
    [string]$BuildDir = 'C:\tmp\nx4_90f62b5_bootfix',
    [int]$WaitMinutes = 30
)

$ErrorActionPreference = 'Stop'
$workspace = Split-Path $PSScriptRoot -Parent
$deadline = (Get-Date).AddMinutes($WaitMinutes)
$recordPath = Join-Path $BuildDir 'build_record.json'
while (!(Test-Path -LiteralPath $recordPath)) {
    if ((Get-Date) -gt $deadline) { throw 'Build has not passed signoff; board was not programmed.' }
    Start-Sleep -Seconds 2
}
Push-Location $workspace
try {
    & python (Join-Path $PSScriptRoot 'collect_bootfix_build.py') --build-dir $BuildDir
    if ($LASTEXITCODE -ne 0) { throw 'Build collection or validation failed.' }
    $release = Join-Path $workspace 'build\upstream_90f62b5_bootfix'
    $evidence = Join-Path $PSScriptRoot 'hardware_90f62b5\bootfix'
    & python -u (Join-Path $PSScriptRoot 'capture_upstream_boot.py') --seconds 75 --release-dir $release --evidence-dir $evidence
    if ($LASTEXITCODE -ne 0) { throw 'Corrected FPGA configuration did not reach BootROM UART.' }
    & python -u (Join-Path $PSScriptRoot 'boot_existing_linux619.py') --resume-memory --observe-seconds 180 --output-dir $evidence
    if ($LASTEXITCODE -ne 0) { throw 'Linux boot not confirmed; inspect captured UART output.' }
    Write-Output 'BOOTFIX_LINUX619_SHELL_VERIFIED'
} finally { Pop-Location }
