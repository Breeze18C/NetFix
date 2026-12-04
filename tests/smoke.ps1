<#
.SYNOPSIS
    Smoke test for NetFix: checks that the script parses, reports, and exits sanely.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'netfix.ps1'
$fail = 0

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host (' PASS  ' + $Name) -ForegroundColor Green }
    else { Write-Host (' FAIL  ' + $Name + '  ' + $Detail) -ForegroundColor Red; $script:fail++ }
}

# 1. parse
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$errs)
$errDetail = ($errs | ForEach-Object { $_.Message }) -join '; '
Check '语法解析' ($errs.Count -eq 0) $errDetail

# 2. -Check exit code
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Check | Out-Null
Check '体检模式可运行' ($LASTEXITCODE -in 0, 1) ('exit=' + $LASTEXITCODE)

# 3. JSON output
$json = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Json
Check 'JSON 模式可解析' ([bool]($json -match '"ok"')) ''
$obj = $null
try { $obj = $json | ConvertFrom-Json } catch {}
Check 'JSON 结构完整' ($null -ne $obj -and $null -ne $obj.steps -and $obj.steps.Count -gt 0) ''

# 4. bad config returns 2
$bad = Join-Path $env:TEMP 'netfix-bad.json'
'{oops}' | Set-Content -Path $bad -Encoding UTF8
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Check -Config $bad | Out-Null
Check '坏配置退出码=2' ($LASTEXITCODE -eq 2) ('exit=' + $LASTEXITCODE)
Remove-Item $bad -Force -ErrorAction SilentlyContinue

if ($script:fail -gt 0) { Write-Host ('' + $script:fail + ' 项失败') -ForegroundColor Red; exit 1 }
Write-Host ' 全部通过' -ForegroundColor Green
exit 0