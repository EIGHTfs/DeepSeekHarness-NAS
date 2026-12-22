<#
connect-local.ps1 —— 在 Windows 上建立到 NAS 的 SSH 本地转发，用于「浏览器登录（OAuth）」。

为什么要它：DeepSeekRuntime 的浏览器登录只接受回环来源
  （http://localhost:<端口> / http://127.0.0.1:<端口> / http://[::1]:<端口>），
  直接访问 http://<NAS-IP>:<反代端口> 点登录会被平台拒绝；把端口转发到本机回环后，
  地址栏是 127.0.0.1，登录就能正常完成授权。日常不登录时用 API Key 即可，不需要本脚本。

  隧道终点必须是 DSH 内部端口（DSH_PORT）：浏览器登录的 callbackOrigin 取自页面地址，
  反代层会改写 Host 头，若隧道终点是反代端口，OAuth 回调会因 Host 不匹配而 404。

用法（PowerShell）:
  .\connect-local.ps1 -NasHost <NAS-IP>
  .\connect-local.ps1 -NasHost <NAS-IP> -RemoteDsh 3081 -LocalPort 31800   # 飞牛：显式指定 DSH 内部端口
  .\connect-local.ps1 -NasHost <NAS-IP> -NasUser root -SshPort 22 -LocalPort 31800

参数:
  -NasHost    NAS 局域网地址（必填）
  -NasUser    SSH 用户，默认 root
  -SshPort    SSH 端口，默认 22
  -LocalPort  本机端口，缺省 = 从目标机读到的反代端口（被占用时换一个，例如 31800）
  -RemoteProxy      远端反代端口，缺省从目标机读取
  -RemoteDsh        远端 DSH 内部端口（隧道终点），缺省从目标机 ports 文件的 DSH_PORT 读取
  -RemoteContainer  远端容器页端口，缺省从目标机读取
  -DshToken         首次访问认证 token，缺省从目标机启动日志读取
  -NoBrowser  只建隧道、不自动打开浏览器

结束：按 Enter 断开隧道。
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$NasHost,
  [string]$NasUser = 'root',
  [int]$SshPort = 22,
  [int]$LocalPort = 0,        # 0 = 用从目标机读到的反代端口（本机被占用时显式指定别的）
  [int]$RemoteProxy = 0,      # 0 = 从目标机读取
  [int]$RemoteDsh = 0,        # 0 = 从目标机 ports 文件的 DSH_PORT 读取（隧道终点）
  [int]$RemoteContainer = 0,  # 0 = 从目标机读取
  [string]$DshToken = '',     # 空 = 从目标机启动日志读取
  [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
  Write-Host '✗ 本机没有 ssh 客户端：Windows 10/11 可在「设置 → 应用 → 可选功能」安装 OpenSSH 客户端' -ForegroundColor Red
  exit 1
}

function Test-LocalPortBusy([int]$Port) {
  # TcpListener.Start 是判断端口占用的稳妥方式（Test-NetConnection 在部分版本上慢且依赖网络栈状态）
  try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
    $listener.Stop()
    return $false
  } catch {
    return $true
  }
}

# 端口发现：仅反代端口没给时探测群晖已知路径；显式给了就完全不碰硬编码路径。
# 非群晖（飞牛等）用 -RemoteProxy/-RemoteDsh/-RemoteContainer 显式传，不依赖探测。
if ($RemoteProxy -eq 0) {
  Write-Host "→ 从 $NasUser@$NasHost 读取端口…（非群晖请显式传端口，不依赖探测）"
  $remoteCmd = 'for f in /var/packages/*/var/*/ports /var/packages/*/target/var/ports; do [ -f "$f" ] || continue; if grep -q "^PROXY_PORT=" "$f" 2>/dev/null; then grep -E "^(PROXY_PORT|DSH_PORT|CONTAINER_PORT)=" "$f"; exit 0; fi; done; exit 1'
  $discovered = & ssh -p $SshPort -o BatchMode=yes -o ConnectTimeout=8 "$NasUser@$NasHost" $remoteCmd 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $discovered) {
    Write-Host '✗ 读不到目标机端口：请显式传 -RemoteProxy/-RemoteDsh/-RemoteContainer' -ForegroundColor Red
    exit 1
  }
  $proxyLine = ($discovered | Select-String '^PROXY_PORT=').Line
  $dshLine = ($discovered | Select-String '^DSH_PORT=').Line
  $containerLine = ($discovered | Select-String '^CONTAINER_PORT=').Line
  $RemoteProxy = [int]($proxyLine -replace '^PROXY_PORT=', '')
  if ($RemoteDsh -eq 0 -and $dshLine)       { $RemoteDsh = [int]($dshLine -replace '^DSH_PORT=', '') }
  if ($RemoteContainer -eq 0 -and $containerLine) { $RemoteContainer = [int]($containerLine -replace '^CONTAINER_PORT=', '') }
}
if ($RemoteDsh -eq 0) { $RemoteDsh = $RemoteProxy }   # 没探测到/没显式给时退回反代端口
if ($RemoteContainer -eq 0) { $RemoteContainer = $RemoteProxy }
Write-Host "  反代端口=$RemoteProxy DSH 内部端口=$RemoteDsh 容器页端口=$RemoteContainer"

# 首次访问 token（直连 DSH 内部端口需要）；显式传入优先，否则从目标机启动日志读
if ([string]::IsNullOrWhiteSpace($DshToken)) {
  $tokenCmd = 'for f in /var/packages/*/target/var/logs/start.log /volume1/@appdata/*/DeepSeekHarness-NAS.log /volume1/@appdata/*/*/DeepSeekHarness-NAS.log; do [ -f "$f" ] || continue; t=$(grep -oP "Token: \K\S+|token=\K[^ \r\n]+" "$f" 2>/dev/null | tail -1); [ -n "$t" ] && { echo "$t"; exit 0; }; done'
  $DshToken = (& ssh -p $SshPort -o BatchMode=yes -o ConnectTimeout=8 "$NasUser@$NasHost" $tokenCmd 2>$null | Select-Object -Last 1).Trim()
}
if ($LocalPort -eq 0) { $LocalPort = $RemoteProxy }

if (Test-LocalPortBusy $LocalPort) {
  Write-Host "✗ 本机 $LocalPort 已被占用" -ForegroundColor Red
  Write-Host "  → 换端口重试：.\connect-local.ps1 -NasHost $NasHost -LocalPort 31800" -ForegroundColor Yellow
  exit 1
}

$containerLocal = $LocalPort + 2
$sshArgs = @(
  '-N', '-T',
  '-o', 'ExitOnForwardFailure=yes',
  '-o', 'ServerAliveInterval=30',
  '-p', "$SshPort",
  '-L', "${LocalPort}:127.0.0.1:${RemoteDsh}",
  '-L', "${containerLocal}:127.0.0.1:${RemoteContainer}",
  "${NasUser}@${NasHost}"
)

Write-Host "→ 建立隧道：127.0.0.1:$LocalPort → $NasHost`:$RemoteDsh（DSH 内部端口，OAuth 回调需要）"
$sshProcess = Start-Process -FilePath 'ssh' -ArgumentList $sshArgs -PassThru -WindowStyle Hidden

try {
  $ready = $false
  for ($i = 0; $i -lt 40; $i++) {
    if ($sshProcess.HasExited) {
      Write-Host '✗ SSH 隧道没能建立（连接被拒、或需要密码/密钥）。' -ForegroundColor Red
      Write-Host "  排错：先手动执行 ssh -p $SshPort $NasUser@$NasHost 确认能登录成功。" -ForegroundColor Yellow
      exit 1
    }
    if (Test-LocalPortBusy $LocalPort) { $ready = $true; break }
    Start-Sleep -Milliseconds 500
  }
  if (-not $ready) {
    Write-Host "✗ 等待超时：$LocalPort 没有就绪" -ForegroundColor Red
    exit 1
  }

  $url = "http://127.0.0.1:$LocalPort/"
  if (-not [string]::IsNullOrWhiteSpace($DshToken)) {
    $url = "http://127.0.0.1:$LocalPort/?token=$DshToken"
    Write-Host "✓ 隧道就绪（首次带 token 认证）：$url" -ForegroundColor Green
    Write-Host '  认证成功后可直接用 http://127.0.0.1:<本机端口>/（cookie 已写入）'
  } else {
    Write-Host "✓ 隧道就绪：$url（未读到 token；若首次 401，请从目标机启动日志取 token 追加 ?token=）" -ForegroundColor Yellow
  }
  Write-Host "  （容器页：http://127.0.0.1:$containerLocal/）"
  Write-Host '  登录完成后不要关掉本窗口；按 Enter 结束隧道。'

  if (-not $NoBrowser) { Start-Process $url | Out-Null }

  Read-Host '按 Enter 断开隧道' | Out-Null
} finally {
  if ($sshProcess -and -not $sshProcess.HasExited) {
    Stop-Process -Id $sshProcess.Id -Force -ErrorAction SilentlyContinue
    Write-Host '已断开隧道'
  }
}
