param(
    [string]$GccBin = "$env:LOCALAPPDATA\CodexFPGA\tools\xpack-riscv-none-elf-gcc-15.2.0-1\bin",
    [string]$Output = (Join-Path $PSScriptRoot 'rvui.elf'),
    [ValidateSet('rvcomp', 'upstream')]
    [string]$Profile = 'rvcomp'
)

$ErrorActionPreference = 'Stop'
$gcc = Join-Path $GccBin 'riscv-none-elf-gcc.exe'
if (!(Test-Path -LiteralPath $gcc)) { throw "Compiler not found: $gcc" }
$profileFlags = @()
if ($Profile -eq 'upstream') {
    $profileFlags = @('-DNEXYS_UPSTREAM')
    if (!$PSBoundParameters.ContainsKey('Output')) { $Output = Join-Path $PSScriptRoot 'rvui_upstream.elf' }
}
& $gcc @profileFlags -march=rv32ima_zicsr_zifencei -mabi=ilp32 -O2 -ffreestanding -fno-builtin `
    -fno-stack-protector -fno-pic -fno-use-linker-plugin -fno-lto -msmall-data-limit=0 -nostdlib -static `
    '-Wl,--no-relax,-z,max-page-size=4096' -T (Join-Path $PSScriptRoot 'linux.ld') `
    (Join-Path $PSScriptRoot 'start.S') (Join-Path $PSScriptRoot 'ui.c') -o $Output
if ($LASTEXITCODE -ne 0) { throw 'RV32 Linux terminal build failed.' }
& (Join-Path $GccBin 'riscv-none-elf-size.exe') $Output
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect terminal binary.' }
