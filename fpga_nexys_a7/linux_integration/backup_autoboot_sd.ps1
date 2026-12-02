$ErrorActionPreference = 'Stop'
$evidence = Join-Path $PSScriptRoot 'hardware_4cff6a5/sd_autoboot_20261202'
Start-Transcript -Path (Join-Path $evidence 'backup_admin.log') -Force | Out-Null
try {
    $card = Get-Disk -Number 1
    if ($card.BusType -ne 'USB' -or $card.Size -ne 31266439168 -or $card.IsBoot -or $card.IsSystem -or $card.SerialNumber.Trim() -ne '121220160204') { throw 'Unexpected SD card identity' }
    $backup = Join-Path $evidence 'sd_first_64mib.bin'
    if (Test-Path -LiteralPath $backup) { throw 'Backup already exists; refusing to overwrite' }
    $source = [System.IO.FileStream]::new('\\.\PhysicalDrive1', [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $destination = [System.IO.FileStream]::new($backup, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
        try {
            $buffer = New-Object byte[] 1048576
            $remaining = 67108864
            while ($remaining -gt 0) {
                $count = $source.Read($buffer, 0, [Math]::Min($buffer.Length, $remaining))
                if ($count -le 0) { throw 'Unexpected end of SD card' }
                $destination.Write($buffer, 0, $count)
                $remaining -= $count
            }
            $destination.Flush($true)
        } finally { $destination.Dispose() }
    } finally { $source.Dispose() }
    $summary = [ordered]@{ disk_number = 1; serial_number = $card.SerialNumber.Trim(); disk_bytes = $card.Size; backup_bytes = (Get-Item -LiteralPath $backup).Length; backup_sha256 = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash; physical_disk_written = $false }
    $summary | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $evidence 'backup_summary.json') -Encoding UTF8
    Write-Output 'READ_ONLY_SD_BACKUP_COMPLETE'
} catch {
    $_ | Out-String | Set-Content -LiteralPath (Join-Path $evidence 'backup_error.txt') -Encoding UTF8
    exit 1
} finally { Stop-Transcript | Out-Null }
