# 北科校园认证规律与本版判断依据

适用范围：独立 Windows 重连工具的公开协议说明。

## 可以查证的认证规律

| 证据 | 对脚本的影响 |
|---|---|
| 北科官方区分有线注销与校园无线无感认证；本机配置的 SSID 及无线连接仅描述接入层，其校园认证行为还取决于上联方式 | 不能只根据“电脑通过 Wi-Fi 连接目标 SSID”推断校园认证方式 |
| 官方常见问题提到账号绑定、随机 MAC、账户状态与同时在线终端限制 | 不将所有拒绝归为密码错误，也不自动注销其他设备或解绑 |
| 北科 Windows 客户端使用 /drcom/chkstatus，result=1 且 uid 非空作为认证在线条件 | 校园认证是独立于通用公网探针的判断依据 |
| 另一个北科客户端在失败响应中读取 msga，再向 801 端口的错误解释接口查询原因；其响应模型另有数字 msg | 保留公开错误码，按错误解释分类，而非 result=0 就永久停用 |
| 客户端在登录后重新读取认证状态并检查公网 | 接口接受登录并不等于恢复，需要复查认证与 IPv4 |
| 北科客户端存在 GB2312 响应解码及短 JSONP callback 的实现 | 处理 GBK/UTF-8，使用短回调名；状态请求禁止缓存 |

以下来源用于说明公开协议和判断逻辑。现场诊断及部署记录由原维护者私下保留。

## 实际使用的接口

- GET http://202.204.48.66/drcom/chkstatus：只读认证状态，短 callback、四位 v、禁止缓存。
- POST http://202.204.48.66/drcom/login：账号和密码仅放表单正文。v0.5.2 提交时读取本地路由所选的可用 IPv6 源地址，找不到时保持 v6ip 为空。
- GET http://202.204.48.66:801/eportal/portal/err_code/loadErrorPrompt：只发送经检查的公开 msga 错误码，读取错误解释。
- GET http://202.204.48.66/：仅用于诊断，提取有无 uid、登录表单和 DrCOM 标记，不保存网页全文、不执行网页代码、不据此单独宣布恢复。
- 脚本不调用 /F.htm 或任何注销、解绑接口。

## 恢复与重试

1. 校园明确 Offline、普通 HTTP 新鲜跳转到已知北科认证节点，或公网 IPv4 HTTPS 探测失败，按原配置累计连续失败；默认三轮。
2. Campus=Unknown 且 IPv4 可用时记录 CampusStatusUnknown，不假称认证成功、不单因未知状态提交密码。证书验证错误单列，不作为反复重登的理由。
3. 登录前复查所配置的 SSID 和校园路由。一次只发送一个 POST，沿用默认 300 秒冷却。
4. 提交后分别等待 2、3、5 秒复查，给认证状态生效的时间。只有 Campus=Online 且 IPv4 可用才记录 Recovered。
5. 明确账密错误才保留凭据暂停；临时拒绝、终端上限、账户限制、重复登录、未知失败分别记录，按冷却处理。重复登录若复查已正常，视为恢复。
6. 不自动修改随机 MAC、路由器、DNS、网卡、账户绑定或证书设置；IPv6 出网失败不独立触发后台重登；已有 IPv4 登录携带所选 WLAN 的可用 Preferred 全局 IPv6 源地址。

## 日志与诊断

- reconnect.log：状态变化、实际提交和每五分钟正常心跳。
- diagnostics.jsonl：每轮完整结构化记录，包括版本、进程、SSID、所选 IPv4 路由、策略、失败计数、认证结果、各 HTTP 状态/耗时/编码/正文长度、执行过的探针及其 curl 退出码/HTTP 状态/源与目标 IP、TLS 验证与校园跳转主机、错误类别、每次登录复查。
- 未执行的备用探针不会被伪造为成功。日志不含密码、Cookie、账号全文、请求正文或认证响应全文。
- 详细日志单文件约 10 MiB，保留当前文件和四份轮转；简要日志保留当前与一份轮转。
- state.json 每轮原子替换，含版本、完成时间、最新判断；用于判断后台是否持续工作。
- BKQL-Diagnostics.cmd 可在正常联网时运行。它只读当前状态、检查本机凭据能否解密、查询公开错误码的解释、对照 82 节点状态，将报告和日志白名单打包到桌面，不提交登录、不注销、不停止现有后台、不修改 state.json。

## 验证范围

本地已对合成 DrCOM HTTP 服务器实际发送 GET/POST，验证状态从离线延迟变在线、GBK 错误解释、未知拒绝、重复在线、冷却及凭据暂停。服务端检查没有注销请求、没有含密码的 GET 请求。另有实际回环 IPv4/IPv6 传输检查；生产触发条件仍以 IPv4 与认证状态为准，候选 v0.5.2 只在实际登录时读取本地 IPv6 路由并带入表单。

Windows 本机接口、DPAPI、ACL、任务计划程序的自动检查使用替身。原生验收与现场诊断不随源码发布。

## 原始来源

- [北科官方校园网接入说明](https://info.ustb.edu.cn/xxfw/wlfw/xywjr/index.htm)
- [北科官方校园网常见问题](https://info.ustb.edu.cn/xxfw/wlfw/xywcjwt/index.htm)
- [CampusNetAutoLogin 的认证状态、登录及复查实现](https://github.com/shanpengshi/CampusNetAutoLogin/blob/d73b4ce765d29da93ad7199959c5208cb8ff941a/campusnet_autologin.py)
- [USTB-Login 的 msga 与错误解释接口实现](https://github.com/gehongyan/USTB-Login/blob/eadc19ae2aaee72cecd9c17c00a00319373784db/src/USTB.Login.FromConsole/Modules/UserAccountModule.cs)
- [USTB-Login 失败响应模型](https://github.com/gehongyan/USTB-Login/blob/eadc19ae2aaee72cecd9c17c00a00319373784db/src/USTB.Login.FromConsole/Entities/UserLoginErrorResponse.cs)
- [USTBLogin 的 POST 参考实现](https://github.com/maning00/USTBLogin/blob/main/auto_login.sh)
- [ustb-cli 对旧版页面 uid 的只读解析](https://github.com/Jason23347/ustb-cli/blob/8872525346b5f3f3203a16d0401b86f559f3b7b4/modules/account.sh)

- [Microsoft 对 NCSI 机制与探针的说明](https://learn.microsoft.com/en-us/windows-server/networking/ncsi/ncsi-frequently-asked-questions)
