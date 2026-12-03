# 统一项目开发

桌面工程保留在仓库根目录。统一开发使用 `dev/unified-project`。公开的 `v1.0.0` 标签记录既有发布基线。以下目录约定在对应源码迁入时生效。

| 方向 | 当前源码与归属 | 模块入口与部署约定 |
| --- | --- | --- |
| 跨平台桌面端 | 根目录 Electron 工程，`src/main.cjs` 是界面入口，`renderer/` 是渲染层，`src/headless.cjs` 与 `service/` 属于桌面系统后台 | 保留根目录构建和 Windows x64、macOS Apple silicon 的平台安装流程 |
| 可选网络分流及 IPv6 后台 | 包含 [MacMV6Keeper 用户级后台](modules/network-routing/mac-mv6/README.md) 和 [网关分流与 IPv6 维护](modules/network-routing/gateway/README.md) | 在 `modules/network-routing/` 下维护各平台的独立部署说明 |
| 无桌面界面的兼容重连工具 | [独立 Windows v0.5.2 和 OpenWrt 重连模块](modules/reconnect-cli/README.md) | `modules/reconnect-cli/` 提供命令入口及独立安装、更新和卸载说明 |

每个独立模块随可审阅源码提交依赖、支持的平台、配置字段及脱敏示例、测试命令和部署说明。两个模块均可单独构建、安装、停止和卸载，无需桌面端或彼此。确需共用逻辑时，先说明接口、配置和状态的所有权。明确各自的凭据、状态和服务标识，以及与已有桌面后台同时运行时的处理方式。

## 开发阶段与首个功能（计划）

1. 先对齐桌面端与系统后台版本，在 Windows 和 macOS 分别核对版本一致时可连接、版本不匹配时提示更新。审查拟公开的非保密改动，按下文 Git 纳入边界检查暂存内容。
2. 分两批迁入可选网络分流及 IPv6 后台、无桌面兼容重连工具。各批独立审查、部署和验收。四条验收线分别记录 Windows、macOS、网关、无桌面设备的结果和未执行项。

运行日志页的「连接诊断」提供独立只读检查，复用现有后台状态和只读检查，用独立结果呈现后台状态、普通公网连通性和指定资源可达性。验收使用隔离环境和合成目标，确认诊断期间没有认证提交、网络配置变更或服务状态变更。

| 场景 | 预期结果与验收 |
| --- | --- |
| 后台不可用 | 模拟连接失败，确认界面提示后台不可用，并把依赖后台的结果标为待确认。历史快照另行标注采集时间。 |
| 普通公网可达，指定资源失败 | 模拟公网探测成功与指定资源探测失败，确认界面分别显示两个结果，保留失败所属目标，不触发重连。 |
| 已有旧任务冲突 | 模拟检测到已有旧任务，确认界面提示冲突并指引人工处理，旧任务、凭据和服务状态保持原样。 |

当前基线已通过现有 Node 测试及离线 Chromium 渲染检查。后者使用 IPC 桩验证预览中的后台连接入口隐藏、模拟状态、窗口布局和页面异常检查。桌面与系统后台源码已对齐到 `1.1.0-beta.4`。兼容重连与独立网关分流源码已迁入，连接诊断已通过本机回环和隔离 Chromium 验证。诊断目前使用 IPv4，固定 ACS 入口仅验证访问响应，Windows 旧任务查询限于 `BKQL-Reconnect-Boot`。完整 Electron 流程及四条目标环境验收待执行。

## 桌面开发入口

用 Node.js 22.12 或更新版本，在仓库根目录执行 `npm ci` 安装锁定依赖。现有检查与构建入口如下。

| 入口 | 用途 |
| --- | --- |
| `npm test` | 执行 `node --test tests/*.test.cjs`。可设置 `USTB_TEST_POWERSHELL` 执行使用桩函数的 PowerShell 查询测试 |
| `npm run preview` | 启动隔离 Electron 界面。另有 Playwright 页面检查脚本 `scripts/ui-check.js`，需由测试驱动传入预览页面 |
| `npm run icons` | 在需要更新应用图标时重新生成图标 |
| `npm run prepare:windows-relay` | 获取并校验固定版本的 Windows x64 转发组件，存放于 Git 忽略的目录 |
| `npm run package -- --win --x64` | 准备转发组件后，通过 electron-builder 生成 NSIS 安装器和 ZIP |
| `npm run package -- --mac --arm64` | 在 macOS 上生成 Apple silicon ZIP。打包前用 Apple Command Line Tools 编译 CoreWLAN 助手，打包后校验最终 ZIP 签名 |
| `node scripts/verify-release.cjs` | 在 macOS 上核对已生成的两平台构建及源码哈希、架构和图标，并运行现有单元测试 |

打包命令使用 `--publish never`，默认输出目录由 `package.json` 指定，当前为仓库外的 `../outputs/USTB-Connect-v1.1.0-beta.4`。

## 验收

- 桌面 Windows x64 在 Windows 上单独验收 NSIS 安装、SYSTEM 后台、系统凭据、无线关联、校园认证、开机和独立停止入口。
- 桌面 macOS Apple silicon 在 Mac 上单独验收下载后经访达首次打开、LaunchDaemon、系统钥匙串、无线权限、菜单栏状态、校园认证、开机和停止行为。按 [TESTING.md](TESTING.md) 记录两平台的原生验收结果和未执行项。
- 网络分流及 IPv6 后台迁入后，在隔离网关环境验证独立启停、分流命中与默认路径、IPv4 与 IPv6 连通性、失败恢复和卸载后的路由恢复。
- 兼容重连工具在无桌面设备上验证独立安装、启动、断线恢复、重试冷却、停止和卸载。用模拟认证验证失败及重试路径，确认停止后无后续自动认证。

## Git 纳入边界

提交源码、锁文件、构建脚本、文档和只含合成数据的测试样例。仓库之外保管安装包及构建产物、真实账号和凭据、现场地址、实际策略清单、采集记录、运行状态及内网数据。运行所需的私有配置在部署时从仓库外提供。提交前用 `git diff --cached --name-only` 与 `git diff --cached` 检查暂存路径和内容，尤其是自定义文件名下的配置与采集数据。
