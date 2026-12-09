param(
    [string]$GccBin = "D:\software\tools\riscv-none-elf\xpack-riscv-none-elf-gcc-15.2.0-1\bin",
    [string]$Output = (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) "build\nx4cc.elf")
)

$ErrorActionPreference = "Stop"
$gcc = Join-Path $GccBin "riscv-none-elf-gcc.exe"
if (!(Test-Path -LiteralPath $gcc)) {
    $cmd = Get-Command riscv-none-elf-gcc -ErrorAction SilentlyContinue
    if ($cmd) { $gcc = $cmd.Source; $GccBin = Split-Path $gcc -Parent }
    else { throw "Compiler not found: $gcc" }
}

$agentDir = Join-Path (Split-Path -Parent $PSScriptRoot) "nx4_agent"
$outDir = Split-Path -Parent $Output
if ($outDir -and !(Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

& $gcc -march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os -ffreestanding -fno-builtin `
    -fno-stack-protector -fno-pic -fno-use-linker-plugin -fno-lto -msmall-data-limit=0 `
    -nostdlib -static -DNX4CC_RV32_FREESTANDING -Wall -Wextra -Werror -Wno-unused-function -Wno-unused-variable `
    '-Wl,--no-relax,-z,max-page-size=4096' `
    -T (Join-Path $agentDir 'linux.ld') `
    (Join-Path $agentDir 'start.S') (Join-Path $PSScriptRoot 'nx4cc.c') -o $Output
if ($LASTEXITCODE -ne 0) { throw "RV32IMA nx4cc build failed." }

$sizeExe = Join-Path $GccBin "riscv-none-elf-size.exe"
if (Test-Path -LiteralPath $sizeExe) { & $sizeExe $Output }
Write-Host "Built $Output successfully."
