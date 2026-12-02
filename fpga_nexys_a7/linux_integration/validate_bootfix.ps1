param(
    [string]$BuildDir = 'C:\tmp\nx4_4cff6a5_linux',
    [int]$WaitMinutes = 45,
    [string]$EvidenceDir,
    [switch]$DeployTerminal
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
    $record = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
    $version = $record.source_commit.Substring(0,7)
    $suffix = if ($record.source_tree_clean) { 'linux' } else { 'bootfix' }
    if ($record.artifact_variant) { $suffix = $record.artifact_variant }
    $release = Join-Path $workspace "build\upstream_${version}_${suffix}"
    $evidence = if ($version -eq '90f62b5') {
        Join-Path $PSScriptRoot 'hardware_90f62b5\bootfix'
    } else {
        Join-Path $PSScriptRoot "hardware_$version"
    }
    if ($EvidenceDir) { $evidence = [IO.Path]::GetFullPath($EvidenceDir) }
    New-Item -ItemType Directory -Path $evidence -Force | Out-Null
    & python -u (Join-Path $PSScriptRoot 'capture_upstream_boot.py') --seconds 75 --release-dir $release --evidence-dir $evidence
    if ($LASTEXITCODE -ne 0) { throw 'Corrected FPGA configuration did not reach BootROM UART.' }
    & python -u (Join-Path $PSScriptRoot 'boot_existing_linux619.py') --resume-memory --observe-seconds 180 --output-dir $evidence --build-record (Join-Path $release 'build_record.json')
    if ($LASTEXITCODE -ne 0) { throw 'Linux boot not confirmed; inspect captured UART output.' }
    if ($DeployTerminal) {
        & python -u (Join-Path $PSScriptRoot 'deploy_upstream_terminal.py') --output-dir $evidence
        if ($LASTEXITCODE -ne 0) { throw 'Linux booted, but terminal deployment failed; inspect the setup log.' }
        if ($record.vga_pipeline_fix) {
            & python -u (Join-Path $PSScriptRoot 'verify_running_linux.py') --output-dir $evidence
            if ($LASTEXITCODE -ne 0) { throw 'Linux terminal or VGA underrun validation failed; inspect runtime output.' }
        }
    }
    Write-Output 'BOOTFIX_LINUX619_SHELL_VERIFIED'
} finally { Pop-Location }
