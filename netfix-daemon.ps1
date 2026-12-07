#Requires -Version 5.1
<#
.SYNOPSIS
    NetFix 守护进程：定时体检 + 自动修复，可一键开关。

.DESCRIPTION
    后台常驻，按间隔做两件事：
      1) 调用 netfix.ps1 做一轮体检/修复（系统代理、DNS、hosts、时间、本地服务…）
      2) 代理线路自愈：如果系统代理开着、端口也在听，但经它上不去外网，
         就找到本地代理软件的 API（Clash 系），换一个能用的节点再复测。
    单实例运行，日志写在 %LOCALAPPDATA%\NetFix\daemon.log。

.PARAMETER Start
    启动守护（默认动作）。已在跑就只提示，不重复起。

.PARAMETER Stop
    停止守护。

.PARAMETER Status
    看状态：是否在跑、PID、最近几行日志、最近一次修复结果。

.PARAMETER Daemon
    内部用：真正跑循环的那个进程。一般不用手动加。

.PARAMETER IntervalSec
    间隔秒数，默认 60。

.PARAMETER NoProxyHeal
    只做 NetFix 本地修复，不动代理节点。

.EXAMPLE
    .\netfix-daemon.ps1 -Start
    .\netfix-daemon.ps1 -Status
    .\netfix-daemon.ps1 -Stop
#>
[CmdletBinding()]
param(
    [switch]$Start,
    [switch]$Stop,
    [switch]$Status,
    [switch]$Daemon,
    [int]$IntervalSec = 60,
    [switch]$Toggle,
    [switch]$ToggleAutostart,
    [switch]$AutostartStatus,
    [switch]$NoProxyHeal,
    [string]$Config = ''
)

$ErrorActionPreference = 'SilentlyContinue'

$Root    = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$DataDir = Join-Path $env:LOCALAPPDATA 'NetFix'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
$PidPath  = Join-Path $DataDir 'daemon.pid'
$LogPath  = Join-Path $DataDir 'daemon.log'
$LastGood = Join-Path $DataDir 'clash-last-good.txt'
$NetFix   = Join-Path $Root 'netfix.ps1'
$SelfPath = $PSCommandPath
$ProxyKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$RunKey   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName  = 'NetFixDaemon'

function Log([string]$Msg) {
    try { Add-Content -Path $LogPath -Value ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $Msg) -Encoding UTF8 } catch {}
}

function Write-Host2([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
}

# ------------------------------------------------------------ sys proxy

function Get-SysProxy {
    $p = Get-ItemProperty $ProxyKey -ErrorAction SilentlyContinue
    $enable = 0; if ($p -and $p.ProxyEnable) { $enable = [int]$p.ProxyEnable }
    $server = ''; if ($p) { $server = [string]$p.ProxyServer }
    $hostName = ''; $port = 0
    if ($server) {
        $first = ($server -split ';')[0]
        if ($first -match '=') { $first = ($first -split '=', 2)[1] }
        $first = $first -replace '^https?://', ''
        if ($first -match '^\[([^\]]+)\]:(\d+)$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
        elseif ($first -match '^([^:]+):(\d+)$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
        elseif ($first -match '^([^:]+)$') { $hostName = $Matches[1]; $port = 8080 }
    }
    return [pscustomobject]@{ Enable = $enable; Server = $server; HostName = $hostName; Port = $port }
}

function Test-Tcp([string]$TargetHost, [int]$Port, [int]$TimeoutMs = 500) {
    if (-not $TargetHost -or $Port -le 0) { return $false }
    $c = New-Object Net.Sockets.TcpClient
    try {
        $t = $c.ConnectAsync($TargetHost, $Port)
        if (-not $t.Wait($TimeoutMs)) { return $false }
        return $c.Connected
    } catch { return $false } finally { try { $c.Close() } catch {} }
}

function Get-HttpCode([string]$Url, [string]$ProxyAddr = '', [int]$TimeoutSec = 12) {
    $a = @('-s', '-o', 'NUL', '-L', '--max-time', [string]$TimeoutSec, '-w', '%{http_code}')
    if ($ProxyAddr) { $a += @('-x', $ProxyAddr) }
    $a += $Url
    try {
        $r = & curl.exe @a 2>$null
        if ($r) { return [int]$r }
    } catch {}
    return 0
}

# ------------------------------------------------------------ clash api

function Test-ClashApi([int]$Port) {
    if ($Port -le 0) { return $false }
    try {
        $v = Invoke-RestMethod ('http://127.0.0.1:' + $Port + '/version') -TimeoutSec 2
        return [bool]$v.version
    } catch { return $false }
}

function Get-ClashApiPort {
    $cands = New-Object System.Collections.ArrayList
    $cfg = Join-Path $env:USERPROFILE '.config\clash\config.yaml'
    foreach ($p in @($cfg, (Join-Path $env:APPDATA 'clash\config.yaml'), (Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev\config.yaml'))) {
        if (Test-Path $p) {
            $line = (Select-String -Path $p -Pattern 'external-controller:\s*\S+:\s*(\d+)' -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($line -and $line.Matches.Count -gt 0) { [void]$cands.Add([int]$line.Matches[0].Groups[1].Value) }
        }
    }
    # 从正在跑的代理进程的监听端口里找
    $pids = @(Get-Process -Name 'clash-win64', 'clash', 'mihomo', 'Clash', 'ClashX', 'verge-mihomo' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if ($pids.Count -gt 0) {
        $lines = @(netstat -ano | Where-Object { $_ -match 'LISTENING' })
        foreach ($ln in $lines) {
            $cols = ($ln.Trim() -split '\s+')
            if ($cols.Count -ge 5 -and $pids -contains [int]$cols[4]) {
                if ($cols[1] -match '^127\.0\.0\.1:(\d+)$') { [void]$cands.Add([int]$Matches[1]) }
            }
        }
    }
    foreach ($p in @(9090, 6170, 58999, 59000, 62843, 9097, 53061)) { [void]$cands.Add($p) }
    foreach ($p in ($cands | Select-Object -Unique)) {
        if (Test-ClashApi $p) { return $p }
    }
    return 0
}

function Call-Clash([int]$ApiPort, [string]$Method, [string]$Path, [string]$Json) {
    $uri = 'http://127.0.0.1:' + $ApiPort + $Path
    try {
        if ($Json) {
            $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
            return Invoke-RestMethod -Method $Method -Uri $uri -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 10
        }
        return Invoke-RestMethod -Method $Method -Uri $uri -TimeoutSec 10
    } catch { return $null }
}

function Get-ClashGroups([int]$ApiPort) {
    $px = Call-Clash $ApiPort 'GET' '/proxies' ''
    if (-not $px) { return @() }
    $out = @()
    foreach ($prop in $px.proxies.PSObject.Properties) {
        if ($prop.Value.type -in @('Selector', 'URLTest', 'Fallback', 'LoadBalance')) {
            $out += [pscustomobject]@{ Name = $prop.Name; Now = $prop.Value.now; All = @($prop.Value.all) }
        }
    }
    return $out
}

function Set-ClashNode([int]$ApiPort, [string]$Group, [string]$Node) {
    $json = '{"name":"' + ($Node -replace '\\', '\\\\' -replace '"', '\"') + '"}'
    $null = Call-Clash $ApiPort 'PUT' ('/proxies/' + [uri]::EscapeDataString($Group)) $json
    $px = Call-Clash $ApiPort 'GET' ('/proxies/' + [uri]::EscapeDataString($Group)) ''
    if ($px -and $px.now -eq $Node) { return $true }
    return $false
}

function Test-ClashNodeDelay([int]$ApiPort, [string]$Node, [int]$TimeoutMs = 3000) {
    $p = '/proxies/' + [uri]::EscapeDataString($Node) + '/delay?timeout=' + $TimeoutMs + '&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204'
    $r = Call-Clash $ApiPort 'GET' $p ''
    if ($r -and $r.delay) { return [int]$r.delay }
    return 0
}

# ------------------------------------------------------------ proxy heal

function Invoke-ProxyHeal {
    if ($NoProxyHeal) { return 'off（-NoProxyHeal）' }

    $sp = Get-SysProxy
    if ($sp.Enable -ne 1) { return 'skip（系统代理没开）' }
    if (-not (Test-Tcp $sp.HostName $sp.Port 600)) { return 'skip（代理端口没在听，交给 netfix 处理）' }

    $proxyAddr = 'http://' + $sp.HostName + ':' + $sp.Port
    $code = Get-HttpCode 'https://github.com' $proxyAddr 12
    if ($code -eq 200 -or $code -eq 301) { return 'ok（线路正常）' }

    Log ("线路异常：经 " + $proxyAddr + " 访问 github 返回 " + $code + "，开始找可用节点")

    $api = Get-ClashApiPort
    if ($api -le 0) { return ('fail（经代理不通 ' + $code + '，且没找到代理软件的 API）') }

    $groups = @(Get-ClashGroups $api)
    if ($groups.Count -eq 0) { return 'fail（找到 API 但读不到节点组）' }

    # 优先修那些「当前选中的节点就是出口」的组：GLOBAL 与 名称里带"选择"的
    $targets = @()
    $g0 = $groups | Where-Object { $_.Name -eq 'GLOBAL' }
    if ($g0) { $targets += $g0 }
    foreach ($g in $groups) { if ($g.Name -match '选择|Proxy|节点') { $targets += $g } }
    if ($targets.Count -eq 0) { $targets = @($groups[0]) }

    $prevGood = ''
    if ($LastGood -and (Test-Path $LastGood)) { $prevGood = (Get-Content $LastGood -Raw -Encoding UTF8).Trim() }

    foreach ($g in $targets) {
        $cands = @($g.All | Where-Object { $_ -and ($_ -notmatch 'DIRECT|REJECT|自动|下载专用|x0\.01|流量|过期|剩余|套餐|官网|重置') })
        if ($cands.Count -eq 0) { continue }

        $ordered = New-Object System.Collections.ArrayList
        if ($prevGood -and ($cands -contains $prevGood)) { [void]$ordered.Add($prevGood) }
        foreach ($c in $cands) { if ($c -ne $prevGood) { [void]$ordered.Add($c) } }

        $tried = 0
        foreach ($node in $ordered) {
            if ($tried -ge 12) { break }
            $tried++
            $d = Test-ClashNodeDelay $api $node 3000
            if ($d -le 0) { continue }
            Log ("候选 " + $g.Name + " / " + $node + " 延迟 " + $d + "ms")
            if (-not (Set-ClashNode $api $g.Name $node)) { Log ("切换失败: " + $node); continue }
            Start-Sleep -Milliseconds 600
            $c2 = Get-HttpCode 'https://github.com' $proxyAddr 12
            if ($c2 -eq 200 -or $c2 -eq 301) {
                [IO.File]::WriteAllText($LastGood, $node, (New-Object Text.UTF8Encoding($false)))
                Log ('已切换 ' + $g.Name + ' -> ' + $node + '（延迟 ' + $d + 'ms，实测 ' + $c2 + '）')
                return ('fixed（' + $g.Name + ' -> ' + $node + '，' + $d + 'ms）')
            }
        }
    }
    Log '没有找到能用的节点'
    return ('fail（试了 ' + $targets.Count + ' 个组，没有可用节点）')
}

# ------------------------------------------------------------ control

function Get-RunningPid {
    if (-not (Test-Path $PidPath)) { return 0 }
    $t = (Get-Content $PidPath -Raw -Encoding UTF8).Trim()
    $id = 0
    if (-not [int]::TryParse($t, [ref]$id)) { return 0 }
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -match 'powershell|pwsh') { return $id }
    return 0
}

function Start-Daemon {
    $running = Get-RunningPid
    if ($running -gt 0) {
        Write-Host2 (' 守护已经在跑（PID ' + $running + '），不用重复启动。') 'Yellow'
        Write-Host2 (' 日志：' + $LogPath) 'DarkGray'
        return 0
    }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $SelfPath + '"'), '-Daemon', '-IntervalSec', [string]$IntervalSec)
    if ($NoProxyHeal) { $argList += '-NoProxyHeal' }
    if ($Config) { $argList += @('-Config', ('"' + $Config + '"')) }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 2
    $ok = Get-RunningPid
    if ($ok -gt 0) {
        Write-Host2 (' 守护已启动（PID ' + $ok + '），每 ' + $IntervalSec + ' 秒检查一次。') 'Green'
        Write-Host2 (' 日志：' + $LogPath) 'DarkGray'
        return 0
    }
    Write-Host2 ' 启动失败：进程很快就退出了，看看日志。' 'Red'
    return 1
}

function Stop-Daemon {
    $running = Get-RunningPid
    if ($running -le 0) {
        Write-Host2 ' 守护没在跑。' 'DarkGray'
        Remove-Item $PidPath -Force -ErrorAction SilentlyContinue
        return 0
    }
    try { Stop-Process -Id $running -Force -ErrorAction Stop } catch {}
    Start-Sleep -Milliseconds 500
    if ((Get-RunningPid) -eq 0) {
        Remove-Item $PidPath -Force -ErrorAction SilentlyContinue
        Write-Host2 (' 守护已停止（PID ' + $running + '）。') 'Green'
        return 0
    }
    Write-Host2 ' 停止失败，可能权限不足。' 'Red'
    return 1
}

function Show-Status {
    $running = Get-RunningPid
    if ($running -gt 0) { Write-Host2 (' 守护：运行中（PID ' + $running + '）') 'Green' }
    else { Write-Host2 ' 守护：没在跑' 'Yellow' }
    $null = Show-Autostart
    if (Test-Path $LogPath) {
        Write-Host2 ''
        Write-Host2 ' 最近 12 行日志：' 'Gray'
        Get-Content $LogPath -Tail 12 -Encoding UTF8 | ForEach-Object { Write-Host ('   ' + $_) -ForegroundColor DarkGray }
    } else {
        Write-Host2 (' 还没有日志（' + $LogPath + '）') 'DarkGray'
    }
    return 0
}

# ------------------------------------------------------------ daemon loop

function Invoke-DaemonLoop {
    $myPid = $PID
    [IO.File]::WriteAllText($PidPath, [string]$myPid, (New-Object Text.UTF8Encoding($false)))
    Log ('==== daemon start pid=' + $myPid + ' interval=' + $IntervalSec + 's proxyHeal=' + (-not $NoProxyHeal))
    $round = 0
    while ($true) {
        $round++
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $errs = -1; $fixed = 0
        try {
            $raw = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $NetFix -Json 2>$null | Out-String
            if ($raw) {
                $r = $raw | ConvertFrom-Json
                if ($r) {
                    $errs = @($r.steps | Where-Object { $_.level -eq 'ERR' }).Count
                    $fixed = @($r.steps | Where-Object { $_.level -eq 'FIX' }).Count
                }
            }
        } catch { Log ('netfix 调用异常：' + $_.Exception.Message) }

        $heal = 'skip'
        try { $heal = Invoke-ProxyHeal } catch { Log ('proxyHeal 异常：' + $_.Exception.Message + ' @line ' + $_.InvocationInfo.ScriptLineNumber) }

        $ms = [int]$sw.Elapsed.TotalMilliseconds
        if ($fixed -gt 0 -or $errs -gt 0 -or $heal -match '^(fixed|fail)') {
            Log ('round ' + $round + ' errs=' + $errs + ' fixed=' + $fixed + ' proxy=' + $heal + ' ' + $ms + 'ms')
        } elseif ($round % 20 -eq 0) {
            Log ('round ' + $round + ' 一切正常 proxy=' + $heal + ' ' + $ms + 'ms')
        }
        Start-Sleep -Seconds $IntervalSec
    }
}

# ------------------------------------------------------------ autostart

function Get-AutostartValue {
    try { return [string](Get-ItemProperty -Path $RunKey -Name $RunName -ErrorAction Stop).$RunName } catch { return '' }
}

function Enable-Autostart {
    $arg = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $SelfPath + '" -Start'
    New-Item -Path $RunKey -Force | Out-Null
    Set-ItemProperty -Path $RunKey -Name $RunName -Value $arg -Type String
    return (Get-AutostartValue)
}

function Disable-Autostart {
    Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue
}

function Toggle-Autostart {
    if (Get-AutostartValue) {
        Disable-Autostart
        Write-Host2 ' 已关闭开机自启。' 'Green'
        Write-Host2 ' （当前已经跑着的守护不受影响，关它用 NetFix 守护-开关.cmd）' 'DarkGray'
    } else {
        $v = Enable-Autostart
        if ($v) {
            Write-Host2 ' 已开启开机自启：登录后自动启动守护。' 'Green'
            Write-Host2 (' 注册项：HKCU\...\Run\' + $RunName) 'DarkGray'
        } else {
            Write-Host2 ' 开启失败，写不进注册表 Run 项。' 'Red'
        }
    }
    return 0
}

function Show-Autostart {
    $v = Get-AutostartValue
    if ($v) {
        Write-Host2 ' 开机自启：已开启' 'Green'
        Write-Host2 ('   ' + $v) 'DarkGray'
    } else {
        Write-Host2 ' 开机自启：未开启' 'Yellow'
    }
    return 0
}

# ------------------------------------------------------------ entry

if ($Daemon) { Invoke-DaemonLoop; exit 0 }
if ($Toggle) { if ((Get-RunningPid) -gt 0) { exit (Stop-Daemon) } else { exit (Start-Daemon) } }
if ($ToggleAutostart) { exit (Toggle-Autostart) }
if ($AutostartStatus) { exit (Show-Autostart) }
if ($Stop)   { exit (Stop-Daemon) }
if ($Status) { exit (Show-Status) }
exit (Start-Daemon)
