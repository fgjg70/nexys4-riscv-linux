param(
    [string]$VivadoHome = 'E:\Vivado\2018.3',
    [string]$OutputDir = 'C:\tmp\nx4_4cff6a5_linux',
    [string]$ExpectedCommit = '4cff6a5e13ed2d106511d278b72fd8576a6e2527',
    [ValidateSet('project', 'synth', 'bitstream')]
    [string]$Mode = 'bitstream',
    [ValidateSet('linux', 'bist')]
    [string]$BootRom = 'linux',
    [switch]$Verify,
    [switch]$AllowBootRedirectFix,
    [switch]$AllowCallRetireFix
)

$ErrorActionPreference = 'Stop'
$repo = Join-Path $PSScriptRoot 'nexys4-riscv-linux'
$vivadoBin = Join-Path $VivadoHome 'bin'
$vivado = Join-Path $vivadoBin 'vivado.bat'
if (!(Test-Path -LiteralPath $vivado)) { throw "Vivado not found: $vivado" }
$commit = & git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $commit -ne $expectedCommit) {
    throw "Expected upstream commit $expectedCommit; found $commit"
}
& git -C $repo diff --quiet $expectedCommit -- rtl fpga sw sim tools
$hasLocalChanges = $LASTEXITCODE -ne 0
if ($hasLocalChanges) {
    if (!$AllowBootRedirectFix -and !$AllowCallRetireFix) { throw 'Upstream sources contain local changes; review them before building.' }
    $changed = @(& git -C $repo diff --name-only $expectedCommit -- rtl fpga sw sim tools)
    if ($changed.Count -ne 1 -or $changed[0] -ne 'rtl/cpu/rv32_cpu.v') { throw 'Unexpected source changes.' }
    $original = (& git -C $repo show "${expectedCommit}:rtl/cpu/rv32_cpu.v") -join "`n"
    $expected = $original
    if ($AllowBootRedirectFix) {
        $expected = $expected.Replace('assign redirect_raw = !pred_ok', 'assign redirect_raw = id_ex_valid && !pred_ok')
    }
    if ($AllowCallRetireFix) {
        $expected = $expected.Replace('br_redir_r2     <= br_redir_r;', 'br_redir_r2     <= br_redir_r && !hold_mem;')
        $expected = $expected.Replace('.flush          (trap_enter || br_redir_r)', '.flush          (trap_enter || (br_redir_r && !hold_mem))')
    }
    $actual = (Get-Content -LiteralPath (Join-Path $repo 'rtl/cpu/rv32_cpu.v')) -join "`n"
    if ($actual -cne $expected) { throw 'Source differs from the validated boot redirect fix.' }
}
$OutputDir = [IO.Path]::GetFullPath($OutputDir)
$cpuSource = Join-Path $repo 'rtl/cpu/rv32_cpu.v'
$cpuSourceHash = (Get-FileHash -LiteralPath $cpuSource -Algorithm SHA256).Hash
$bootRedirectFix = (Get-Content -LiteralPath $cpuSource -Raw).Contains('assign redirect_raw = id_ex_valid && !pred_ok')
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
$started = Get-Date
$regressionPassed = $false
Push-Location $repo
try {
    if ($Verify) {
        $oldVivadoBin = $env:VIVADO_BIN
        try {
            $env:VIVADO_BIN = $vivadoBin
            & python -u tools/verify.py --sim xsim --all-modes 2>&1 |
                Tee-Object -FilePath (Join-Path $OutputDir 'regression.log')
            if ($LASTEXITCODE -ne 0) { throw 'Upstream simulation regression failed.' }
            $regressionPassed = $true
        } finally { $env:VIVADO_BIN = $oldVivadoBin }
    }
    $buildScript = Join-Path $repo 'fpga\nexys4_ddr\build_project.tcl'
    & $vivado -mode batch -nojournal -log (Join-Path $OutputDir 'vivado.log') `
        -source $buildScript -tclargs $OutputDir $Mode $BootRom
    if ($LASTEXITCODE -ne 0) { throw 'Upstream Vivado build failed.' }
    if ($Mode -eq 'bitstream') {
        foreach ($name in @('routed.dcp', 'top_nexys4_ddr.bit', 'top_nexys4_ddr.bin')) {
            $artifact = Get-Item -LiteralPath (Join-Path $OutputDir $name)
            if ($artifact.Length -eq 0 -or $artifact.LastWriteTime -lt $started) {
                throw "Missing or stale build artifact: $name"
            }
        }
        & $vivado -mode batch -nojournal -log (Join-Path $OutputDir 'signoff.log') `
            -source (Join-Path $PSScriptRoot 'check_upstream.tcl') -tclargs $OutputDir
        if ($LASTEXITCODE -ne 0) { throw 'Timing or DRC signoff failed; do not program this build.' }
        $signoff = Get-Content -LiteralPath (Join-Path $OutputDir 'signoff.json') -Raw | ConvertFrom-Json
        if (!$signoff.passed) { throw 'Build did not pass signoff.' }
        $finalCommit = & git -C $repo rev-parse HEAD
        if ($finalCommit -ne $commit -or (Get-FileHash -LiteralPath $cpuSource -Algorithm SHA256).Hash -ne $cpuSourceHash) {
            throw 'Sources changed during the build; verify the build inputs before programming.'
        }
        $variant = if ($AllowCallRetireFix) { 'callfix' } elseif ($hasLocalChanges) { 'bootfix' } else { 'linux' }
        $record = [ordered]@{
            source_repository = 'https://github.com/fgjg70/nexys4-riscv-linux'
            source_commit = $commit
            source_tree_clean = !$hasLocalChanges
            boot_redirect_fix = $bootRedirectFix
            local_boot_redirect_fix = $hasLocalChanges -and $AllowBootRedirectFix.IsPresent
            call_retire_fix = $AllowCallRetireFix.IsPresent
            artifact_variant = $variant
            cpu_source_sha256 = $cpuSourceHash
            boot_rom = $BootRom
            cpu_clock_hz = 100000000
            div_radix4 = $true
            regression_passed = $regressionPassed
            signoff = $signoff
            bitstream = (Join-Path $OutputDir 'top_nexys4_ddr.bit')
            bitstream_sha256 = (Get-FileHash -LiteralPath (Join-Path $OutputDir 'top_nexys4_ddr.bit') -Algorithm SHA256).Hash
            flash_image_sha256 = (Get-FileHash -LiteralPath (Join-Path $OutputDir 'top_nexys4_ddr.bin') -Algorithm SHA256).Hash
            hardware_validated = $false
        }
        $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $OutputDir 'build_record.json') -Encoding UTF8
    }
} finally { Pop-Location }
Write-Output "UPSTREAM_BUILD_COMPLETE: $OutputDir"
