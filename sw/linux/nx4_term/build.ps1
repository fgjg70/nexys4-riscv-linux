param(
    [string]$GccBin = "$env:LOCALAPPDATA\CodexFPGA\tools\xpack-riscv-none-elf-gcc-15.2.0-1\bin",
    [string]$Output = (Join-Path $PSScriptRoot 'nx4_term.elf')
)

$ErrorActionPreference = 'Stop'
$gcc = Join-Path $GccBin 'riscv-none-elf-gcc.exe'
if (!(Test-Path -LiteralPath $gcc)) {
    $cmd = Get-Command riscv-none-elf-gcc -ErrorAction SilentlyContinue
    if ($cmd) { $gcc = $cmd.Source; $GccBin = Split-Path $gcc -Parent }
    else { throw "Compiler not found: $gcc (pass -GccBin <path>)" }
}

& $gcc -march=rv32ima_zicsr_zifencei -mabi=ilp32 -O2 -ffreestanding -fno-builtin `
    -fno-stack-protector -fno-pic -fno-use-linker-plugin -fno-lto -msmall-data-limit=0 `
    -nostdlib -static '-Wl,--no-relax,-z,max-page-size=4096' `
    -T (Join-Path $PSScriptRoot 'linux.ld') `
    (Join-Path $PSScriptRoot 'start.S') (Join-Path $PSScriptRoot 'nx4_term.c') -o $Output
if ($LASTEXITCODE -ne 0) { throw 'RV32IMA nx4_term build failed.' }

$sizeExe = Join-Path $GccBin 'riscv-none-elf-size.exe'
if (Test-Path -LiteralPath $sizeExe) { & $sizeExe $Output }
Write-Host "Built $Output successfully."
