<#
.SYNOPSIS
    NetFix - a generic local network health checker & one-click fixer for Windows.
    通用本地网络体检与一键修复工具（Windows / PowerShell 5.1+，无需管理员）。

.DESCRIPTION
    Checks and, where safe, repairs problems that a machine can cause to itself:
    dead system proxy, stale proxy environment variables, WinHTTP leftovers,
    DNS failures, hosts poisoning, clock skew, local services down, endpoints
    unreachable. It does NOT provide any proxy/VPN capability and does NOT change
    DNS, hosts, firewall or other programs' settings.

.PARAMETER Check    Diagnose only. Changes nothing.
.PARAMETER Restore  Restore the system proxy values saved before a previous fix.
.PARAMETER Watch    Re-check every N seconds (default 60) and fix as needed.
.PARAMETER Deep     Probe a few extra names/endpoints.
.PARAMETER Json     Machine-readable output (implies -Check behaviour).
.PARAMETER Config   Path to a JSON config file (default: netfix.config.json beside the script).
.PARAMETER IntervalSec  Loop interval for -Watch.

.EXAMPLE
    .\netfix.ps1 -Check
    .\netfix.ps1
    .\netfix.ps1 -Restore
    .\netfix.ps1 -Watch -IntervalSec 120
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Restore,
    [switch]$Watch,
    [switch]$Deep,
    [switch]$Json,
    [string]$Config = '',
    [int]$IntervalSec = 60
)

trap { Write-Log ('FATAL: ' + $_.Exception.Message + ' @line ' + $_.InvocationInfo.ScriptLineNumber); continue }

$ErrorActionPreference = 'SilentlyContinue'

$Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$DataDir   = Join-Path $env:LOCALAPPDATA 'NetFix'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$LogPath   = Join-Path $DataDir 'netfix.log'
$StatePath = Join-Path $DataDir 'state.json'
$ProxyKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$script:Steps = New-Object System.Collections.ArrayList
$script:Sw = $null
$script:Cfg = $null
$script:Proxy = $null

# ---------------------------------------------------------------- output

function Write-Log([string]$Msg) {
    try { Add-Content -Path $LogPath -Value ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $Msg) -Encoding UTF8 } catch {}
}

function Stage([string]$Name) {
    $t = if ($script:Sw) { ' @' + [math]::Round($script:Sw.Elapsed.TotalSeconds, 1) + 's' } else { '' }
    Write-Log ('stage ' + $Name + $t)
}

function Add-Step([string]$Title, [string]$Level, [string]$Text, [string]$Hint = '') {
    [void]$script:Steps.Add([pscustomobject]@{ title = $Title; level = $Level; text = $Text; hint = $Hint })
    Write-Log ($Level + ' | ' + $Title + ' | ' + $Text)
}

function Show-Report {
    if (-not $Json) {
        Write-Host ''
        foreach ($s in $script:Steps) {
            switch ($s.level) {
                'OK'   { $c = 'Green';    $tag = '[ OK ]' }
                'FIX'  { $c = 'Cyan';     $tag = '[已修]' }
                'WARN' { $c = 'Yellow';   $tag = '[注意]' }
                'ERR'  { $c = 'Red';      $tag = '[异常]' }
                'SKIP' { $c = 'DarkGray'; $tag = '[跳过]' }
                default { $c = 'Gray';    $tag = '[ -- ]' }
            }
            Write-Host (' ' + $tag + '  ') -ForegroundColor $c -NoNewline
            Write-Host ($s.title.PadRight(10)) -NoNewline
            Write-Host (' ' + $s.text)
            if ($s.hint) { Write-Host ('        ↳ ' + $s.hint) -ForegroundColor DarkGray }
        }
    }
    $err  = @($script:Steps | Where-Object { $_.level -eq 'ERR' }).Count
    $fix  = @($script:Steps | Where-Object { $_.level -eq 'FIX' }).Count
    $warn = @($script:Steps | Where-Object { $_.level -eq 'WARN' }).Count
    $ok   = @($script:Steps | Where-Object { $_.level -eq 'OK' }).Count
    if (-not $Json) {
        Write-Host ''
        if ($err -eq 0) { Write-Host (' 结论：正常 ' + $ok + ' 项，已修 ' + $fix + ' 项，注意 ' + $warn + ' 项 —— 网络可用') -ForegroundColor Green }
        else            { Write-Host (' 结论：' + $err + ' 项未解决（已修 ' + $fix + ' 项），按 ↳ 处理') -ForegroundColor Red }
        if ($ok + $fix + $warn + $err -gt 0) { Write-Host (' 日志：' + $LogPath) -ForegroundColor DarkGray }
        Write-Host ''
    }
    return $err
}

# ---------------------------------------------------------------- helpers

function Test-Tcp([string]$TargetHost, [int]$Port, [int]$TimeoutMs = 400) {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $ok = $c.ConnectAsync($TargetHost, $Port).Wait($TimeoutMs)
        try { $c.Close() } catch {}
        return $ok
    } catch { return $false }
}

function Get-HttpCode([string]$Url, [string]$ProxyAddr = '', [int]$TimeoutSec = 10) {
    try {
        $curlArgs = @('-s', '--max-time', "$TimeoutSec", '-o', 'NUL', '-w', '%{http_code}', '-L')
        if ($ProxyAddr) { $curlArgs += @('-x', ('http://' + $ProxyAddr)) } else { $curlArgs += @('--noproxy', '*') }
        $code = & curl.exe @curlArgs $Url 2>$null
        if (-not $code) { return 0 }
        return [int]$code
    } catch { return 0 }
}

function Get-SysProxy {
    $p = Get-ItemProperty -Path $ProxyKey -ErrorAction SilentlyContinue
    $en = 0
    if ($p -and $null -ne $p.ProxyEnable) { $en = [int]$p.ProxyEnable }
    $sv = ''
    if ($p -and $p.ProxyServer) { $sv = [string]$p.ProxyServer }
    $hp = $sv
    if ($sv -match '=') {
        $last = ($sv -split ';' | Where-Object { $_ -match '=' } | Select-Object -Last 1)
        if ($last) { $hp = ($last -split '=', 2)[1] }
    }
    $h = ''; $pt = 0
    if ($hp -match '^([^:\s]+):(\d+)$') { $h = $Matches[1]; $pt = [int]$Matches[2] }
    elseif ($hp -match '^([^:\s]+)$')   { $h = $hp; $pt = 80 }
    return [pscustomobject]@{ Enable = $en; Server = $sv; HostName = $h; Port = $pt }
}

function Set-SysProxyState([int]$Enable, [string]$Server) {
    Add-Type -Namespace NetFix -Name W -MemberDefinition '[DllImport("wininet.dll")] public static extern bool InternetSetOption(IntPtr h,int o,IntPtr b,int l);' -ErrorAction SilentlyContinue
    if ($Enable -eq 1) {
        Set-ItemProperty -Path $ProxyKey -Name ProxyEnable -Value 1 -Type DWord
        if ($Server) { Set-ItemProperty -Path $ProxyKey -Name ProxyServer -Value $Server -Type String }
    } else {
        Set-ItemProperty -Path $ProxyKey -Name ProxyEnable -Value 0 -Type DWord
    }
    [void][NetFix.W]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
    [void][NetFix.W]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
}

function Save-State($Before) {
    if (Test-Path $StatePath) { return }
    $Before | ConvertTo-Json -Depth 4 | Set-Content -Path $StatePath -Encoding UTF8
    Write-Log 'state saved'
}

function Resolve-Name([string]$Name, [int]$BudgetMs = 5000) {
    try {
        $task = [Net.Dns]::GetHostAddressesAsync($Name)
        if (-not $task.Wait($BudgetMs)) { return @{ status = 'timeout'; ip = '' } }
        $ips = @($task.Result | ForEach-Object { $_.IPAddressToString })
        if ($ips.Count -eq 0) { return @{ status = 'empty'; ip = '' } }
        return @{ status = 'ok'; ip = ($ips -join ',') }
    } catch { return @{ status = 'fail'; ip = '' } }
}

# ---------------------------------------------------------------- config

function New-DefaultConfig {
    return [pscustomobject]@{
        endpoints = @(
            [pscustomobject]@{ name = '国内站点'; url = 'https://www.baidu.com'; expect = @(200, 204, 301); viaProxy = $false; required = $true }
            [pscustomobject]@{ name = '国际站点'; url = 'https://www.gstatic.com/generate_204'; expect = @(204, 200); viaProxy = $false; required = $false }
        )
        dnsNames  = @('www.baidu.com', 'github.com')
        dnsExpect = [pscustomobject]@{}
        services  = @()
        timeCheck = $true
    }
}

function Load-Config {
    $path = $Config
    if (-not $path) { $path = Join-Path $Root 'netfix.config.json' }
    if (-not (Test-Path $path)) {
        if ($Config) { Add-Step '配置文件' 'ERR' ("找不到 " + $Config) '检查路径，或去掉 -Config 用内置默认'; return $null }
        return (New-DefaultConfig)
    }
    try {
        $c = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $c.endpoints) { $c | Add-Member -NotePropertyName endpoints -NotePropertyValue @() -Force }
        if (-not $c.dnsNames)  { $c | Add-Member -NotePropertyName dnsNames  -NotePropertyValue @('www.baidu.com') -Force }
        if (-not $c.services)  { $c | Add-Member -NotePropertyName services  -NotePropertyValue @() -Force }
        return $c
    } catch {
        Add-Step '配置文件' 'ERR' ('解析失败：' + $_.Exception.Message) 'JSON 格式问题（尾逗号 / 注释 / 中文引号）'
        return $null
    }
}

# ---------------------------------------------------------------- checks

function Test-Link {
    Stage 'link'
    $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric, ifMetric)
    if ($routes.Count -eq 0) { Add-Step '网络链路' 'ERR' '没有默认路由' 'WiFi / 网线没连上，或网卡被禁用'; return $false }
    $r = $routes[0]
    $adapter = Get-NetAdapter -InterfaceIndex $r.ifIndex -ErrorAction SilentlyContinue
    if (-not $adapter -or $adapter.Status -ne 'Up') { Add-Step '网络链路' 'ERR' ($r.InterfaceAlias + ' 状态不是 Up') '右键网卡 → 启用'; return $false }
    $ip = (Get-NetIPAddress -InterfaceIndex $r.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress
    $gw = $r.NextHop
    $gwOk = $false
    if ($gw -and $gw -ne '0.0.0.0') { $gwOk = (Test-Tcp $gw 53 500) -or (Test-Tcp $gw 443 500) }
    if ($gwOk) { Add-Step '网络链路' 'OK' ($adapter.Name + ' ' + $ip + ' → 网关 ' + $gw + ' 可达') }
    else       { Add-Step '网络链路' 'OK' ($adapter.Name + ' ' + $ip + ' → 网关 ' + $gw + '（不回探测，常见）') }
    return $true
}

function Test-Proxy {
    Stage 'proxy'
    $sp = Get-SysProxy
    $script:Proxy = $sp
    if ($sp.Enable -eq 1) {
        $alive = ($sp.Port -gt 0) -and (Test-Tcp $sp.HostName $sp.Port 500)
        if ($alive) {
            Add-Step '系统代理' 'OK' ('开 → ' + $sp.HostName + ':' + $sp.Port + '（有程序在监听）')
        } elseif ($Check -or $Json) {
            Add-Step '系统代理' 'ERR' ('开 → ' + $sp.HostName + ':' + $sp.Port + '，但没人监听') '这是「连不上 / 10061」最常见的原因：跑一次不带 -Check 的修复'
        } else {
            Save-State ([pscustomobject]@{ Enable = $sp.Enable; Server = $sp.Server })
            Set-SysProxyState 0 ''
            Add-Step '系统代理' 'FIX' ('指向 ' + $sp.HostName + ':' + $sp.Port + ' 但没人监听，已关掉（改回直连）')
        }
    } else {
        Add-Step '系统代理' 'OK' '关（直连）'
    }

    Stage 'env'
    $names = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY')
    $bad = @(); $any = $false
    foreach ($n in $names) {
        $v = [Environment]::GetEnvironmentVariable($n, 'Process')
        if (-not $v) { $v = [Environment]::GetEnvironmentVariable($n, 'User') }
        if (-not $v) { $v = [Environment]::GetEnvironmentVariable($n, 'Machine') }
        if (-not $v) { continue }
        if ($n -eq 'NO_PROXY') { $any = $true; continue }
        $any = $true
        $addr = if ($v -match '://') { ($v -split '://', 2)[1] } else { $v }
        $addr = $addr.TrimEnd('/')
        if ($addr -match '^([^:\s]+):(\d+)$') {
            if (-not (Test-Tcp $Matches[1] ([int]$Matches[2]) 400)) { $bad += ($n + '=' + $v) }
        }
    }
    if ($bad.Count -gt 0) { Add-Step '代理环境变量' 'WARN' ('指向死端口：' + ($bad -join '; ')) '新开终端前先 set HTTP_PROXY= 清掉；系统级的在「环境变量」里删' }
    elseif ($any)         { Add-Step '代理环境变量' 'OK' '已设置，端口是活的' }
    else                  { Add-Step '代理环境变量' 'OK' '未设置' }

    Stage 'winhttp'
    $w = (& netsh winhttp show proxy 2>$null) -join ' '
    if ($w -match '直接访问|Direct access|没有代理服务器|No proxy') { Add-Step 'WinHTTP' 'OK' '直连' }
    elseif ($w -match '(\d{1,3}(\.\d{1,3}){3}):(\d+)') {
        $wh = $Matches[1]; $wp = [int]$Matches[3]
        if (Test-Tcp $wh $wp 400) { Add-Step 'WinHTTP' 'OK' ('走 ' + $wh + ':' + $wp + '（活的）') }
        else { Add-Step 'WinHTTP' 'WARN' ('配了代理但端口不通：' + $wh + ':' + $wp) '管理员执行：netsh winhttp reset proxy' }
    } else { Add-Step 'WinHTTP' 'OK' '默认' }
}

function Test-Dns {
    Stage 'dns'
    $names = @($script:Cfg.dnsNames)
    if ($Deep) { $names += @('www.google.com', 'api.openai.com') }
    $bad = @(); $slowd = @(); $okList = @()
    foreach ($n in $names) {
        if (-not $n) { continue }
        $r = Resolve-Name $n 5000
        if ($r.status -ne 'ok') { $bad += ($n + '=' + $r.status); continue }
        if ($r.ip -match '^(0\.0\.0\.0|127\.)') { $bad += ($n + '=' + $r.ip + '（被劫持）'); continue }
        if ($script:Cfg.dnsExpect -and ($script:Cfg.dnsExpect.PSObject.Properties.Name -contains $n)) {
            $pat = [string]$script:Cfg.dnsExpect.$n
            if ($r.ip -notmatch $pat) { $slowd += ($n + '=' + $r.ip + '（与预期 ' + $pat + ' 不符）'); continue }
        }
        $okList += $n
    }
    if ($bad.Count -gt 0) {
        Add-Step 'DNS 解析' 'ERR' ($bad -join '；') '管理员执行：netsh interface ip set dns name="WLAN" static 223.5.5.5'
    } elseif ($slowd.Count -gt 0) {
        Add-Step 'DNS 解析' 'WARN' ($slowd -join '；') '若访问该域名异常，换一个 DNS 试试（见 README）'
    } else {
        Add-Step 'DNS 解析' 'OK' (($okList -join '、') + ' 都解析正常')
    }
}

function Test-DnsServers {
    Stage 'dnssrv'
    $srvs = @()
    try { $srvs = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.ServerAddresses } | ForEach-Object { $_.ServerAddresses }) } catch {}
    $uniq = @($srvs | Where-Object { $_ } | Select-Object -Unique)
    if ($uniq.Count -eq 0) { Add-Step 'DNS 服务器' 'WARN' '没有配置 DNS 服务器' '建议设为 223.5.5.5 / 119.29.29.29'; return }
    $loop = @($uniq | Where-Object { $_ -match '^(127\.|0\.0\.0\.0$)' })
    if ($loop.Count -eq $uniq.Count) { Add-Step 'DNS 服务器' 'WARN' ('只有本机地址：' + ($uniq -join ',') + '（通常是代理软件的 TUN/DNS 劫持）') '关掉代理后仍如此，手动改 DNS' }
    else { Add-Step 'DNS 服务器' 'OK' ($uniq -join ', ') }
}

function Test-Hosts {
    Stage 'hosts'
    $hostsPath = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
    if (-not (Test-Path $hostsPath)) { Add-Step 'hosts' 'OK' '文件不存在（正常）'; return }
    $hits = @()
    foreach ($l in (Get-Content $hostsPath -ErrorAction SilentlyContinue)) {
        if ($l -match '^\s*#' -or $l -notmatch '\S') { continue }
        if ($l -match '^\s*(0\.0\.0\.0|127\.\d+\.\d+\.\d+|::1)\s+(\S+)') { $hits += ('    ' + $l.Trim()) }
    }
    if ($hits.Count -gt 0) {
        $show = if ($hits.Count -gt 3) { ($hits[0..2] -join ' | ') + ' …共 ' + $hits.Count + ' 条' } else { $hits -join ' | ' }
        Add-Step 'hosts' 'WARN' ('有 ' + $hits.Count + ' 行把域名指向本机/黑洞：' + $show) ('编辑 ' + $hostsPath + ' 注释掉可疑行')
    } else { Add-Step 'hosts' 'OK' '没有可疑条目' }
}

function Test-TimeSkew {
    Stage 'time'
    if ($script:Cfg.timeCheck -eq $false) { Add-Step '系统时间' 'SKIP' '配置里关闭了'; return }
    try {
        $req = [Net.WebRequest]::Create('http://www.msftconnecttest.com/connecttest.txt')
        $req.Timeout = 5000; $req.Method = 'HEAD'
        $rs = $req.GetResponse()
        $date = $rs.Headers['Date']
        $rs.Close()
        if ($date) {
            $srv = [datetime]::Parse($date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
            $skew = [math]::Abs(((Get-Date).ToUniversalTime() - $srv).TotalSeconds)
            if ($skew -gt 300) { Add-Step '系统时间' 'ERR' ('偏差 ' + [math]::Round($skew) + ' 秒') '时间不对会让 TLS 握手失败：设置 → 时间和语言 → 立即同步' }
            else { Add-Step '系统时间' 'OK' ('偏差 ' + [math]::Round($skew) + ' 秒') }
        } else { Add-Step '系统时间' 'OK' '拿不到基准时间（跳过）' }
    } catch { Add-Step '系统时间' 'OK' '拿不到基准时间（跳过）' }
}

function Test-Services {
    Stage 'services'
    $list = @($script:Cfg.services)
    if ($list.Count -eq 0) { Add-Step '本地服务' 'SKIP' '未配置（config 里 services）'; return }
    foreach ($s in $list) {
        if (-not $s) { continue }
        $h = if ($s.host) { [string]$s.host } else { '127.0.0.1' }
        $p = [int]$s.port
        $nm = if ($s.name) { [string]$s.name } else { ($h + ':' + $p) }
        if (Test-Tcp $h $p 500) { Add-Step ('服务 ' + $nm) 'OK' ($h + ':' + $p + ' 在监听'); continue }
        if (-not ($Check -or $Json) -and $s.start -and (Test-Path ([string]$s.start))) {
            Start-Process -FilePath ([string]$s.start) -WindowStyle Minimized
            Start-Sleep -Seconds 2
            if (Test-Tcp $h $p 800) { Add-Step ('服务 ' + $nm) 'FIX' ('原本没在跑，已启动 ' + $s.start); continue }
            Add-Step ('服务 ' + $nm) 'ERR' '启动失败' '手动打开它看报错'
            continue
        }
        $lvl = if ($s.required -eq $false) { 'WARN' } else { 'ERR' }
        if ($s.start) { Add-Step ('服务 ' + $nm) $lvl ($h + ':' + $p + ' 没在监听') ('启动：' + $s.start) }
        else { Add-Step ('服务 ' + $nm) $lvl ($h + ':' + $p + ' 没在监听') '把服务开起来，或在 config 里填 start 路径' }
    }
}

function Test-Endpoints {
    Stage 'endpoints'
    $list = @($script:Cfg.endpoints)
    if ($list.Count -eq 0) { Add-Step '接口连通' 'SKIP' '未配置（config 里 endpoints）'; return }
    $proxyOn = ''
    if ($script:Proxy -and $script:Proxy.Enable -eq 1 -and $script:Proxy.Port -gt 0) { $proxyOn = ($script:Proxy.HostName + ':' + $script:Proxy.Port) }
    foreach ($e in $list) {
        if (-not $e -or -not $e.url) { continue }
        $nm = if ($e.name) { [string]$e.name } else { [string]$e.url }
        $useProxy = ''
        if ($e.viaProxy -eq $true -and $proxyOn) { $useProxy = $proxyOn }
        $to = 10; if ($script:Cfg.timeoutSec) { $to = [int]$script:Cfg.timeoutSec }
        $code = Get-HttpCode ([string]$e.url) $useProxy $to
        $expect = @($e.expect | Where-Object { $_ })
        if ($expect.Count -eq 0) { $expect = @(200, 204) }
        $ok = ($code -gt 0) -and ($expect -contains $code)
        $via = if ($useProxy) { '（经 ' + $useProxy + '）' } else { '' }
        if ($ok) { Add-Step ('接口 ' + $nm) 'OK' ('HTTP ' + $code + $via); continue }
        $lvl = if ($e.required -eq $false) { 'WARN' } else { 'ERR' }
        Add-Step ('接口 ' + $nm) $lvl ('HTTP ' + $code + $via + '（期望 ' + ($expect -join '/') + '）') '先在浏览器打开同一地址；若需代理访问，请打开代理或把 viaProxy 设为 true'
    }
}

# ---------------------------------------------------------------- flows

function Invoke-Fix {
    $script:Steps.Clear()
    $script:Sw = [Diagnostics.Stopwatch]::StartNew()
    Stage 'start'
    $script:Cfg = Load-Config
    if (-not $script:Cfg) { $null = Show-Report; return 2 }
    if (Test-Link) {
        Test-Proxy
        Test-Dns
        Test-DnsServers
        Test-Hosts
        Test-TimeSkew
        Test-Services
        Test-Endpoints
    }
    return (Show-Report)
}

function Invoke-Restore {
    if (-not (Test-Path $StatePath)) { Write-Host ' 没有可还原的记录（state.json 不存在）' -ForegroundColor DarkGray; return 0 }
    try {
        $st = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        Set-SysProxyState ([int]$st.Enable) ([string]$st.Server)
        Write-Host (' 已还原系统代理：Enable=' + $st.Enable + ' Server=' + $st.Server) -ForegroundColor Cyan
        Remove-Item $StatePath -Force
        return 0
    } catch { Write-Host (' 还原失败：' + $_.Exception.Message) -ForegroundColor Red; return 2 }
}

# ---------------------------------------------------------------- main

if (-not $Json) {
    Write-Host ''
    Write-Host ' NetFix · 本地网络体检与一键修复（无需管理员）' -ForegroundColor Cyan
    Write-Host (' ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor DarkGray
}
Write-Log '==== run'

if ($Restore) { exit (Invoke-Restore) }

if ($Watch) {
    while ($true) {
        $null = Invoke-Fix
        if (-not $Json) { Write-Host (' 下次检查 ' + $IntervalSec + ' 秒后（Ctrl+C 退出）') -ForegroundColor DarkGray }
        Start-Sleep -Seconds $IntervalSec
    }
}

$errCode = Invoke-Fix
if ($Json) {
    $errs = @($script:Steps | Where-Object { $_.level -eq 'ERR' }).Count
    $out = [pscustomobject]@{
        ok    = ($errs -eq 0)
        errors = $errs
        steps = @($script:Steps)
        log   = $LogPath
        time  = (Get-Date).ToString('o')
    }
    $out | ConvertTo-Json -Depth 6
    exit $(if ($errs -gt 0) { 1 } else { 0 })
}
if ($errCode -eq 2) { exit 2 }
$finalErr = @($script:Steps | Where-Object { $_.level -eq 'ERR' }).Count
exit $(if ($finalErr -gt 0) { 1 } else { 0 })