OpenWrt 独立重连入口

需要 root、ip-full、curl、jsonfilter、flock、od 和启用的 procd。脚本只在
配置的 WAN 与 IPv6 /64 范围内工作，认证接口固定为校园 Dr.COM。

部署时将 ustb-login 安装为 /usr/sbin/ustb-login，将 ustb-login.init 安装为
/etc/init.d/ustb-login。两者由 root 所有，权限 0755。将 config.example.json
作为结构参考，在设备上创建 /etc/ustb-login.json，填写管理员核实的 WAN、
四段十六进制前缀（格式 2001:db8:1234:1::/64）、部署标识和账号。另创建
/etc/ustb-login.deployment，内容仅为同一个部署标识。两个文件均须 root
所有且权限为 0600。合成示例默认禁用认证。私有配置和账号只保留在设备。

自检：ustb-login selftest
只读网络检查：ustb-login status（不会提交账号密码）
手动启动：/etc/init.d/ustb-login start
设置开机启动：/etc/init.d/ustb-login enable
停止并取消开机启动：/etc/init.d/ustb-login stop，再执行 disable

启用前应先在目标设备核对只读状态，确认部署范围后才启用 enabled。
修改 WAN、前缀或部署标识前先停止服务，修改后重新执行只读检查。
连续三次异常且经过 300 秒冷却才允许提交。其他账号、IPv4 会话或 IPv6
绑定受保护；DNS 或 TLS 错误按原规则分类。密码经 POST 标准输入传递。
程序不注销会话，也不调整地址及路由。

原安装如使用相同的入口和状态目录，先停止原服务，备份原配置和脚本，
保留 /tmp/owner-ustb-login 中的冷却文件，再替换入口，避免重复实例。
回退时先停止并禁用当前服务，在设备上恢复原脚本及其对应的私有配置，
按原先启用状态决定是否恢复自启。停止与回退后从未提交认证的只读入口复核。

开发机可用 python3 -B tests/selftest.py 执行离线替身测试。它只使用临时目录，
替换 OpenWrt 的权限读取、地址读取、认证状态及 HTTP 请求，不需要路由器。
