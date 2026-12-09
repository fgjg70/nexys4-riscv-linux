param(
    [switch]$Uart,
    [string]$Port = "COM9",
    [int]$Baud = 115200,
    [string]$Model = "deepseek-flash",
    [switch]$Mock,
    [switch]$NoThink,
    [string]$Once = ""
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bridgePy = Join-Path $PSScriptRoot "deepseek_bridge.py"

if ($Uart) {
    $uArgs = @("-u", $bridgePy, "--serial", $Port, "--baud", "$Baud", "--uart-chunk", "4", "--uart-pace-ms", "22", "--model", $Model)
    if ($Mock) { $uArgs += "--mock" }
    Write-Host "[Nexo UART Bridge] $Port @ $Baud -> $Model (Ctrl+C 退出)" -ForegroundColor Cyan
    & python @uArgs
    exit $LASTEXITCODE
}

# PC Dedicated Full-Screen Claude-Code-Style Interface (Auto-starts local DeepSeek bridge)
$agentExe = Join-Path $repoRoot "build\nx4_agent_host.exe"
if (!(Test-Path -LiteralPath $agentExe)) {
    $gcc = Get-Command gcc -ErrorAction SilentlyContinue
    if (!$gcc -and (Test-Path "D:\software\mingw32\bin\gcc.exe")) { $gcc = Get-Item "D:\software\mingw32\bin\gcc.exe" }
    if (!$gcc) { throw "未找到 gcc，请先安装 MinGW GCC" }
    $agentDir = Join-Path $repoRoot "sw\linux\nx4_agent"
    New-Item -ItemType Directory -Path (Split-Path -Parent $agentExe) -Force | Out-Null
    & $gcc.FullName -Wall -Wextra -Werror -O2 -I $agentDir (Join-Path $agentDir "nx4_agent.c") -o $agentExe -lws2_32
    if ($LASTEXITCODE -ne 0) { throw "编译 nx4_agent_host.exe 失败" }
}

# Pick an available localhost TCP port for the session bridge
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$tcpPort = $listener.LocalEndpoint.Port
$listener.Stop()

$bArgs = @("-u", $bridgePy, "--host", "127.0.0.1", "--port", "$tcpPort", "--model", $Model)
if ($Mock) { $bArgs += "--mock" }
$bridgeProc = Start-Process -FilePath "python" -ArgumentList $bArgs -NoNewWindow -PassThru `
    -RedirectStandardOutput (Join-Path $repoRoot "build\nexo_bridge_pc.log") `
    -RedirectStandardError  (Join-Path $repoRoot "build\nexo_bridge_pc.err.log")

try {
    Start-Sleep -Milliseconds 600
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $aArgs = @("--bridge", "tcp://127.0.0.1:$tcpPort", "--model", $Model)
    if ($NoThink) { $aArgs += "--no-think" }
    if ($Once)    { $aArgs += @("-c", $Once) }
    & $agentExe @aArgs
} finally {
    if ($bridgeProc -and !$bridgeProc.HasExited) {
        Stop-Process -Id $bridgeProc.Id -Force -ErrorAction SilentlyContinue
    }
}
