# 贡献指南

欢迎 issue / PR。最有价值的是**新的故障特征**：一个现象 + 复现方式 + 你当时是怎么判断的。

## 原则

1. **只读优先**：默认检查不得修改系统；确需修复时必须先备份、能还原。
2. **不越权**：不改 DNS / hosts / 防火墙 / 路由 —— 需要管理员的一律只给命令。
3. **无依赖**：只允许 Windows 自带组件与 PowerShell 5.1 内置能力（curl.exe 随 Win10 1803+ 自带）。
4. **不接管代理**：本工具不安装、不启动、不切换任何代理内核。

## 代码约定

- PowerShell 5.1 语法（不要用 `??`、`?.`、`-Parallel` 等 7+ 特性）
- 文件保存为 **UTF-8 with BOM**（否则 PS 5.1 会把中文读成乱码导致解析失败）
- 新增检查项：写一个 `Test-Xxx` 函数，用 `Add-Step 标题 级别 正文 [建议]` 汇报，级别取 `OK/FIX/WARN/ERR/SKIP`
- 不要用 `Get-NetTCPConnection` 做端口探测（部分机器上极慢），用 `Test-Tcp`（TcpClient + 超时）

## 提交前自检

```powershell
# 1. 语法
$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile("$PWD\netfix.ps1",[ref]$null,[ref]$e); $e.Count

# 2. 冒烟
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\smoke.ps1

# 3. 手动确认两条路径
powershell -NoProfile -ExecutionPolicy Bypass -File .\netfix.ps1 -Check
#  把系统代理手动指向 127.0.0.1:9，再跑修复，应显示 [已修]
#  然后 -Restore 应能还原
```

## 提 issue 时请带

- Windows 版本、`$PSVersionTable.PSVersion`
- `netfix.ps1 -Json` 的完整输出（会自动脱敏？不会，请自己删掉内网地址/域名）
- 你期望的结果与实际结果