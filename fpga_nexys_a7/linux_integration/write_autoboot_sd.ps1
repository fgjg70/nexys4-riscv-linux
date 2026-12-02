param([switch]$Write)
$ErrorActionPreference = 'Stop'
$evidence = Join-Path $PSScriptRoot 'hardware_4cff6a5/sd_autoboot_20261202'
$prepared = Join-Path $PSScriptRoot 'hardware_4cff6a5/flash_20261202/sd_autoboot'
$expectedImageHash = 'EF38786BE4F4503969FB6621A6C998FA8B761CDFCFBF09A27E41B0C5D0B13C0E'
$expectedBackupHash = 'A89118FF9FD3F4C5147C19313114DC7EA95282AE7F4898BE57F05CC62C87DD0E'
function Get-BytesHash([byte[]]$Bytes, [int]$Offset = 0, [int]$Count = -1) {
    if ($Count -lt 0) { $Count = $Bytes.Length - $Offset }
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($Bytes, $Offset, $Count)).Replace('-', '') }
    finally { $algorithm.Dispose() }
}
function Read-CardPrefix([System.IO.FileStream]$Stream) {
    $result = New-Object byte[] 67108864
    $Stream.Position = 0
    $received = 0
    while ($received -lt $result.Length) {
        $count = $Stream.Read($result, $received, [Math]::Min(1048576, $result.Length-$received))
        if ($count -le 0) { throw 'Incomplete SD card read' }
        $received += $count
    }
    return ,$result
}
Start-Transcript -Path (Join-Path $evidence 'write_admin.log') -Force | Out-Null
try {
    $card = Get-Disk -Number 1
    if ($card.BusType -ne 'USB' -or $card.Size -ne 31266439168 -or $card.IsBoot -or $card.IsSystem -or $card.SerialNumber.Trim() -ne '121220160204') { throw 'Unexpected SD card identity' }
    $backupPath = Join-Path $evidence 'sd_first_64mib.bin'
    if ((Get-Item -LiteralPath $backupPath).Length -ne 67108864 -or (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash -ne $expectedBackupHash) { throw 'SD backup verification failed' }
    $imagePath = Join-Path $prepared 'sd_linux_autoboot.img'
    $image = [System.IO.File]::ReadAllBytes($imagePath)
    if ($image.Length -ne 27262976 -or (Get-BytesHash $image) -ne $expectedImageHash) { throw 'Unexpected SD boot image' }
    $source = [System.IO.FileStream]::new('\\.\PhysicalDrive1', [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { $before = Read-CardPrefix $source } finally { $source.Dispose() }
    if ((Get-BytesHash $before) -ne $expectedBackupHash) { throw 'SD contents changed after backup; refusing to write' }
    $plan = [ordered]@{ disk_number = 1; disk_bytes = $card.Size; serial_number = $card.SerialNumber.Trim(); write_offset = 0; write_bytes = $image.Length; image_sha256 = $expectedImageHash; backup_sha256 = $expectedBackupHash; physical_disk_written = $false; terminal_trial_required = $true }
    $plan | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $evidence 'write_plan.json') -Encoding UTF8
    if ($Write) {
        $trial = Get-Content -LiteralPath (Join-Path $evidence 'uart_trial/linux619_boot_summary.json') -Raw | ConvertFrom-Json
        $runtime = Get-Content -LiteralPath (Join-Path $evidence 'uart_trial/runtime_vga_summary.json') -Raw | ConvertFrom-Json
        if (!$trial.shell_confirmed -or !$trial.terminal_autostart_observed -or !$runtime.passed -or $trial.kernel_sha256 -ne 'd5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2' -or $trial.terminal_initramfs_sha256 -ne 'd5f36c7ece438fc7d0225b7b5951b173e3252986a8e44024c8d6f1578e96450d') { throw 'Automatic terminal boot has not passed the hardware trial' }
        $partitions = @(Get-Partition -DiskNumber 1)
        if ($partitions.Count -ne 1 -or $partitions[0].DriveLetter -ne 'F') { throw 'Unexpected SD volume mapping' }
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class Nx4SdVolume {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputSize, IntPtr output, uint outputSize, out uint returned, IntPtr overlapped);
}
'@
        $volume = [Nx4SdVolume]::CreateFile('\\.\F:', 3221225472, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
        if ($volume.IsInvalid) { throw 'Cannot open SD volume for exclusive access' }
        try {
            [uint32]$returned = 0
            if (![Nx4SdVolume]::DeviceIoControl($volume, 0x90018, [IntPtr]::Zero, 0, [IntPtr]::Zero, 0, [ref]$returned, [IntPtr]::Zero)) { throw 'Cannot lock SD volume; no data written' }
            if (![Nx4SdVolume]::DeviceIoControl($volume, 0x90020, [IntPtr]::Zero, 0, [IntPtr]::Zero, 0, [ref]$returned, [IntPtr]::Zero)) { throw 'Cannot dismount SD volume; no data written' }
            $destination = [System.IO.FileStream]::new('\\.\PhysicalDrive1', [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            try {
                if ((Get-BytesHash (Read-CardPrefix $destination)) -ne $expectedBackupHash) { throw 'SD changed before writing' }
                $destination.Position = 0
                $destination.Write($image, 0, $image.Length)
                $destination.Flush($true)
                $after = Read-CardPrefix $destination
                if ((Get-BytesHash $after 0 $image.Length) -ne $expectedImageHash) { throw 'SD boot image readback failed' }
                if ((Get-BytesHash $after $image.Length) -ne (Get-BytesHash $before $image.Length)) { throw 'SD data beyond boot image changed' }
            } finally { $destination.Dispose() }
        } finally { $volume.Dispose() }
        $plan['physical_disk_written'] = $true
        $plan['readback_verified'] = $true
        $plan['unchanged_tail_to_64mib'] = $true
        $plan['cold_boot_verified'] = $false
        $plan | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $evidence 'write_summary.json') -Encoding UTF8
        Update-HostStorageCache -ErrorAction SilentlyContinue
        Write-Output 'SD_WRITE_AND_READBACK_COMPLETE'
    } else { Write-Output 'READ_ONLY_PREFLIGHT_COMPLETE_NO_CARD_WRITES' }
} catch {
    $_ | Out-String | Set-Content -LiteralPath (Join-Path $evidence 'write_error.txt') -Encoding UTF8
    exit 1
} finally { Stop-Transcript | Out-Null }
