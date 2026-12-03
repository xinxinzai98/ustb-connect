# 网关分流与校园 IPv6 维护

这批代码包含 A4 目标分流、A4 与 B8 的 IPv6 目标路由、OpenWrt 出口守护及 NAS 维护。校园 Dr.COM 接口和公开回显服务保留原协议。设备地址、MAC、账号指纹、SSH 身份、授权及目标表从各设备的私有配置读取。

## 配置与部署边界

- 设备端由管理员将 `config.sh` 放在 `/usr/libexec/campus-egress/config.sh`。每个命令读取 `/etc/campus-egress/<示例文件名去掉 .example>`。需要例外路径时，可由可信的服务环境设置 `CAMPUS_EGRESS_LIB_DIR` 和 `CAMPUS_EGRESS_CONFIG_DIR`。配置是逐行 `key=value` 数据，要求 root 所有、目录权限 0700、文件权限 0600，拒绝符号链接、未知字段与缺失字段。
- OpenWrt 上，A4 和出口路由器的命令安装到 `/usr/sbin/`，同名 `.init` 放到 `/etc/init.d/` 并移除后缀，以 root 运行。保留 `br-lan`、`eth0.2` 和既有 Mesh 接口的拓扑检查，移植到不同接口布局须单独验收。部署标记使用设备上既有的 `/etc/owner-root/installed`；A4 IPv6 邻居分流单独用 `/etc/a4-campus6/installed`。对应标记应迁入私有配置，原标记文件也应保护为 0600。
- B8 Linux 端将 `b8-campus6` 放在 `/usr/local/sbin/`，由其原 systemd 单元以 root 运行。配置主机名、接口 MAC、源网段、两端 GRE 地址和确切 IPv6 目标。出口路由器放在独立 OpenWrt 端。两端的目标与前缀须对齐，核心侧路由独立管理。
- NAS 上保留 `/usr/local/lib/owner-nas6-link/owner_nas6_link.py` 的调用路径。默认读取 `/usr/local/etc/owner-nas6-link/deployment.json`、独立授权 `policy.json` 和既有状态。两个 NAS shell 入口由 root 运行。部署 JSON 按 [合成示例](examples/nas-deployment.example.json) 配置并保护为 0600。是否允许关联仍由既有的明确授权条件决定。默认示例禁止授权。
- 中央关联继续读取 `/etc/owner-campus6-link/` 的 `devices`、`enabled` 和可选的 `discovery.enabled`。发现 AWK 放在 `/usr/libexec/owner-campus6-discovery.awk`。在配置中明确提供排除的 MAC、地址别名、租约名称前缀和旧 NAS 地址。保留已确认设备、槽位与状态记录用于继续运行。发现模式和默认禁止认证的开关应在现场逐一确认。
- A4 IPv4 使用 `/etc/a4-campus-egress/targets.json`，并允许独立停止。A4 IPv6 和 Mesh 使用对应原目录下的 `targets.txt`，每行一个 IPv6 /128。优先从私有备份迁移原目录、目标表、归属标记和冷却记录；验证前保持服务停止。公开例子仅说明格式，地址和设备均为合成数据。

## 控制与回退

在运维机运行 `python3 control.py validate --targets <私有目标表>`。远端的 `status`、`apply`、`enable`、`disable`、`restore`、`rollback` 还需要 `--ssh-config <私有SSH配置>`，参考 [SSH 配置格式](examples/ssh.example.json)。SSH 配置、私钥和经过独立核实的 known_hosts 均要求为当前用户所有、仅本用户可读。使用固定主机密钥认证。控制器只操作 A4，B8 靠其本地管理入口。

`apply` 保存原目标表，应用或 DNS 同步失败时恢复上一配置并返回失败。使用 `restore --backup <已核实的私有目标表>` 替代旧的固定快照，兼容 `restore-am` 命令名。持久化转运行时的 `rollback` 仍要求先撤除中继源转换和校园 DNS 修正并应用过渡配置，然后使用显式的两条旧目标及 IPv6 回退配置。脚本在验证路由后移除其持久化入口。

B8 的 `remove` 停止受管转发，但保留防循环的目标不可达规则。撤掉并验证外部核心路由后，才使用 `retire` 清理这些保留规则。Mesh 保留对应的 `guard-remove` 独立入口。NAS 路由守护停止时仅删除其带标记的路由；中央关联停止时保留认证冷却和保护状态。现场配置和备份只能在私有目录保留。

## 文件来源

私有清单下的顶层 26 项均复核大小和 SHA-256。历史 README 只用于理解既有部署和回退，公开版文档按通用接口重写。目录下的同名映射如下。

| 原件 | 迁入或替代 |
| --- | --- |
| `a4-campus-egress` | 保留目标路由、SNAT 和 IPv6/DNS 回退，外置 LAN 与中继源 |
| `a4-campus-egress.init` | 保留启动等待、停止与重新加载 |
| `a4-campus6` | 保留按目标的 IPv6 邻居转发及过期路由，外置邻居和部署标记 |
| `a4-campus6.init` | 保留 procd 入口 |
| `b8-campus6` | 保留 Linux GRE、转发规则、停止与 retire，外置设备身份及目标 |
| `b8-campus6.service` | 保留 systemd 入口和路径 |
| `beijing-b8-campus6` | 保留 GRE 对端、专用出入规则及清理，外置地址、标记和目标 |
| `beijing-b8-campus6.init` | 保留出口端 procd 入口 |
| `beijing-lan-nat66` | 保留校园 NAT66 和已授权 NAS 专用源例外，外置前缀与 NAS 地址 |
| `beijing-lan-nat66.init` | 保留 procd 和独立停止清理 |
| `beijing-mv6-lan-guard.sh` | 保留公共校园端点的 LAN 防抢绑规则，外置部署标记 |
| `control.py` | 替换缺失的本机私有 SSH 适配器，保留校验、查看、应用、启停及回退 |
| `nas6-autolink-policy.example.json` | 保留默认禁止关联的合成授权格式 |
| `owner-campus6-devices.example` | 同名，改为文档地址与合成 MAC |
| `owner-campus6-discovery.awk` | 保留桥表、邻居、租约、地址轮换与槽位决策，外置范围和排除 |
| `owner-campus6-link` | 保留中央关联、冷却和有限恢复，外置会话身份、旧 NAS 与排除集 |
| `owner-campus6-link.init` | 保留中央守护入口 |
| `owner-nas-ipv6.sh` | 保留有标记的路由及启停，外置设备和接口身份 |
| `owner-nas6-link.sh` | 保留 NAS 后台入口，启动前先验证私有登记 |
| `owner_nas6_link.py` | 保留白名单、持久冷却、两次恢复上限和缺配置阻断 |
| `pgy-campus6` | 保留 Mesh 两端、目标路由和防循环规则，外置角色、网段和 GRE 参数 |
| `pgy-campus6.init` | 保留 Mesh procd 入口 |
| `rollback-to-runtime.sh` | 保留过渡条件、原防火墙备份和运行时回退，外置旧目标，并在失败时尝试恢复原服务 |
| `test_central6_discovery.py` | 保留 21 项断言，用合成 LAN 表替代现场采集文件 |
| `test_central6_link.py` | 保留 49 项断言，使用合成会话、地址和设备 |
| `test_nas6_autolink.py` | 保留 19 项测试，提供合成登记，既有绑定和回退行为仍受测 |

维护机需要 Python 3 和 OpenSSH。设备需要相应的 iproute2、iptables/ip6tables、jq、curl、flock、awk 及原服务管理器。运行 `python3 -B -m unittest discover -v` 可离线执行既有和迁移测试。原生 OpenWrt、B8 systemd、NAS、链路收敛及实际回退应另行验收。


## 独立复核回执

- 固定主机密钥的 SSH 路径支持中文、空格、引号及字面百分号。使用禁网的 `ssh -G` 验证解析和严格主机校验，未发起连接。
- B8 的必填目标表拒绝空白值。校园全局 IPv6 /64 按地址位核对范围，大写 MAC 在加载时规范化。目录校验要求整数版本 1、字符串站点名和字符串地址。
- A4 控制入口的应用、恢复、启停和独立运行时回退共用控制锁。目录备份与恢复、运行时防火墙替换均使用同目录临时文件和重命名。DNS 文件写入失败会返回错误；停用时若 DNS 同步失败，恢复原配置和停用标记，保留原服务状态。
- 禁网临时目录验证通过 34 个 unittest，包含既有发现 22 项及中央关联 49 项断言。替身覆盖目标校验、锁争用、DNS 文件写入及重启失败、目录恢复和运行时防火墙回退。直接从设备调用的日常服务和热插拔仍使用原运行时锁。真实网关升级、链路和断电恢复尚待设备验收。
