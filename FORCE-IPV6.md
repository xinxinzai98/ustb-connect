# 强制 IPv6 外部配置

桌面端默认关闭强制 IPv6。无配置时，Mac 和 Windows 仍显示入口与配置提示，点击“重新读取配置”只校验文件。只有用户确认启动，才检查原生 IPv6 路由、启动已配置的 SSH 转发及申请管理员授权。隔离预览不提供真实启动入口。

## 配置与迁移

在 Electron 用户数据目录下创建 `force-ipv6/`，用 [示例](examples/force-ipv6.example.json) 的结构创建 `config.json`。它与强制 IPv6 的私钥都留在用户数据目录。示例中的文档地址、用户名和合成公钥只用于说明格式。已有现场安装按下表手工迁移，保留自己已核实的配置与恢复记录。

| 字段 | 内容 |
| --- | --- |
| `version` | 配置格式版本 `1` |
| `exits.dualStack` | 双栈 SSH 出口，Mac 和 Windows 均支持 |
| `exits.connect` | 可选的 IPv4 CONNECT 出口，仅 Mac 支持 |
| `host`、`sshPort`、`username` | 从现有受信 SSH 配置迁入 IPv6 字面地址、端口和用户名 |
| `identityFile`、`hostKey` | 把现有私钥放在同一目录，只在字段中填写文件名。以可信渠道核实并录入完整的 `ssh-ed25519` 主机公钥，不含主机名前缀或注释 |
| `expected4`、`expected6` | 双栈出口的公网回显地址。CONNECT 可省略 `expected4`，此时以启用 TUN 前验证的实际 IPv4 出口为本次会话基准 |
| `remotePort` | CONNECT 服务在 SSH 主机上的回环端口。需要该服务时，从该主机以 `python3 service/ipv4-connect.py --port <端口>` 启动，由当地管理员管理 |
| `resolver` | 出口使用的 IPv4 DoH 服务地址，服务须有与该地址匹配的有效证书 |
| `routeProbe4`、`routeProbe6` | Windows 验证两个地址族都走虚拟网卡所用的目标地址，应选择不在直连规则中的目标 |
| `direct.domains`、`direct.suffixes`、`direct.cidrs` | 将现有现场资源按精确域名、域名后缀和 CIDR 迁入。单 IP 用 `/32` 或 `/128`。既有专用 DNS、代理管理端、MV6 自定义探测与现场网段需要直连时也放在这里 |

Mac 要求配置目录由当前用户拥有、权限为 `0700`，配置和密钥为 `0600`。Windows 要求目录与文件只授权当前用户、Administrators 或 SYSTEM。两平台均拒绝符号链接路径。Windows 可在配置主机公钥及私钥文件名后，从界面生成或复制用户 SSH 公钥，再由管理员通过既有流程授权。Mac 从外部读取原私钥，使用已验证签名的 Clash Verge 内核。两平台固定主机密钥，SSH 校验失败时不会启用 TUN。

内置直连规则覆盖校园协议目的地、本地网段及当前 SSH 传输地址。外部直连规则排在出口之前，域名规则使用系统 DNS。Mac 的 IPv4 CONNECT 模式只将 IPv4 连接交给出口；需经出口的 IPv6 连接被拒绝。

## 停止与构建

使用“关闭强制 IPv6”停止当前或正在启动的出口。Mac 由授权进程恢复仍由本应用持有的代理设置，再关闭 TUN。Windows 由提升权限的监督进程关闭自己的 TUN 进程并清理配置副本。退出桌面应用时释放运行租约；尚未确认清理完成时会显示等待退出。IPv6 维护页面的“停止全部监测”用于维护和重连，强制 IPv6 有独立停止入口。

Windows x64 先执行 `npm run prepare:windows-relay`，再执行 `npm run package -- --win --x64`。转发组件先校验 ZIP 和解压后二进制散列，运行时再次校验。macOS 使用根目录的 `npm run package -- --mac --arm64`，直接从当前源码完整构建，替代旧 ZIP 本机修补脚本。打包只包含公开文档和合成示例。

Mihomo 归档的官方下载链接失败或返回内容未通过校验时，准备脚本会重试同版本的官方 GitHub Release Asset API。也可使用 `npm run prepare:windows-relay -- <mihomo.zip路径> <wintun.zip路径>` 提供已有官方归档。两种方式都必须通过同一组固定的归档及二进制 SHA-256 校验。
