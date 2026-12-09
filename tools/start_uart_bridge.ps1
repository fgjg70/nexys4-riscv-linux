param(
    [string]$Port = "COM9",
    [int]$Baud = 115200,
    [int]$Chunk = 4,
    [double]$PaceMs = 22.0,
    [string]$Model = "deepseek-flash",
    [switch]$Mock
)

$ErrorActionPreference = "Stop"
$script = Join-Path $PSScriptRoot "deepseek_bridge.py"
$argsList = @(
    "-u", $script,
    "--serial", $Port,
    "--baud", "$Baud",
    "--uart-chunk", "$Chunk",
    "--uart-pace-ms", "$PaceMs",
    "--model", $Model
)
if ($Mock) { $argsList += "--mock" }

Write-Host "[Nexys4 UART Bridge] Starting DeepSeek-V4.1-Flash bridge on $Port @ $Baud..." -ForegroundColor Cyan
& python @argsList
