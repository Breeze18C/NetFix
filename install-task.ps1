<#
.SYNOPSIS
    Make NetFix run automatically (per-user, no admin required if possible).
    让 NetFix 自动运行：优先注册计划任务；没有权限时退回「启动文件夹」方式。
.EXAMPLE
    .\install-task.ps1
    .\install-task.ps1 -IntervalSec 600
    .\install-task.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [int]$IntervalSec = 300
)

$taskName = 'NetFix 网络体检'
$script   = Join-Path $PSScriptRoot 'netfix.ps1'
$startup  = [Environment]::GetFolderPath('Startup')
$lnkPath  = Join-Path $startup 'NetFix 网络体检.lnk'

function Remove-Existing {
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $removedTask = $false
    if ($t) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue; $removedTask = $true }
    $removedLnk = $false
    if (Test-Path $lnkPath) { Remove-Item $lnkPath -Force; $removedLnk = $true }
    return [pscustomobject]@{ Task = $removedTask; Link = $removedLnk }
}

if (-not (Test-Path $script)) { Write-Host " 找不到 $script" -ForegroundColor Red; exit 2 }

if ($Uninstall) {
    $r = Remove-Existing
    if (-not $r.Task -and -not $r.Link) { Write-Host ' 没有已安装的自动运行项' -ForegroundColor DarkGray; exit 0 }
    if ($r.Task) { Write-Host (' 已移除计划任务：' + $taskName) -ForegroundColor Cyan }
    if ($r.Link) { Write-Host ' 已移除启动文件夹快捷方式' -ForegroundColor Cyan }
    exit 0
}

Remove-Existing | Out-Null

$registered = $false
try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script + '"')
    $t1 = New-ScheduledTaskTrigger -AtLogOn
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Seconds $IntervalSec) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($t1, $t2) -Settings $set -Description '登录时与定时静默运行 NetFix 本地网络体检与修复' -Force -ErrorAction Stop | Out-Null
    $registered = $true
} catch {
    Write-Host (' 计划任务注册不了（' + $_.Exception.Message.Split([char]10)[0] + '）') -ForegroundColor Yellow
    Write-Host ' 退回「启动文件夹」方式：只在登录时跑一次，不做定时。' -ForegroundColor Yellow
}

if ($registered) {
    Write-Host (' 已注册计划任务：' + $taskName + '（每 ' + [math]::Round($IntervalSec / 60, 1) + ' 分钟一次）') -ForegroundColor Green
} else {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($lnkPath)
    $sc.TargetPath = 'powershell.exe'
    $sc.Arguments = ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script + '"')
    $sc.WorkingDirectory = $PSScriptRoot
    $sc.Description = 'NetFix 本地网络体检'
    $sc.Save()
    Write-Host (' 已放置登录启动快捷方式：' + $lnkPath) -ForegroundColor Green
}

Write-Host ' 日志：%LOCALAPPDATA%\NetFix\netfix.log' -ForegroundColor DarkGray
Write-Host ' 移除：.\install-task.ps1 -Uninstall' -ForegroundColor DarkGray