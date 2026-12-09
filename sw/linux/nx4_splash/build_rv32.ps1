param(
    [string]$GccBin = "D:\software\tools\riscv-none-elf\xpack-riscv-none-elf-gcc-15.2.0-1\bin",
    [string]$Output = (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) "build\nx4_splash_boot.bin")
)
$ErrorActionPreference = "Stop"
$gcc = Join-Path $GccBin "riscv-none-elf-gcc.exe"
$objcopy = Join-Path $GccBin "riscv-none-elf-objcopy.exe"
$outDir = Split-Path -Parent $Output
if ($outDir -and !(Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$elf = [System.IO.Path]::ChangeExtension($Output, ".elf")

& $gcc -march=rv32ima_zicsr_zifencei -mabi=ilp32 -O2 -ffreestanding -fno-builtin `
    -fno-stack-protector -fno-pic -msmall-data-limit=0 -nostdlib -static `
    -Wall -Wextra -Werror '-Wl,--no-relax' `
    -T (Join-Path $PSScriptRoot 'link.ld') `
    (Join-Path $PSScriptRoot 'start.S') (Join-Path $PSScriptRoot 'nx4_splash_boot.c') `
    -o $elf
if ($LASTEXITCODE -ne 0) { throw "RV32IMA nx4_splash_boot build failed." }

& $objcopy -O binary $elf $Output
if ($LASTEXITCODE -ne 0) { throw "objcopy failed." }
$sz = (Get-Item $Output).Length
Write-Host "Built $Output ($sz bytes, $([math]::Ceiling($sz / 512)) SD sectors)."
