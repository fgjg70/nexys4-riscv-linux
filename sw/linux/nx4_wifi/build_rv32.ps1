param(
    [string]$GccBin     = "D:\software\tools\riscv-none-elf\xpack-riscv-none-elf-gcc-15.2.0-1\bin",
    [string]$BearSSLDir = "",
    [string]$Output     = ""
)

$ErrorActionPreference = "Stop"
$gcc  = Join-Path $GccBin "riscv-none-elf-gcc.exe"
$ar   = Join-Path $GccBin "riscv-none-elf-ar.exe"
$size = Join-Path $GccBin "riscv-none-elf-size.exe"

$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
if (!$BearSSLDir) { $BearSSLDir = Join-Path $repoRoot "build\bearssl" }
if (!$Output)     { $Output     = Join-Path $repoRoot "build\nx4_wifi.elf" }
$agentDir = Join-Path (Split-Path -Parent $PSScriptRoot) "nx4_agent"
$objDir   = Join-Path $repoRoot "build\bearssl_rv32_obj"
$libPath  = Join-Path $objDir "libbearssl_rv32.a"
if (!(Test-Path -LiteralPath $BearSSLDir)) {
    throw "BearSSL source not found at '$BearSSLDir'. Clone https://www.bearssl.org/git/BearSSL into build/bearssl first."
}
New-Item -ItemType Directory -Force $objDir | Out-Null

# Slim TLS 1.2 client source list (ECDHE-RSA/ECDSA + AES-GCM + ChaCha20-Poly1305 + X25519/P256/P384 + X509 decoder)
$bearFiles = @(
    "src\codec\ccopy.c",
    "src\codec\dec16be.c", "src\codec\dec32be.c", "src\codec\dec32le.c", "src\codec\dec64be.c",
    "src\codec\enc16be.c", "src\codec\enc32be.c", "src\codec\enc32le.c", "src\codec\enc64be.c",
    "src\ec\ec_all_m31.c", "src\ec\ec_c25519_m31.c", "src\ec\ec_p256_m31.c", "src\ec\ec_prime_i31.c",
    "src\ec\ec_secp256r1.c", "src\ec\ec_secp384r1.c", "src\ec\ec_secp521r1.c",
    "src\ec\ecdsa_atr.c", "src\ec\ecdsa_i31_bits.c", "src\ec\ecdsa_i31_vrfy_asn1.c", "src\ec\ecdsa_i31_vrfy_raw.c",
    "src\hash\dig_oid.c", "src\hash\dig_size.c", "src\hash\ghash_ctmul32.c", "src\hash\multihash.c",
    "src\hash\sha1.c", "src\hash\sha2big.c", "src\hash\sha2small.c",
    "src\int\i31_add.c", "src\int\i31_bitlen.c", "src\int\i31_decmod.c", "src\int\i31_decode.c",
    "src\int\i31_decred.c", "src\int\i31_encode.c", "src\int\i31_fmont.c", "src\int\i31_iszero.c",
    "src\int\i31_moddiv.c", "src\int\i31_modpow.c", "src\int\i31_modpow2.c", "src\int\i31_montmul.c",
    "src\int\i31_mulacc.c", "src\int\i31_muladd.c", "src\int\i31_ninv31.c", "src\int\i31_reduce.c",
    "src\int\i31_rshift.c", "src\int\i31_sub.c", "src\int\i31_tmont.c",
    "src\int\i32_div32.c",
    "src\mac\hmac.c", "src\mac\hmac_ct.c",
    "src\rand\hmac_drbg.c", "src\rand\sysrng.c",
    "src\rsa\rsa_i31_pkcs1_vrfy.c", "src\rsa\rsa_i31_pub.c", "src\rsa\rsa_pkcs1_sig_unpad.c",
    "src\ssl\prf.c", "src\ssl\prf_sha256.c", "src\ssl\prf_sha384.c",
    "src\ssl\ssl_client.c", "src\ssl\ssl_engine.c", "src\ssl\ssl_hashes.c",
    "src\ssl\ssl_hs_client.c", "src\ssl\ssl_io.c",
    "src\ssl\ssl_rec_chapol.c", "src\ssl\ssl_rec_gcm.c",
    "src\symcipher\aes_common.c", "src\symcipher\aes_ct.c", "src\symcipher\aes_ct_enc.c", "src\symcipher\aes_ct_ctr.c",
    "src\symcipher\chacha20_ct.c", "src\symcipher\poly1305_ctmul32.c",
    "src\x509\x509_decoder.c"
)

$commonFlags = @(
    "-march=rv32ima_zicsr_zifencei", "-mabi=ilp32", "-Os",
    "-ffreestanding", "-fno-builtin", "-fno-stack-protector", "-fno-pic",
    "-fno-use-linker-plugin", "-fno-lto", "-msmall-data-limit=0",
    "-ffunction-sections", "-fdata-sections",
    "-DBR_64=0", "-DBR_UNALIGNED=0", "-DBR_USE_URANDOM=0",
    "-DBR_USE_GETENTROPY=0", "-DBR_RDRAND=0", "-DBR_USE_WIN32_RAND=0",
    "-DBR_USE_WIN32_TIME=0", "-DBR_USE_UNIX_TIME=0"
)

if (!(Test-Path -LiteralPath $libPath)) {
    Write-Host "Building slim BearSSL RV32IMA archive ($($bearFiles.Count) files)..."
    $objs = @()
    foreach ($rel in $bearFiles) {
        $src = Join-Path $BearSSLDir $rel
        $obj = Join-Path $objDir (($rel -replace '[\\/.]', '_') + ".o")
        & $gcc @commonFlags -I "$BearSSLDir\inc" -I "$BearSSLDir\src" -c $src -o $obj
        if ($LASTEXITCODE -ne 0) { throw "Failed compiling $rel" }
        $objs += $obj
    }
    & $ar rcs $libPath @objs
    if ($LASTEXITCODE -ne 0) { throw "ar failed" }
    Write-Host "Built $libPath"
}

Write-Host "Compiling & linking nx4_wifi.elf..."
& $gcc @commonFlags -Wall -Wextra -Werror `
    -I "$BearSSLDir\inc" -I $PSScriptRoot `
    -nostdlib -static "-Wl,--no-relax,-z,max-page-size=4096,--gc-sections" `
    -T (Join-Path $agentDir "linux.ld") `
    (Join-Path $agentDir "start.S") `
    (Join-Path $PSScriptRoot "rt_libc.c") `
    (Join-Path $PSScriptRoot "nx4_wifi.c") `
    $libPath -lgcc -o $Output
if ($LASTEXITCODE -ne 0) { throw "nx4_wifi.elf build failed" }

& $size $Output
$rawSz = (Get-Item $Output).Length
Write-Host "Built $Output ($rawSz bytes)"
