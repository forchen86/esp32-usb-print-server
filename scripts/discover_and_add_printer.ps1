# =============================================================================
# 扫描本地网络中的 ESP32 打印服务器，并添加为 Windows 打印机（RAW 9100）
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File scripts\discover_and_add_printer.ps1
#   ... -Ip 192.168.10.43              # 直接指定设备地址，跳过扫描
#   ... -Subnet 192.168.1              # 指定网段（默认自动探测本机所在 /24）
#   ... -Subnet 192.168.1,10.0.0       # 指定多个网段（逗号分隔）
#   ... -DryRun                        # 只扫描+显示计划，不真正添加
#   ... -DriverName "HP LaserJet M203-M206 PCL-6 (V4)"   # 指定驱动
#   ... -ShowCatalog                   # 列出内置的常见机型驱动目录与下载页
#
# 说明：
#   · 通过「9100 端口开放 + /api/status 可读」双重确认是本固件，不会误判其它打印机
#   · 添加打印机需要管理员权限：脚本**启动时**就检查，权限不足会提示
#     「以管理员身份重启 / 仅扫描 / 退出」（-DryRun 只读，不需要权限）
#   · 只做两件事：建一个 RAW/TCP 端口、用已安装的 PCL6 驱动加一台打印机
# =============================================================================
param(
  [string]$Ip = "",
  [string]$Subnet = "",
  [int]$PortTimeoutMs = 400,
  [switch]$DryRun,
  [string]$DriverName = "",
  [switch]$ShowCatalog,
  [switch]$Yes
)

$ErrorActionPreference = "Continue"

function Write-Step($t) { Write-Host ("`r`n== {0} ==" -f $t) -ForegroundColor Cyan }
function Write-Ok($t)   { Write-Host "  [OK] $t" -ForegroundColor Green }
function Write-Warn2($t){ Write-Host "  [!]  $t" -ForegroundColor Yellow }
function Write-Err2($t) { Write-Host "  [X]  $t" -ForegroundColor Red }

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 以管理员身份重启自身（保留用户传入的参数）
function Restart-Elevated {
  $args2 = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
  if ($Ip)         { $args2 += @("-Ip", $Ip) }
  if ($Subnet)     { $args2 += @("-Subnet", $Subnet) }
  if ($DriverName) { $args2 += @("-DriverName", "`"$DriverName`"") }
  if ($DryRun)     { $args2 += "-DryRun" }
  if ($Yes)        { $args2 += "-Yes" }
  try {
    Start-Process -FilePath "powershell.exe" -ArgumentList $args2 -Verb RunAs -ErrorAction Stop
    Write-Host "  已发起提权请求：请在 UAC 弹窗点「是」，新窗口会继续执行。" -ForegroundColor Yellow
    return $true
  } catch {
    Write-Err2 "提权被取消或失败：$($_.Exception.Message)"
    Write-Host "  可手动操作：右键开始菜单 → 终端(管理员) → 再执行本脚本"
    return $false
  }
}

# ---- 1. 本机所在网段 ---------------------------------------------------------
function Get-LocalSubnets {
  $out = @()
  Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
    $ip = $_.IPAddress
    if ($ip -match '^(127\.|169\.254\.|0\.)') { return }
    $adapter = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue
    if ($adapter -and $adapter.Status -ne 'Up') { return }
    # 跳过虚拟网卡（Hyper-V / VMware / WSL / VPN）
    if ($adapter -and $adapter.InterfaceDescription -match 'Hyper-V|VMware|VirtualBox|WSL|TAP|VPN|Loopback') { return }
    $parts = $ip.Split('.')
    # 跳过 Docker/WSL 默认网段 172.17~172.31（扫了也是空的，纯浪费 10 秒）
    if ($parts[0] -eq '172' -and [int]$parts[1] -ge 17 -and [int]$parts[1] -le 31) { return }
    $out += ("{0}.{1}.{2}" -f $parts[0], $parts[1], $parts[2])
  }
  $out | Sort-Object -Unique
}

# ---- 2. 并发探测 9100 端口 ---------------------------------------------------
function Scan-9100([string]$prefix) {
  $hits = New-Object System.Collections.ArrayList
  $batchSize = 64
  $ips = 1..254 | ForEach-Object { "$prefix.$_" }
  for ($i = 0; $i -lt $ips.Count; $i += $batchSize) {
    $batch = $ips[$i..([Math]::Min($i + $batchSize - 1, $ips.Count - 1))]
    $tasks = @{}
    foreach ($ip in $batch) {
      $client = New-Object System.Net.Sockets.TcpClient
      try {
        $ar = $client.BeginConnect($ip, 9100, $null, $null)
        $tasks[$ip] = @{ Client = $client; Async = $ar }
      } catch { $client.Dispose() }
    }
    $deadline = [DateTime]::Now.AddMilliseconds($PortTimeoutMs)
    foreach ($ip in @($tasks.Keys)) {
      $t = $tasks[$ip]
      $remain = [int]($deadline - [DateTime]::Now).TotalMilliseconds
      if ($remain -lt 0) { $remain = 0 }
      try {
        if ($t.Async.AsyncWaitHandle.WaitOne($remain) -and $t.Client.Connected) {
          [void]$hits.Add($ip)
        }
      } catch {}
      try { $t.Client.Close(); $t.Client.Dispose() } catch {}
    }
  }
  ,$hits
}

# ---- 3. 确认是本固件并取信息 -------------------------------------------------
function Get-PrintServerInfo([string]$ip) {
  try {
    $s = Invoke-RestMethod -Uri ("http://{0}/api/status" -f $ip) -TimeoutSec 3
  } catch { return $null }
  if (-not $s.version -or -not $s.printer) { return $null }   # 不是本固件
  [PSCustomObject]@{
    IP        = $ip
    Version   = $s.version
    Model     = $s.printer.make_model
    Name      = $s.printer.name
    Raw       = [bool]$s.print.raw
    Ipp       = [bool]$s.print.ipp
    Paper     = if ($s.usb.paper_empty) { "缺纸" } else { "正常" }
    Duplex    = if ($s.cfg.duplex_detected) { "支持" } else { "不支持" }
    Wifi      = if ($s.wifi.connected) { "已连({0}dBm)" -f $s.wifi.rssi } else { "未连" }
  }
}

# ---- 3.5 单机探测（手动输入 IP / 选择时直接输地址）---------------------------
function Test-Address([string]$addr) {
  if ($addr -notmatch '^(\d{1,3}\.){3}\d{1,3}$') { return $null }
  foreach ($o in $addr.Split('.')) { if ([int]$o -gt 255) { return $null } }
  return (Get-PrintServerInfo $addr)
}

# 扫描失败时的手动兜底：让用户直接填地址（可反复试，回车放弃）
function Read-ManualAddress {
  while ($true) {
    $a = Read-Host "请输入打印服务器 IP（留空退出）"
    if (-not $a) { return $null }
    $a = $a.Trim()
    $info = Test-Address $a
    if ($info) { Write-Ok ("已连接 {0}  v{1}  {2}" -f $info.IP, $info.Version, $info.Model); return $info }
    Write-Warn2 ("{0} 上没找到本固件（该地址无响应 / 不是本固件）。设备页面上看到的地址形如 192.168.10.43" -f $a)
  }
}

# ---- 4. 常见机型 PCL 驱动目录 + 挑选驱动 -------------------------------------
# 说明：驱动安装包体积大、且受厂商许可限制，不适合塞进脚本。这里内置的是
# 「机型 → 该装哪个 PCL 驱动 + 厂商下载入口」的映射：本机没装驱动时，
# 脚本会直接告诉你下哪个、并可一键打开下载页；装好后重跑即可自动匹配。
$DriverCatalog = @(
  @{ Vendor = 'HP';       Match = '(?i)hp|laserjet|officejet|deskjet';
     Driver = '(?i)HP .*PCL-?\s?6';  Alt = '(?i)HP Universal Printing PCL 6'
     Hint   = 'HP LaserJet / OfficeJet 系列 PCL-6 驱动（例：HP LaserJet M203-M206 PCL-6）'
     Url    = 'https://support.hp.com/drivers' }
  @{ Vendor = 'Brother';  Match = '(?i)brother|\bHL-|\bDCP-|\bMFC-|\bADS-';
     Driver = '(?i)Brother.*(PCL|BR-Script)'; Alt = ''
     Hint   = 'Brother 机型 PCL6 驱动（安装包里通常叫 "Brother HL-xxxx series"）'
     Url    = 'https://support.brother.com/' }
  @{ Vendor = 'Canon';    Match = '(?i)canon|\bLBP|\biR\b|\bMF\b|imageCLASS|imageRUNNER';
     Driver = '(?i)Canon.*(PCL6|Generic Plus)'; Alt = ''
     Hint   = 'Canon PCL6 驱动（Generic Plus PCL6 或机型专用 UFR II/PCL6）'
     Url    = 'https://www.canon.com/support' }
  @{ Vendor = 'Epson';    Match = '(?i)epson|\bAL-|\bWF-|\bET-|\bL3\d{3}';
     Driver = '(?i)Epson.*PCL6?'; Alt = ''
     Hint   = 'Epson 机型 PCL6 驱动（部分小机型只提供 ESC/P 或 GDI 驱动，这类机器不支持本方案）'
     Url    = 'https://epson.com/support' }
  @{ Vendor = 'Xerox';    Match = '(?i)xerox|versalink|workcentre|phaser';
     Driver = '(?i)Xerox.*(PCL6|Global Print)'; Alt = ''
     Hint   = 'Xerox PCL6 驱动 / Global Print Driver'
     Url    = 'https://www.support.xerox.com/' }
  @{ Vendor = 'Kyocera';  Match = '(?i)kyocera|ecosys|taskalfa|\bFS-\d';
     Driver = '(?i)Kyocera.*(KX|PCL)'; Alt = ''
     Hint   = 'Kyocera KX Driver（PCL6）'
     Url    = 'https://www.kyoceradocumentsolutions.com/support/' }
  @{ Vendor = 'Ricoh';    Match = '(?i)ricoh|aficio|\bSP \d';
     Driver = '(?i)Ricoh.*PCL6?'; Alt = ''
     Hint   = 'Ricoh PCL6 驱动'
     Url    = 'https://www.ricoh.com/support' }
  @{ Vendor = 'Samsung';  Match = '(?i)samsung|\bML-\d|\bCLX-|\bSL-M';
     Driver = '(?i)Samsung.*(PCL6|Universal)'; Alt = ''
     Hint   = 'Samsung 通用 PCL6 驱动（打印业务已并入 HP，驱动页可能跳转 HP）'
     Url    = 'https://support.hp.com/drivers' }
  @{ Vendor = 'Lexmark';  Match = '(?i)lexmark|\bMS\d|\bMX\d|\bCS\d';
     Driver = '(?i)Lexmark.*(PCL|Universal)'; Alt = ''
     Hint   = 'Lexmark Universal Print Driver（PCL6）'
     Url    = 'https://support.lexmark.com/' }
  @{ Vendor = 'Zebra';    Match = '(?i)zebra|\bZT\d|\bZD\d|\bGK\d';
     Driver = '(?i)Zebra.*(ZPL|PCL)'; Alt = ''
     Hint   = 'Zebra 标签机请装 ZPL 驱动（不是 PCL）；本固件按 ZPL 透传，标签机可用'
     Url    = 'https://www.zebra.com/us/en/support-downloads.html' }
)

function Get-DriverAdvice([string]$model) {
  foreach ($c in $DriverCatalog) {
    if ($model -match $c.Match) { return $c }
  }
  # 未收录的厂商：给通用指引
  [PSCustomObject]@{
    Vendor = ($(if ($model) { ($model -split ' ')[0] } else { '未知' }))
    Hint   = '请安装该机型的厂商 PCL6（或 PostScript）驱动；不要用 Generic / Text Only'
    Url    = ''
    Driver = ''
    Alt    = ''
  }
}

function Show-DriverCatalog {
  Write-Host "`r`n内置驱动目录（机型 → 推荐驱动 → 厂商下载页）：" -ForegroundColor Cyan
  foreach ($c in $DriverCatalog) {
    Write-Host ("  [{0}]" -f $c.Vendor) -ForegroundColor Yellow
    Write-Host ("      驱动：{0}" -f $c.Hint)
    if ($c.Url) { Write-Host ("      下载：{0}" -f $c.Url) -ForegroundColor DarkGray }
  }
  Write-Host "`r`n提示：装好驱动后重跑本脚本即可自动匹配；-DriverName 可强制指定已安装的驱动名。" -ForegroundColor DarkGray
}

function Pick-Driver([string]$model, [string]$want) {
  $all = Get-PrinterDriver -ErrorAction SilentlyContinue
  if ($want) {
    $hit = $all | Where-Object { $_.Name -eq $want }
    if ($hit) { return $hit.Name }
    Write-Warn2 "指定的驱动不存在：$want"
  }
  if (-not $all) { return $null }

  # ① 型号关键字 + PCL6（最精确）
  $tokens = @()
  if ($model) { $tokens = ($model -replace '[^A-Za-z0-9\- ]', ' ').Split(' ') | Where-Object { $_.Length -ge 3 } }
  $pcl = $all | Where-Object { $_.Name -match 'PCL' }
  foreach ($t in $tokens) {
    $m = $pcl | Where-Object { $_.Name -like "*$t*" -and $_.Name -match 'PCL.?6' } | Select-Object -First 1
    if ($m) { return $m.Name }
  }

  # ② 按厂商目录里声明的驱动特征匹配（覆盖型号名与驱动名不一致的情况，如 HP M203-M206）
  $adv = Get-DriverAdvice $model
  if ($adv.Driver) {
    $m = $all | Where-Object { $_.Name -match $adv.Driver } | Select-Object -First 1
    if ($m) { return $m.Name }
  }

  # ③ 厂商通用驱动兜底（如 HP Universal Printing PCL 6）
  if ($adv.Alt) {
    $m = $all | Where-Object { $_.Name -match $adv.Alt } | Select-Object -First 1
    if ($m) { Write-Warn2 "用通用驱动兜底：$($m.Name)"; return $m.Name }
  }

  # ④ 最后：任一已装的 PCL6
  $any6 = $all | Where-Object { $_.Name -match 'PCL.?6' } | Select-Object -First 1
  if ($any6) { Write-Warn2 "未匹配到机型专用驱动，使用：$($any6.Name)"; return $any6.Name }
  $null
}

# ============================ 主流程 =========================================
Write-Host "ESP32 打印服务器 —— 局域网扫描与添加工具" -ForegroundColor White
if ($ShowCatalog) { Show-DriverCatalog; exit 0 }

# ---- 启动即检查权限（不要等扫描完、准备添加时才弹 UAC）--------------------
if (-not (Test-Admin)) {
  if ($DryRun) {
    Write-Warn2 "当前不是管理员：演练模式只读扫描，不需要管理员权限，继续。"
  } elseif ($Yes) {
    Write-Err2 "添加打印机需要管理员权限，当前不是管理员"
    Write-Host "  请用管理员身份运行，例如：右键「终端(管理员)」后执行"
    Write-Host "    powershell -ExecutionPolicy Bypass -File scripts\discover_and_add_printer.ps1"
    Write-Host "  或直接双击 scripts\find_printer.bat 并在提示时选择「以管理员身份重启」。"
    exit 4
  } else {
    Write-Warn2 "本工具添加打印机需要管理员权限（创建端口 / 安装队列），当前不是管理员。"
    Write-Host "   [1] 以管理员身份重启（推荐，扫描和添加都会自动完成）"
    Write-Host "   [2] 仅扫描，不添加（不改动系统）"
    Write-Host "   [3] 退出"
    $pick = Read-Host "请选择 [1-3]，回车默认 1"
    switch ($pick) {
      '2' { $DryRun = $true; Write-Ok "已切换为仅扫描模式" }
      '3' { Write-Host "已退出。"; exit 0 }
      default {
        if (Restart-Elevated) { exit 0 } else { exit 4 }
      }
    }
  }
} elseif (-not $DryRun) {
  Write-Host "  权限检查：管理员 ✓" -ForegroundColor DarkGray
}
if ($DryRun) { Write-Warn2 "演练模式（-DryRun）：只显示将要执行的操作，不做任何修改" }

$found = @()

if ($Ip) {
  # 直接指定地址：完全不扫描
  Write-Step "1/4 连接指定设备"
  Write-Host ("  目标地址：{0}" -f $Ip)
  $info = Test-Address $Ip.Trim()
  if (-not $info) {
    Write-Err2 ("{0} 上没有发现本固件" -f $Ip)
    Write-Host "  确认：① 地址是否与设备状态页一致；② 设备是否在线（浏览器打开 http://$Ip/ ）；③ 电脑和设备是否互通（ping 一下）"
    exit 2
  }
  $found += $info
  Write-Ok ("发现打印服务器 {0}  v{1}  {2}" -f $info.IP, $info.Version, $info.Model)
} else {
  Write-Step "1/4 扫描局域网（不指定具体 IP，整段查找）"
  $subnets = if ($Subnet) {
    $Subnet.Split(',') | ForEach-Object {
      $x = $_.Trim().TrimEnd('.')
      if ($x -match '/') { $x = $x.Split('/')[0] }          # 容忍 192.168.1.0/24 写法
      $x.Split('.')[0..2] -join '.'
    } | Where-Object { $_ }
  } else { Get-LocalSubnets }
  if (-not $subnets) { Write-Err2 "未找到可用网段，请用 -Subnet 192.168.x 指定"; exit 1 }
  Write-Host ("  待扫描网段：" + ($subnets -join ", ") + "（每个网段依次遍历 1-254）")

  foreach ($sn in $subnets) {
    $hits = Scan-9100 $sn
    Write-Host ("  {0}.0/24：9100 端口开放 {1} 台" -f $sn, $hits.Count)
    foreach ($ip in $hits) {
      $info = Get-PrintServerInfo $ip
      if ($info) { $found += $info; Write-Ok ("发现打印服务器 {0}  v{1}  {2}" -f $info.IP, $info.Version, $info.Model) }
      else { Write-Host ("       {0} 有 9100 但不是我方固件（可能是别的打印机/软件），跳过" -f $ip) -ForegroundColor DarkGray }
    }
  }

  if (-not $found) {
    Write-Err2 "自动扫描没有发现 ESP32 打印服务器"
    Write-Host "  常见原因：设备在别的网段、电脑走了 VPN/多网卡、设备掉电或正在重启。"
    if ($Yes) {
      Write-Host "  可改用：scripts\find_printer.bat -Ip <设备IP>   或  -Subnet 192.168.x"
      exit 2
    }
    # 交互兜底：直接问地址
    $info = Read-ManualAddress
    if (-not $info) { Write-Host "  已取消。"; exit 2 }
    $found += $info
  }
}

Write-Step "2/4 选择设备"
$i = 1
foreach ($f in $found) {
  Write-Host ("  [{0}] {1}  v{2}  {3}" -f $i, $f.IP, $f.Version, $f.Model)
  Write-Host ("      名称 {0} | RAW {1} IPP {2} | 纸张 {3} | 双面 {4} | Wi-Fi {5}" -f `
    $f.Name, $f.Raw, $f.Ipp, $f.Paper, $f.Duplex, $f.Wifi) -ForegroundColor DarkGray
  $i++
}
$sel = 1
if ($found.Count -gt 1 -and -not $Yes) {
  $ans = Read-Host ("请选择设备编号 [1-{0}]，回车默认 1；也可直接粘贴一个 IP" -f $found.Count)
  if ($ans -match '^(\d{1,3}\.){3}\d{1,3}$') {
    $extra = Test-Address $ans.Trim()
    if ($extra) { $found += $extra; $sel = $found.Count }
    else { Write-Warn2 ("{0} 上没有本固件，仍使用第 1 台" -f $ans) }
  } elseif ($ans -match '^\d+$' -and [int]$ans -ge 1 -and [int]$ans -le $found.Count) {
    $sel = [int]$ans
  }
}
$dev = $found[$sel - 1]

Write-Step "3/4 准备驱动与端口"
$drv = Pick-Driver $dev.Model $DriverName
if (-not $drv) {
  $adv = Get-DriverAdvice $dev.Model
  Write-Err2 ("本机没有可用的 PCL 驱动（识别到的机型：{0}）" -f $dev.Model)
  Write-Host ("  建议安装：{0}" -f $adv.Hint) -ForegroundColor Yellow
  if ($adv.Url) { Write-Host ("  厂商下载页：{0}" -f $adv.Url) -ForegroundColor Yellow }
  Write-Host "  装好后重跑本脚本即可自动匹配（或用 -DriverName 指定驱动名）。"
  Write-Host "  当前已安装的驱动："
  Get-PrinterDriver -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name | ForEach-Object { Write-Host "    - $_" }
  if ($adv.Url -and -not $Yes) {
    $o = Read-Host "是否现在打开厂商下载页？[y/N]"
    if ($o -match '^[Yy]') { Start-Process $adv.Url }
  }
  exit 3
}
Write-Ok ("驱动：$drv")

$portName = "IP_" + $dev.IP
$prnName  = ($dev.Model -replace '\s+', ' ') + " (RAW)"
if ($prnName.Length -gt 60) { $prnName = $prnName.Substring(0, 60) }

$existingPort = Get-PrinterPort -Name $portName -ErrorAction SilentlyContinue
$existingPrn  = Get-Printer | Where-Object { $_.PortName -eq $portName }
Write-Host ("  端口：{0} {1}" -f $portName, $(if ($existingPort) { "（已存在，复用）" } else { "（将创建，协议 RAW/9100）" }))
Write-Host ("  打印机：{0}" -f $prnName)
if ($existingPrn) { Write-Warn2 ("已有打印机使用该端口：{0}（将不重复添加）" -f ($existingPrn.Name -join ', ')) }

if ($DryRun) {
  Write-Step "演练结束"
  Write-Host "  实际执行时会："
  Write-Host ("   1) Add-PrinterPort -Name '{0}' -PrinterHostAddress '{1}'" -f $portName, $dev.IP)
  Write-Host ("   2) 关闭该端口的 SNMP 探测（避免把只读 SNMP 误判为离线）")
  Write-Host ("   3) Add-Printer -Name '{0}' -DriverName '{1}' -PortName '{2}'" -f $prnName, $drv, $portName)
  exit 0
}

# ---- 管理员权限 --------------------------------------------------------------
if (-not (Test-Admin)) {
  # 启动时已检查过；这里只可能是用户中途取消了提权
  Write-Warn2 "仍未获得管理员权限，无法添加打印机。"
  if (-not (Restart-Elevated)) { exit 4 }
  exit 0
}

Write-Step "4/4 添加打印机"
$failed = $false
if (-not $existingPort) {
  try {
    Add-PrinterPort -Name $portName -PrinterHostAddress $dev.IP -ErrorAction Stop
    Write-Ok "端口已创建：$portName (RAW 9100)"
  } catch { Write-Err2 ("创建端口失败：" + $_.Exception.Message); $failed = $true }
} else { Write-Ok "端口已存在：$portName" }

# 关闭 SNMP 状态探测（本固件 SNMP 是只读简化实现，开着容易被判离线）
$portKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Print\Monitors\Standard TCP/IP Port\Ports\$portName"
if (Test-Path $portKey) {
  try {
    Set-ItemProperty -Path $portKey -Name "SNMPEnabled" -Value 0 -Type DWord -ErrorAction Stop
    Write-Ok "已关闭该端口的 SNMP 探测"
  } catch { Write-Warn2 "SNMP 开关设置失败（可手动在端口属性里关闭）：$($_.Exception.Message)" }
}

if (-not $existingPrn) {
  try {
    Add-Printer -Name $prnName -DriverName $drv -PortName $portName -ErrorAction Stop
    Write-Ok "打印机已添加：$prnName"
  } catch { Write-Err2 ("添加打印机失败：" + $_.Exception.Message); $failed = $true }
} else { Write-Ok "已存在使用该端口的打印机，跳过添加" }

if (-not $failed -and -not $Yes) {
  $t = Read-Host "是否现在打印一张测试页？[y/N]"
  if ($t -match '^[Yy]') {
    try {
      $p = Get-WmiObject Win32_Printer -Filter ("Name='{0}'" -f $prnName)
      $r = $p.PrintTestPage()
      Write-Ok ("测试页已提交（返回码 {0}）—— 纸没出来请检查设备状态页的纸张/作业信息" -f $r.ReturnValue)
    } catch { Write-Warn2 ("测试页发送失败：" + $_.Exception.Message) }
  }
}

Write-Host ""; Write-Host "完成。打印队列里可看到：$prnName" -ForegroundColor Green
Write-Host "提示：双面等选项由驱动里的「设备设置 → 双面打印单元」决定；端口协议保持 RAW/9100 即可。" -ForegroundColor DarkGray
