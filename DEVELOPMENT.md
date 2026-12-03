# 统一项目开发

桌面工程保留在仓库根目录。统一开发使用 `dev/unified-project`。公开的 `v1.0.0` 标签记录既有发布基线。以下目录约定在对应源码迁入时生效。

| 方向 | 当前源码与归属 | 模块入口与部署约定 |
| --- | --- | --- |
| 跨平台桌面端 | 根目录 Electron 工程，`src/main.cjs` 是界面入口，`renderer/` 是渲染层，`src/headless.cjs` 与 `service/` 属于桌面系统后台 | 保留根目录构建和 Windows x64、macOS Apple silicon 的平台安装流程 |
| 可选网络分流及 IPv6 后台 | 待迁入。桌面端现有 IPv6 检测和认证关联仍归桌面端 | 迁入后放在 `modules/network-routing/`，提供独立启动、停止、部署和恢复说明 |
| 无桌面界面的兼容重连工具 | 待迁入。仓内 `src/headless.cjs` 由现有桌面后台安装流程使用 | 迁入后放在 `modules/reconnect-cli/`，提供命令行入口及独立安装、更新和卸载说明 |

每个独立模块随可审阅源码提交依赖、支持的平台、配置字段及脱敏示例、测试命令和部署说明。两个模块均可单独构建、安装、停止和卸载，无需桌面端或彼此。确需共用逻辑时，先说明接口、配置和状态的所有权。明确各自的凭据、状态和服务标识，以及与已有桌面后台同时运行时的处理方式。

## 桌面开发入口

用 Node.js 22.12 或更新版本，在仓库根目录执行 `npm ci` 安装锁定依赖。现有检查与构建入口如下。

| 入口 | 用途 |
| --- | --- |
| `npm test` | 执行 `node --test tests/*.test.cjs`。可设置 `USTB_TEST_POWERSHELL` 执行使用桩函数的 PowerShell 查询测试 |
| `npm run preview` | 启动隔离 Electron 界面。另有 Playwright 页面检查脚本 `scripts/ui-check.js`，需由测试驱动传入预览页面 |
| `npm run icons` | 在需要更新应用图标时重新生成图标 |
| `npm run package -- --win --x64` | 通过 electron-builder 生成 NSIS 安装器和 ZIP |
| `npm run package -- --mac --arm64` | 在 macOS 上生成 Apple silicon ZIP。打包前用 Apple Command Line Tools 编译 CoreWLAN 助手，打包后校验最终 ZIP 签名 |
| `node scripts/verify-release.cjs` | 在 macOS 上核对已生成的两平台构建及源码哈希、架构和图标，并运行现有单元测试 |

打包命令使用 `--publish never`，默认输出目录由 `package.json` 指定，当前为仓库外的 `../outputs/USTB-Connect-v1.0.0`。

## 验收

- 桌面 Windows x64 在 Windows 上单独验收 NSIS 安装、SYSTEM 后台、系统凭据、无线关联、校园认证、开机和独立停止入口。
- 桌面 macOS Apple silicon 在 Mac 上单独验收下载后经访达首次打开、LaunchDaemon、系统钥匙串、无线权限、菜单栏状态、校园认证、开机和停止行为。按 [TESTING.md](TESTING.md) 记录两平台的原生验收结果和未执行项。
- 网络分流及 IPv6 后台迁入后，在隔离环境验证独立启停、分流命中与默认路径、IPv4 与 IPv6 连通性、失败恢复和卸载后的路由恢复。
- 兼容重连工具迁入后，在无桌面会话环境验证独立安装、启动、断线恢复、重试冷却、停止和卸载。用模拟认证验证失败及重试路径，确认停止后无后续自动认证。

## Git 纳入边界

提交源码、锁文件、构建脚本、文档和只含合成数据的测试样例。仓库之外保管安装包及构建产物、真实账号和凭据、现场地址、实际策略清单、采集记录、运行状态及内网数据。运行所需的私有配置在部署时从仓库外提供。提交前用 `git diff --cached --name-only` 与 `git diff --cached` 检查暂存路径和内容，尤其是自定义文件名下的配置与采集数据。
