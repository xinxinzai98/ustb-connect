# 来源与版本

Windows 当前入口是 v0.5.2。私有接收清单中的 v0.5.2 候选目录提供 18 项，旧版目录提供 6 个实际内容不同的 v0.5.1 文件，另有顶层 Router 子目录的 3 项。迁移前逐项按清单原相对路径比对文件大小和 SHA-256，27 项全部匹配。原始文件与清单由维护者私下保管，公开提交从清理后的内容起步。

[历史提交 `2b48d7c`](https://github.com/xinxinzai98/ustb-connect/commit/2b48d7c8c09abe8490aefafa237633c52abc1b7b) 保存清理后的 v0.5.1 六文件快照。按该提交取出 `modules/reconnect-cli/` 即可查看或导出这六项。它只代表收到的历史源码和测试，完整旧版部署包应以对应的原始备份为准。

## Windows 文件对照

| 文件 | v0.5.1 快照 | v0.5.2 当前入口 |
| --- | --- | --- |
| `AUTH_PROTOCOL.md` | 旧版按 IPv4 判断恢复，POST 中 IPv6 源地址留空 | 采用新版的提交时 IPv6 源地址说明。两版均去除现场报告和设备信息 |
| `BKQL-Boot.ps1` | 旧后台安装、导入、升级和恢复脚本 | 保留新版后台实现与更新提示。两版只将站点名称改成通用提示 |
| `BKQL-Reconnect.ps1` | 旧版认证和 IPv4 恢复循环 | 使用新版的明确离线短轮询、提交时 IPv6 源地址选择和诊断字段。两版都将现场 SSID 改为本机明确配置，继续精确匹配 SSID 及校验校园路由 |
| `README.md` | 旧版使用说明 | 新版使用说明，两版均清除现场部署描述和诊断记录 |
| `tests/selftest-auth.ps1` | 旧版诊断版本断言 | 新版诊断版本断言。两版都将观测地址和 SSID 换为合成数据 |
| `tests/selftest.ps1` | 旧版状态机回归 | 新版增加明确离线时跳过公网探针及 IPv6 源地址选择等原有断言，并补充外部 SSID 验证 |
| `BKQL.cmd` | 未收到 | 原菜单入口 |
| `BKQL-Boot-Install.cmd` | 未收到 | 原开机安装入口 |
| `BKQL-Boot-Import.cmd` | 未收到 | 原凭据导入入口 |
| `BKQL-Boot-Update.cmd` | 未收到 | 原后台更新入口 |
| `BKQL-Boot-Remove.cmd` | 未收到 | 原后台移除入口 |
| `BKQL-Diagnostics.cmd` | 未收到 | 原只读诊断入口 |
| `停止自动重登.cmd` | 未收到 | 原停止和禁用自启入口 |
| `恢复自动重登.cmd` | 未收到 | 原恢复和启用自启入口 |
| `account.example.json` | 未收到 | 保留占位格式 |
| `config.example.json` | 未收到 | 以合成 WLAN 名称替换现场值 |
| `tests/selftest-boot.ps1` | 未收到 | 原安装、升级、回退和停止断言，使用合成 SSID |
| `tests/selftest-ipv6.ps1` | 未收到 | 原 IPv6 地址族及源地址断言，使用合成 SSID，并验证只接受有效的本机目标 SSID |

Windows 升级仍走 `BKQL-Boot-Update.cmd`，保留本机配置、凭据、冷却和暂停状态。失败时既有事务恢复原后台脚本与任务状态。需要人工回退时，先停止当前任务，再使用完整旧版备份；恢复原 Wi-Fi 设置可使用原移除流程的 `-RestoreWifi` 参数。

## Router 文件对照

| 私有输入 | 当前文件和清理 |
| --- | --- |
| `router/ustb-login` | 同名入口。固定设备标识替换为 root 保护的外部部署标记，并从同样受保护的配置读取 WAN 和 IPv6 范围。保留会话保护、三次确认、300 秒冷却及服务锁 |
| `router/ustb-login.init` | 同名 procd 入口，保持原启动及停止参数 |
| `router/README.txt` | 同名部署与回退说明，仅保留通用路径和操作约定 |

Router 可独立部署，见 [Router 说明](router/README.txt)。其合成配置默认禁用认证。Windows 诊断 ZIP 和两平台的现场配置、凭据、地址与运行记录均由维护者私下保管。

## 本次验证

- Linux 云端使用校验过官方 SHA-256 的 PowerShell 7.4.13，并在禁用 IPv4/IPv6 socket 的进程中运行自测。v0.5.1 两套通过 185 项断言。v0.5.2 四套通过 344 项断言，其中 338 项来自原自测，6 项覆盖外部 SSID。
- Router 的启动脚本和 procd 入口通过 `sh -n`，另用本地替身覆盖部署范围、只读状态、绑定保护、连续失败与冷却。原生 OpenWrt procd 安装、原生 Windows PowerShell 5.1、DPAPI、系统 ACL、计划任务和真实断网恢复仍需目标环境验证。
