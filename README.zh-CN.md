# Herdway

**找到修改过某个文件的会话，查看剩余额度，再无缝交给另一个智能体继续推进。**

Herdway 是一款面向 **Claude Code、Codex、Antigravity、Cursor、OpenCode 和 Copilot CLI** 的原生 macOS 应用。它直接读取这些工具本就保存在 Mac 上的本地记录，让你无需注册 Herdway 账号，就能跨项目检索历史会话、审阅未提交改动并排查配置问题。

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![最新版本下载](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT 许可证](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 或更高版本](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · 简体中文 · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

[下载](#下载) · [在 Mac 上构建](#在-mac-上构建) · [体验会话交接](#体验会话交接) · [探索应用界面](#探索应用界面) · [隐私与权限](#隐私与权限) · [命令行工具](#命令行工具)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Herdway 概览界面，展示近期编程会话、剩余额度与一项配置问题" width="100%">
</picture>

*以上概览使用合成示例数据。在此示例中，Claude Code 某个计费窗口仅剩 12% 额度，而 Codex 的每周额度仍剩余 59%。*

## 体验会话交接

假设 Claude Code 在修复问题进行到一半时触发了额度上限。接手的人或下一个智能体需要迅速了解哪些文件已被改动，以及还有哪些测试尚未运行。

1. 打开**会话（Sessions）**并筛选**因限额中断（Ended on a limit）**。选中该对话，查看其最后一条回复、已记录的文件编辑和当前 Git 状态。
2. 前往**项目（Projects）→ 记忆与记录（Memory & notes）**，查看该目录对应的**下一个智能体将收到的内容…（What the next agent gets…）**。按需启用工作记录并连接接手智能体。
3. 在已结束的会话中，选择**在 Codex 中继续（Continue in Codex）**。检查生成的交接提示词，补充仍需执行的验证项，然后点击**复制（Copy）**或**在终端中打开（Open in Terminal）**。
4. 选择在终端中打开时，新会话会自动在同一个目录下启动。请让智能体在修改代码前，先对照当前工作树核验这份交接记录。

只要本机安装了 Claude Code、Codex 或 Antigravity 客户端，即可对受支持的会话使用“继续”功能。若希望回到原对话本身，请在支持该能力的会话中使用**在终端中恢复（Resume in Terminal）**。

## 下载

直接从 [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest) 下载通用版 macOS 磁盘镜像（支持 **Apple 芯片与 Intel**，需要 **macOS 14.5 或更高版本**）：

1. 从[最新发布页](https://github.com/Kilbex/Herdway/releases/latest)下载 **`Herdway-2.3.1.dmg`** 与 **`SHA256SUMS.txt`**，可选核对校验和：

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. 打开 DMG 镜像，将 **Herdway** 拖入 **Applications（应用程序）**。
3. 推出磁盘镜像，并从 **Applications** 打开 **Herdway**。

**首次启动（ad-hoc 签名，未经 Apple 公证）：** SHA-256 校验和仅用于确认下载字节完整，不代表 Apple 公证。首次打开时若 macOS 拦截该应用，请点击**完成（Done）**，前往**系统设置 → 隐私与安全性（System Settings → Privacy & Security）**，向下滚动至**安全性（Security）**并点击**仍要打开（Open Anyway）**（macOS 15 Sequoia 及更高版本已移除 `Control-click → 打开` 的绕过方式）。也可以在安装后于终端清除下载隔离属性：

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

由于 ad-hoc 签名会随每次构建变化，更新版本后 macOS 可能会再次询问桌面、文稿与下载文件夹的访问权限；若希望跨版本保留权限，可按下方步骤在本地自行构建并签名。GitHub Release 构建不含内置更新源，请在仓库页面通过 **Watch → Custom → Releases** 订阅新版本通知。

## 在 Mac 上构建

Herdway 运行于 **macOS 14.5 或更高版本**。从源码构建需要 **Xcode 27.1**、Git 以及可通过 `python3` 调用的 Python 3.11 或更高版本。Xcode 工程文件已直接提交在仓库中。

如果在 Xcode 26.6 中构建 arm64 Release 目标时遇到 Swift 编译器崩溃，请切换至 Xcode 27.1。运行 `xcodebuild -version` 可确认当前终端所使用的版本。

在存放源码的目录下，将以下四个仓库**并列克隆**到同一父目录中。Xcode 会按相对路径解析其余三个库。

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

上述命令会在检出目录内生成一个临时的 ad-hoc 签名应用，无需安装到 `/Applications` 即可体验。首次扫描前，欢迎页会先说明本地访问范围。

<details>
<summary>安装、签名或自行打包发行镜像</summary>

- 运行 `tools/install.sh --restart` 即可完成构建、安装到 `/Applications` 并重新启动 Herdway；安装脚本可直接替换已有副本。
- 运行 `tools/signing.sh` 查看本机可用的签名身份。若你拥有本地开发证书，`tools/signing.sh pin` 会将选择写入被 Git 忽略的 `Config/Signing.local.xcconfig`。固定的签名身份有助于 macOS 在多次重新构建之间记住文件夹访问权限。
- 运行 `python3 -B tools/memory_release.py check` 可将本地 MemoPier 与[锁定的依赖版本](Config/MemoPier.lock.json)进行比对。若不一致，请在打包前检出其中记录的 MemoPier 提交。
- 运行 `tools/make_dmg.sh` 会在 `dist/` 下生成 DMG 磁盘镜像。本地 ad-hoc 构建不包含 Apple 公证。

</details>

## 探索应用界面

按 **⌘K** 可快速跳转到任意会话、项目、技能或命令；按 **⌘?** 可打开应用内使用指南。

| 视图 | 快捷键 | 推荐的首次检查 |
| --- | --- | --- |
| 概览（Overview） | `⌘1` | 打开**额度（Quotas）**查看重置时间与数据新鲜度，或打开**用量（Usage）**查看每日汇总与按 API 费率折算的估算值。 |
| 诊断（Doctor） | `⌘2` | 找出缺失的可执行文件、耗时过长的钩子或智能体无法识别的技能，并在应用修复前审阅变更预览。 |
| 项目（Projects） | `⌘3` | 对比各智能体记录的启动上下文，并对照说明文件、技能与 MCP 工具的估算开销。 |
| 会话（Sessions） | `⌘4` | 输入关键词按标题或项目筛选，按回车即可全文检索对话内容；筛选**未提交编辑（Edits uncommitted）**可快速回溯未完成的工作。 |
| 实时运行（Live Runtime） | `⌘5` | 发现正在等待输入的运行中智能体，或智能体退出后遗留的 MCP 进程。 |
| 清单（Inventory） | `⌘6` | 将任意技能、规则、钩子、插件或 MCP 服务器追溯到定义它的具体配置文件。 |
| 智能体（Agents） | `⌘7` | 将本机已安装版本与当前配置项，同历史会话中实际记录的值进行比对。 |

<details>
<summary>查看示例项目中的“会话”与“诊断”界面</summary>

**会话（Sessions）**将不同智能体的对话统一汇总。下方筛选条件可将触发限额、报错以及存在未提交文件变更的会话快速区分开来。

![跨六个智能体的会话历史界面，包含错误、限额与未提交编辑筛选器](docs/assets/sessions-dark.png)

**诊断（Doctor）**会精确定位具体的环境配置问题。在此示例中，同一个项目同时受到缺失服务器命令和慢速钩子的影响。

![诊断界面展示技能预算警告、缺失的 MCP 命令及钩子耗时](docs/assets/doctor-light.png)

</details>

各项能力的覆盖范围因智能体及其版本而异。例如，Cursor 桌面端历史记录支持对话检索，但不包含额度读数和终端恢复命令。Git 展示的是文件当前状态，其中可能包含该会话结束后的后续修改。不完整的读取会明确标注，估算值均以 `≈` 标示。

## 隐私与权限

- **数据留在你的 Mac 上。** Herdway 将索引、工作记录、可选的项目记忆及编辑备份全部保存在本地，不含任何分析遥测。在将记录分享给编程智能体之前请先审阅内容，因为智能体可能会把上下文发送给其服务提供商。
- **可控的文件修改。** 受支持的配置编辑都会先展示差异对比（diff）、保存本地备份并检查是否存在期间插入的外部改动。你可以使用 **⌘Z** 撤销受支持的修改，或在**设置 → 备份（Settings → Backups）**中查看已保存的历史版本。Git 状态检查不会向远程仓库执行 fetch。
- **主动检测提示。** MCP 检测可能会启动已配置的本地进程或连接目标端点，批准前请务必审阅来自不可信项目的定义。Antigravity 用量刷新可能会通过 `agy` 联系其服务提供商。你可以在**设置 → 通用 → 扫描（Settings → General → Scans）**中管理自动检测项。

更多细节请参阅[安全与本地访问说明](SECURITY.md)。分享任何截图或诊断报告前，建议开启隐私模式（**⇧⌘P**）并仔细检查内容。

## 命令行工具

以下每个组件包都可以脱离桌面应用独立使用，并自带离线演示。

| 项目 | 安装后试一试 | Swift 库 |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` 演示一条决策与一次会话交接如何在三个智能体间流转。 | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` 对比工具数量、启动耗时与估算的 Schema Token 占用。 | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` 预览适合终端展示的单行额度条。 | `QuotaPierKit` |

## Vigla 集成计划

Herdway 将在后续更新中集成增强版 [Vigla](https://github.com/Kilbex/Vigla)。Vigla 让多个编程智能体在各自独立的 Git 工作树中并行工作，并在合并前审核它们的改动。

## 本地化

Herdway 支持 **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`) 和 Deutsch (`de`)**。默认情况下，Herdway 会遵循 macOS 系统语言偏好（或 `HERDWAY_LANG` 环境变量）。你也可以随时在**设置 → 通用 → 工作区 → 语言（Settings → General → Workspace → Language）**中切换界面语言，切换时会同步更新 `MCPTareKit`、`QuotaPierKit` 和 `MemoPierKit` 的显示标签。所有译文维护在标准的 Apple String Catalog 文件 [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) 与 [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings) 中，可使用 `python3 tools/sync-l10n.py --check` 进行校验。

## 参与贡献

请先阅读[构建与测试指南](CONTRIBUTING.md)。若想做出精准高效的贡献，建议用合成测试文件复现缺失的智能体记录或配置边界情况。运行测试夹具套件时不会触发真实智能体或在线 MCP 检查：

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[变更日志](CHANGELOG.md) · [反馈问题](https://github.com/Kilbex/Herdway/issues) · [安全说明](SECURITY.md) · [MIT 许可证](LICENSE) · [第三方声明](NOTICE)
