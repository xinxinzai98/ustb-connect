# BKQL 校园网恢复脚本 v0.5.2

本版按 IPv4 出网情况及校园认证状态自动重登。校园服务器明确返回未登录时，即使通用检测站点仍可访问，也会累计失败并重新登录。IPv6 出网状态不单独触发重登；IPv4 重登时读取所选 WLAN 的本地 IPv6 路由并将可用源地址带入 v6ip。保留目标 Wi-Fi 自动连接、SYSTEM 开机后台运行、外部账号 JSON 导入。

此处记录公开迁移的验证范围。v0.5.2 对明确校园 Offline 的后续确认改为 5 秒，省去此时无意义的公网超时；普通巡检和 300 秒冷却保持原配置。v0.5.1 已修正公网判据：改用带证书验证的 IPv4 HTTPS 请求，NCSI 只作辅助诊断；增加已知校园认证节点的 HTTP 跳转识别。保留认证错误分类、每轮详细日志和只读诊断导出。只有明确账密错误才暂停提交；登录后多次复查校园状态与 IPv4。协议研究依据和现场验证边界见 [AUTH_PROTOCOL.md](AUTH_PROTOCOL.md)。保留 WLAN 编码修复及现有配置、开机、账号导入、停止/恢复功能。

支持 Windows 10/11、系统自带 Windows PowerShell 5.1、curl.exe、netsh 和任务计划程序。安装、更新、导入及控制 SYSTEM 任务需要管理员权限。

路由器使用 [独立 OpenWrt 入口](router/README.txt)。源版本、逐项对照及回退见 [迁移记录](SOURCE-MAP.md)。

## 正常联网时先导出诊断

将源码目录完整复制到拟部署的本机。双击 **BKQL-Diagnostics.cmd** 可导出只读诊断。诊断包可能包含主机、接口、现场网络和运行状态，仅在本机或私下审查。

诊断包包括当前认证、可信 HTTPS 出网、校园 HTTP 跳转、66/82 节点只读状态、WLAN/路由/DNS、旧后台状态和日志、凭据是否可解密、801 错误解释接口的只读检查。账号文件、加密凭据、Cookie、网页全文不会被打包。先核对现网基线，再执行更新；不要求反复断网。

## 安装与升级

1. 先在 Windows 连接学校公共无线网 BKQL，保存 Wi-Fi 密码并勾选自动连接。校园账号不是 Wi-Fi 密码。
2. 完整解压，保留整个 BKQL-Reconnect 文件夹，例如放到 C:\BKQL-Reconnect。停止和恢复入口也在这个文件夹，安装后请保留。
3. 私下准备账号 JSON（结构见 `account.example.json`），或安装时交互输入。实际账号文件留在仓库外。
4. 首次安装：右键 BKQL-Boot-Install.cmd，以管理员身份运行。按提示选择实际 Wi-Fi 接口（通常 WLAN），以及已保存的 BKQL 配置名称。
5. 已安装旧版：右键 BKQL-Boot-Update.cmd，以管理员身份运行，保留原账号及配置，不需要准备 account.json。更新前备份运行文件，复制校验失败时回退。如果还需替换账号，再运行 BKQL-Boot-Import.cmd。

开机任务名 BKQL-Reconnect-Boot，以 SYSTEM 启动，开机延迟约 30 秒后持续检查；无需登录 Windows 桌面，运行时没有窗口。休眠、关机期间不运行。手动停用的任务在更新时仍保持停用。

账号 JSON 只在安装或导入时读取，不修改原文件。运行时使用 %ProgramData%\BKQL-Reconnect\credential.machine 中的本机 DPAPI 加密副本，目录及文件仅允许 SYSTEM 和本机管理员访问。成功导入后可移走明文 account.json 妥善保存；以后改密码需再次运行 Import，不会自动监视原 JSON。

## 手动停止与恢复

- 出问题时双击 **停止自动重登.cmd**，允许 Windows 管理员提示。它会终止本脚本后台，并禁用其开机任务，重启后也保持停止。
- 需要重新运行时，双击 **恢复自动重登.cmd**，允许管理员提示。它会重新启用开机任务并请求启动。
- 两个入口不删除账号、日志和配置，不断开目标 Wi-Fi、不更改网络。停止入口不依赖有效的账号、config.json 或目录 ACL，因此这些配置出错时也可用于停止。
- 入口只控制本脚本的开机任务。若另有自己打开的前台监控窗口，用 Ctrl+C 结束。

管理员命令行也可使用：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\BKQL-Reconnect\BKQL-Boot.ps1" -Action Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\BKQL-Reconnect\BKQL-Boot.ps1" -Action Start
```

配置中的 `Ssid` 必须精确为 `BKQL`，区分大小写且不接受前后空格。`Profile` 可以填写本机已保存的 BKQL 配置名称。

## 自动恢复逻辑

1. Wi-Fi 未连接时，使用 Windows 已保存的目标 Wi-Fi 配置补连，最多每 60 秒一次；连接其他 SSID 时待机。
2. 连接目标 SSID 后，先核对到校园认证服务器 202.204.48.66 的路由确实经过所选 Wi-Fi，避免走其他网卡或 VPN 提交账号。
3. 校园接口明确 Offline 时将 IPv4 记为 NotChecked 并直接进入确认，不再消耗外站超时；否则强制 IPv4 并绑定所选 WLAN 的源地址。先用普通 HTTP HEAD 检查是否明确跳转到已知北科认证节点，再用 https://www.baidu.com/（必要时 https://www.qq.com/）的 HEAD 请求验证公网；必须由 curl 完成正常证书校验，且真实连接的源/目标地址均为 IPv4。通用 NCSI 只用于只读诊断，不参与公网成功判定。
4. 校园明确离线或两个公网 HTTPS 探针均无法验证 IPv4 出网（包括 DNS 解析失败），连续 3 轮后重新提交登录。已知校园认证 HTTP 跳转同样会累计认证失败。校园状态 Unknown 本身不触发重登，也不阻止真正 IPv4 失败后的重登；IPv4 可用但认证未知时记录 CampusStatusUnknown。探测工具异常记录 IPv4ProbeError，证书信任异常记录 IPv4TlsError；校园未明确离线时，不因这些本机工具/信任问题反复提交账号。
5. 所有登录共用默认 300 秒冷却，包括提交失败的情况。登录前再次核对 SSID 和校园路由。直接 POST 登录表单，不先调用注销接口；v6ip 使用所选 WLAN 的路由所选 Preferred 全局 IPv6 地址；只读取本地路由，不等待 IPv6 外站。缺少地址、路由选到其他网卡或查询异常时，仍使用空 v6ip 完成 IPv4 登录。登录日志另外记录 IPv6SourceState 和 IPv6Address。
6. 一次 POST 后分别等待 2、3、5 秒复查。只有 Campus=Online 且 IPv4 可用才记录 Recovered；只收到登录接受响应不算恢复。校园仍离线记录 CampusStillOffline，无法确认认证记录 CampusStatusUnknown，IPv4 仍不通记录 IPv4StillUnavailable。
7. 失败响应中的公开 msga 错误码会送到校园错误解释接口，只记录公开错误码与分类，不记录响应正文。明确账号/密码错误且复查未恢复时持久暂停；核对后重新 Import。普通 result=0、临时拒绝、终端上限、账户限制和重复登录分别处理，不永久归为密码错误。停止、恢复和升级不清除既有冷却或凭据暂停。

正常每轮完成后默认等待 30 秒；ConfirmingCampusOffline 改为等待 5 秒，其余状态沿用配置。三轮明确 Offline 时，首次确认后通常约 10 秒可进入提交阶段；这不含首次发现前的巡检等待，也不绕过 300 秒登录冷却。网络超时会延长实际周期。恢复循环不重启路由器、不启停网卡、不修改 DNS、IPv4、IPv6、路由、防火墙或证书验证。首次开机安装只另外设置目标 Wi-Fi 配置为所有用户可用和自动连接，并备份原设置。

## 日志与检查

简要日志 reconnect.log、详细日志 diagnostics.jsonl、状态、配置及受保护的运行脚本位于 %ProgramData%\BKQL-Reconnect，需要管理员权限查看。

```powershell
Get-ScheduledTask -TaskName "BKQL-Reconnect-Boot" | Select-Object TaskName, State
Get-Item "$env:ProgramData\BKQL-Reconnect\state.json" | Select-Object LastWriteTime
Get-Content "$env:ProgramData\BKQL-Reconnect\reconnect.log" -Tail 30 -Wait
```

Running 只代表任务正在运行；state.json 在每轮完成后更新，含 Version、CheckedAtUtc、Status、IPv4、Campus，保留原有失败计数、冷却及拒绝暂停字段。简要日志包含 IPv4 和 Campus；状态变化立即记录，相同状态每五分钟补一条心跳。详细日志每轮都有记录，含接口主机/端口/状态/耗时/编码、错误类别、源和目标 IP、HTTPS 证书验证和认证跳转主机、失败计数和每次复查；单文件约 10 MiB，保留当前及四份轮转。Ctrl+C 只退出日志查看。

| 日志状态 | 含义 |
|---|---|
| Online; IPv4=Online; Campus=Online | IPv4 与校园认证均可用 |
| ConfirmingIPv4Failure | 正在累计 IPv4 连续失败次数 |
| ConfirmingCampusOffline | 正在累计校园明确未登录的次数 |
| CampusOffline | 只读检查确认校园未登录 |
| LoginAttempt | 已进入登录提交步骤，记录尝试时间 |
| Recovered; IPv4=Online; Campus=Online | 提交后复查认证与 IPv4 均可用 |
| IPv4StillUnavailable | 提交后 IPv4 仍未恢复 |
| CampusStillOffline / CampusStatusUnknown | 提交后校园仍离线 / 尚无法确认校园认证恢复 |
| LoginCooldown | 距上次提交尚未达到冷却时间 |
| LoginRejected / LoginBlocked | 明确账密错误 / 凭据暂停 |
| LoginRetryableRejected / LoginDeviceLimit / LoginAccountRestricted / LoginRateLimited | 未知或临时拒绝 / 终端上限 / 账户限制 / 频率限制，按冷却重试 |
| LoginAlreadyOnline | 登录返回重复在线，但复查尚未全部通过 |
| LoginUnavailable / LoginProtocolChanged | 登录接口访问失败 / 响应无法识别 |
| IPv4ProbeError / IPv4TlsError | 本机探测工具异常 / HTTPS 证书验证失败 |
| CaptivePortal / CaptivePortalStillPresent | 普通 HTTP 明确跳转到已知北科认证节点 / 提交后仍有跳转 |
| OtherWifi / WrongRoute | 当前不是目标 Wi-Fi / 校园路由不走所选接口，未提交账号 |
| CycleError | 本机运行错误，运行只读 Check 查看具体错误 |

只读检查不连接 Wi-Fi、不提交校园账号：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\BKQL-Reconnect\BKQL-Boot.ps1" -Action Check
```

config.json 中 IntervalSeconds 默认 30（15–300），FailureThreshold 默认 3（2–10），LoginCooldownSeconds 默认 300（120–1800）。旧版 IPv6 参数可保留但不参与后台监控。修改配置下一轮生效。

## 移除与原登录版

BKQL-Boot-Remove.cmd 以管理员运行会停止并移除开机任务，保留账号、日志和目标 Wi-Fi 自动连接。要恢复安装前的 Wi-Fi 范围和连接方式，首次安装用户可运行 BKQL-Boot.ps1 -Action Uninstall -RestoreWifi。

原 BKQL.cmd 菜单仍保留，使用同一 IPv4 与校园认证检查策略；它的自启是在用户登录 Windows 后才运行，和 SYSTEM 开机版不能同时启动。原版凭据在 %LOCALAPPDATA%\BKQL-Reconnect，开机版在 %ProgramData%\BKQL-Reconnect。

## 验证边界与来源

tests\selftest-auth.ps1 覆盖错误分类、中文编码、诊断记录和导出隐私；tests\selftest.ps1 覆盖检测站点可达但校园已注销的回归场景、认证状态解析、恢复复测、诊断快照、IPv4 恢复、冷却、拒绝暂停、本地 IPv6 可用时在既有 POST 中绑定、缺失时 IPv4 不受影响，以及仅明确校园 Offline 使用快速确认；tests\selftest-boot.ps1 覆盖导入、升级和停止/恢复。tests\selftest-ipv6.ps1 保留底层地址族及旧配置兼容检查，后台不调用其中的 IPv6 探测路径。

机器 DPAPI、ACL、WLAN 及任务计划程序的本地测试使用替身。原生 Windows 安装、校园认证和断网恢复请以独立现场验收记录为准。

校园登录使用固定 HTTP 接口，账号密码在 POST 正文中传输，不放进 URL、命令行或日志；HTTP 本身不提供传输加密。本程序不记录账号、密码、Cookie 或认证响应全文。

- [北科官方接入说明](https://info.ustb.edu.cn/xxfw/wlfw/xywjr/index.htm)
- [USTBLogin POST 参考](https://github.com/maning00/USTBLogin/blob/main/auto_login.sh)
- [Microsoft netsh wlan](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/netsh-wlan)
- [Microsoft 任务计划程序](https://learn.microsoft.com/en-us/powershell/module/scheduledtasks/)
- [curl 命令行文档](https://curl.se/docs/manpage.html)

POST 协议仍以当前校园现网实际返回为准。脚本不会自动回退到在 URL 中传输密码的登录方式。
