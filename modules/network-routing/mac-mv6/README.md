# MacMV6Keeper

MacMV6Keeper 是用户级 IPv6 维护后台。默认运行目录是 `~/Library/Application Support/MacMV6Keeper/`，用户 LaunchAgent 的标识为 `com.hive.mac-mv6-keeper`，在 Aqua 登录会话内每 60 秒调度一次。需要 macOS、`/opt/homebrew/bin/python3` 和系统自带工具。Python 仅使用标准库。

## 配置与已安装设备

已安装的后台可继续使用原目录、LaunchAgent、状态、冷却记录和地址恢复记录。桌面的 [Mac 桥接](../../../src/mac-mv6.cjs) 直接从该目录读取用户所有、私有权限的 JSON，并用 `/opt/homebrew/bin/python3 -I <已安装的 keeper.py> --home <运行目录> <操作>` 调用 `probe`、`pause`、`resume` 或 `address-info`。暂停和恢复会回读 `policy.json`；旧状态或不匹配的固定源地址不会显示为当前成功。仓库目录只保存源码。已有设备可继续运行现有后端，安装器遇到原目录、启动项或用户入口时拒绝覆盖。

新安装需要预先核实的私有登记文件。参考 [合成示例](policy.example.json)，用运行用户 UID、实际接口、授权 IPv6 前缀、IPv4 网段和网关填写 `owner_uid`、`interface`、`prefix`、`lan_prefix`、`gateway4`。用匹配的校园会话 IPv4 和获准身份的 SHA-256 指纹填写 `campus_ipv4`、`uid_hash`。配置留在设备上，权限设为 `0600`。缺少登记文件或字段无效时，维护入口会报错。示例默认暂停，使用文档保留地址和合成指纹。

在目标 Mac 上以普通用户执行 `/opt/homebrew/bin/python3 -I install.py install --policy <私有配置路径>`。该命令注册当前用户 LaunchAgent、复制运行文件，并创建 `~/Applications/校园IPv6维护.command`。它不修改网络。安装验证须另在目标设备安排。

## 保护、停止和恢复

- 自动模式沿用 macOS 选出的源地址。非登记网络仅执行受限的只读公网检测。接口、网段、网关、账号或校园会话变化时保护原绑定。
- 同时核对 IPv6 回显、HTTPS 证书、源地址和 IPv4 出口。连续三次有效失败、且冷却满足时，才使用校方发布的 MV6 关联链接。尝试时间和不确定状态会先落盘。维护不会保存或提交校园密码。
- 用桌面或菜单暂停。恢复仍受现有保护和冷却约束。只读检查写入 `last-probe.json`，保留 `state.json` 中的故障与限次记录。
- 固定地址由桌面启动已安装的 `source_settings.py`，在终端中由用户确认并经系统验证。候选地址须归本机所有且非临时，固定后还须匹配实际默认出站源地址。工具先保存 `original-ipv6.json`，并用 `address-settings.json` 报告结果。改变系统配置的步骤不会提交关联。
- 卸载前先在原网络服务上恢复自动获取，尤其在存在未完成或未确认的固定设置时。然后以原普通用户执行 `/opt/homebrew/bin/python3 -I "$HOME/Library/Application Support/MacMV6Keeper/install.py" uninstall`。卸载确认启动项已退出才移除入口，并把配置、状态和日志移到同级备份目录。

## 来源和离线验证

五份 Python 原件均按私有接收清单复核了大小和 SHA-256。历史 README 用于核对路径、安装与恢复约定，公开说明已去除现场信息。

| 原件 | 迁入处理 |
| --- | --- |
| `install.py` | 保留用户级安装与卸载，支持隔离解释器、检查私有配置并拒绝覆盖 |
| `keeper.py` | 保留状态机和运行接口，补足缺配置及文件所有权反馈 |
| `source_settings.py` | 保留终端确认、原设置回读和回退，复用所有权检查 |
| `test_keeper.py` | 保留原保护与认证状态断言，替换现场地址 |
| `test_source_settings.py` | 保留原命令构造、验证与回退断言，使用合成地址 |

`python3 -B -m unittest discover -v` 运行离线测试。新增用例使用临时安装树和命令替身，核对安装元数据、已有数据保留、桌面调用形式及缺配置保护。真实 LaunchAgent、系统网络与管理员确认需分别进行原生 macOS 验收。
