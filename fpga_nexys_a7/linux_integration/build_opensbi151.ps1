param(
    [string]$MsysBin = 'E:\MSYS2\usr\bin',
    [string]$LlvmBin = 'E:\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin'
)
$ErrorActionPreference = 'Stop'
$sourceDir = Join-Path $PSScriptRoot 'opensbi-v1.5.1-verified'
$expectedCommit = '43cace6c3671e5172d0df0a8963e552bb04b7b20'
$actualCommit = git -C $sourceDir rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $actualCommit -ne $expectedCommit) { throw 'Expected official OpenSBI v1.5.1 source' }
$sourceChanges = git -C $sourceDir status --porcelain --untracked-files=no
if ($LASTEXITCODE -ne 0 -or $sourceChanges) { throw 'OpenSBI source must be unchanged' }
$env:PATH = "$LlvmBin;$MsysBin;E:\MSYS2\mingw64\bin;$env:PATH"
$outputDir = Join-Path $PSScriptRoot 'hardware_4cff6a5'
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null
$probeElf = Join-Path $outputDir 'opensbi_pie_test.elf'
& "$LlvmBin\clang.exe" --target=riscv32-unknown-elf -march=rv32ima_zicsr_zifencei -mabi=ilp32 -fPIE -nostdlib '-Wl,-pie' -x c "$sourceDir\lib\sbi\sbi_string.c" -I "$sourceDir\include" -o $probeElf
if ($LASTEXITCODE -ne 0) { throw 'LLVM PIE link check failed' }
$buildArguments = @(
    '-j8', 'PLATFORM=generic', 'PLATFORM_RISCV_XLEN=32',
    'PLATFORM_RISCV_ISA=rv32ima_zicsr_zifencei', 'PLATFORM_RISCV_ABI=ilp32',
    'FW_TEXT_START=0x80000000', 'FW_JUMP_ADDR=0x80400000', 'FW_JUMP_FDT_ADDR=0x82200000',
    'LLVM=1', 'CC=clang', 'LD=ld.lld', 'AR=llvm-ar', 'OBJCOPY=llvm-objcopy',
    'OPENSBI_LD_PIE=y', 'OPENSBI_LD_EXCLUDE_LIBS=y', 'FW_PAYLOAD=n'
)
Push-Location $sourceDir
try {
    & "$MsysBin\make.exe" @buildArguments 2>&1 | Tee-Object -FilePath "$outputDir\opensbi151_build.log"
    if ($LASTEXITCODE -ne 0) { throw 'OpenSBI build failed' }
} finally { Pop-Location }
$firmware = Join-Path $sourceDir 'build\platform\generic\firmware\fw_jump.bin'
$record = [ordered]@{
    repository = 'https://github.com/riscv-software-src/opensbi.git'
    tag = 'v1.5.1'
    commit = $actualCommit
    source_modified = $false
    firmware = $firmware
    firmware_sha256 = (Get-FileHash -LiteralPath $firmware -Algorithm SHA256).Hash
    firmware_bytes = (Get-Item -LiteralPath $firmware).Length
    isa = 'rv32ima_zicsr_zifencei'
    sbi_version = '2.0'
    build_arguments = $buildArguments
}
$record | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 "$outputDir\opensbi151_build_record.json"
$record | ConvertTo-Json -Depth 4
