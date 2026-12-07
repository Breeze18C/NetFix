# NetFix · 本地网络一键体检与修复

一个 Windows 上开箱即用的**本地**网络排查工具：检查你机器上那些「自己把网弄坏」的问题，
能安全修的自动修，修不了的给出**可以直接复制执行**的下一步命令。

- 纯 PowerShell 5.1 编写，**无需安装、无需管理员、无任何第三方依赖**
- 不提供、也不需要任何代理/翻墙能力；没代理也能正常工作
- 只通过公开命令读取系统状态，所有修改都会先备份、可还原

> Windows 10 / 11 · PowerShell 5.1 及以上 · 中文输出

![NetFix 体检输出](docs/check.png)

<sub>真实运行 `netfix.ps1 -Check` 的输出（本机 IP / DNS 已隐去）。绿 `[ OK ]` 是正常，红 `[异常]` 附一条可直接复制执行的命令。</sub>

## 快速开始

```powershell
# 双击也行：
#   一键体检.cmd   只看不改
#   一键修复.cmd   体检 + 把能安全修的修掉
#   NetFix 守护-开关.cmd   双击开启/再双击关闭后台守护

powershell -NoProfile -ExecutionPolicy Bypass -File .\netfix.ps1 -Check   # 体检
powershell -NoProfile -ExecutionPolicy Bypass -File .\netfix.ps1           # 修复
powershell -NoProfile -ExecutionPolicy Bypass -File .\netfix.ps1 -Restore  # 还原上次的改动
powershell -NoProfile -ExecutionPolicy Bypass -File .\netfix.ps1 -Json     # JSON（给脚本/监控用）
```

输出长这样：

```
 [ OK ]  系统代理       关（直连）
 [已修]  系统代理       指向 127.0.0.1:9 但没人监听，已关掉（改回直连）
 [注意]  hosts         有 1 行把域名指向本机/黑洞：127.0.0.1 example.com
        ↳ 编辑 C:\Windows\System32\drivers\etc\hosts 注释掉可疑行
```

## 守护模式（后台常驻，一键开关）

前面那些检查，可以让它自己定期跑：

```
NetFix 守护-开关.cmd    ← 双击开，再双击关
NetFix 守护-状态.cmd    ← 看是否在跑、最近做了什么（含开机自启状态）
NetFix 开机自启-开关.cmd  ← 开/关「登录后自动启动守护」，默认是关的
```

或者命令行：

```powershell
.\netfix-daemon.ps1 -Start              # 启动，默认每 60 秒一轮
.\netfix-daemon.ps1 -Start -IntervalSec 120
.\netfix-daemon.ps1 -Toggle             # 开着就关，关着就开
.\netfix-daemon.ps1 -Status             # 看状态 + 最近 12 行日志
.\netfix-daemon.ps1 -Stop
.\netfix-daemon.ps1 -ToggleAutostart   # 开/关开机自启（默认关）
.\netfix-daemon.ps1 -AutostartStatus   # 只看开机自启状态
```

每轮做两件事：

1. 跑一遍完整修复（等同于手动执行 `netfix.ps1`），该修的修、该报的报；
2. **代理线路自愈**：如果系统代理开着、端口也在监听，但经它上不了网，就找到本地代理软件的 API（Clash 系：Clash / Clash Verge / mihomo），换一个能用的节点再复测。换完仍然不通，就把失败写进日志，不会乱动别的。

日志在 `%LOCALAPPDATA%\NetFix\daemon.log`，只在**出事**时写一行，正常时不刷屏。
它只处理带本地 API 的代理软件；没有任何代理软件时，「自愈」这一步会自动跳过，其余检查照常。
不想让它碰代理节点，就加 `-NoProxyHeal`。

## 检查什么


| # | 检查项 | 触发的问题 | 它会做什么 |
|---|---|---|---|
| 1 | 网络链路 | 没有默认路由、网卡未启用、网关不可达 | 只报告 |
| 2 | 系统代理 | 代理开着却指向没人监听的端口（**10061 的元凶**） | 自动关闭并备份原值 |
| 3 | 代理环境变量 | `HTTP_PROXY` 等残留指向死端口 | 报告 + 清理命令 |
| 4 | WinHTTP | 另一套代理设置残留 | 报告 + 重置命令 |
| 5 | DNS 解析 | 解析失败、超时、被劫持到 `0.0.0.0`/`127.x` | 报告 + 换 DNS 命令 |
| 6 | DNS 服务器 | 没配 DNS，或只剩代理软件的 TUN 地址 | 报告 |
| 7 | hosts | 域名被写死到本机/黑洞 | 报告 + 文件位置 |
| 8 | 系统时间 | 偏差 > 5 分钟（会让 TLS 握手失败） | 报告 + 同步位置 |
| 9 | 本地服务 | 你自己关心端口没在监听 | 可按配置自动启动 |
| 10 | 接口连通 | 你配置的 URL 返回码不符合预期 | 报告，支持"必须走代理" |

## 配置（可选）

默认读脚本同目录的 `netfix.config.json`（没有就用内置默认）。也可 `-Config D:\my.json`：

```json
{
  "endpoints": [
    { "name": "公司内网", "url": "https://intranet.example.com/health",
      "expect": [200], "required": true, "viaProxy": false }
  ],
  "dnsNames": ["www.baidu.com", "github.com"],
  "dnsExpect": { "www.baidu.com": "^1\\.|^36\\.|^39\\.|^61\\.|^110\\." },
  "services": [
    { "name": "本地开发服务器", "host": "127.0.0.1", "port": 8080,
      "start": "C:\\tools\\server.bat", "required": false }
  ],
  "timeCheck": true,
  "timeoutSec": 10
}
```

字段说明：

| 字段 | 含义 |
|---|---|
| `endpoints[].expect` | 认为正常的 HTTP 状态码（如 `[200,204]`；`401` 也可算"通"） |
| `endpoints[].required` | `false` 时不通只算"注意"，`true` 算"异常" |
| `endpoints[].viaProxy` | `true` = 必须经系统代理访问，否则直连测 |
| `dnsExpect` | 域名 → 期望 IP 的正则；不符则提示"疑似污染" |
| `services[].start` | 端口不通时自动启动的可执行文件（仅修复模式） |
| `services[].required` | 同上，区分"注意/异常" |
| `timeCheck` | `false` 跳过时间检查 |

## 它改什么、不改什么

**会改**（改前备份到 `%LOCALAPPDATA%\NetFix\state.json`，`-Restore` 可还原）：
- `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` 的 `ProxyEnable` / `ProxyServer`
- 启动配置里写了 `start` 的本地服务

**不会改**：DNS、hosts、防火墙、路由、其他程序的设置、其他进程。
这些要么需要管理员，要么应由你自己决定，工具只给命令。

## 退出码

| 码 | 含义 |
|---|---|
| `0` | 没有未解决的问题（可能有"注意"项） |
| `1` | 有"异常"项未解决 |
| `2` | 配置读取/解析失败 |

## 日志

`%LOCALAPPDATA%\NetFix\netfix.log`，每行带时间与阶段（`stage dns @1.2s`），排查卡在哪一步很方便。

## 常见问题

**浏览器能上网，但某个程序报「由于目标计算机积极拒绝，无法连接 (10061)」？**
多半是系统代理指向了一个已经退出的代理软件端口。直接跑一次 `一键修复.cmd`。

**只有个别网站打不开？**
先看 `DNS 解析` 和 `接口连通` 两项；再在浏览器里打开同一地址确认。

**开了代理还是全挂？**
本工具刻意不接管代理链路。请先用你自己的代理软件确认它能正常工作，再回来跑体检。

**想开机自动跑？**
```powershell
.\install-task.ps1              # 注册「登录时 + 每 5 分钟」静默体检；没有调度权限时自动退回登录启动项
.\install-task.ps1 -Uninstall   # 卸载
```

## 贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。欢迎提 issue 提供新的故障特征；新增检查项请保持"只读优先、改动可还原"。

## 许可

[MIT](LICENSE)。可自由用于个人、公司或公益项目，保留版权声明即可。

---

### English

NetFix is a dependency-free PowerShell 5.1 tool for Windows that diagnoses common *local* network
misconfigurations (dead system proxy, stale proxy env vars, WinHTTP leftovers, DNS failures, hosts
poisoning, clock skew, local services, endpoint reachability) and safely repairs the ones it can.
It requires no administrator rights, changes nothing outside the per-user proxy settings it backs up,
and does not provide any proxy/VPN functionality. `-Check` is read-only; `-Json` gives machine-readable
output. MIT licensed.
