# Gemini Harness GPT

[English](./README.md) | **简体中文**

**Gemini Harness GPT** 是一套轻量、零外部依赖的 Antigravity 全局 Skill + Windows PowerShell 桥接工具：让你**在 Antigravity 中只和 Gemini 对话**，由 Gemini 负责沟通对接、任务路由与叙事文档，把繁重的工程开发、科研验证、数据分析、复杂排错和独立审查交给 **OpenAI Codex（GPT）**——全程不用切窗口，也不用来回复制粘贴。

---

## 为什么采用这套架构？

市面上大多数多 Agent 方案默认“一个强规划者微操一群弱小弟”，但日常工程往往刚好相反：

- **Gemini** 擅长清晰沟通、整理意图和自然易读的人话表达，非常适合作为上层交流窗口和叙事文档执笔人，避免对话和文档逐渐被生硬黑话带偏（需要发散思路时也随时可以配合构思）；
- **OpenAI Codex（GPT）** 具备极强的自主代码导航、工程实现、测试排错与深度审查能力，而且不少用户的 Codex 额度比 Gemini 更充裕。

**Gemini Harness GPT** 把两者的优势组合成 **“一窗双核”三角分工架构**：

```mermaid
flowchart TD
    U["用户（单一对话窗口）"] <--> G["Antigravity 中的 Gemini\n人话对接 · 任务路由 · 叙事文档"]
    G -->|"任务书 + 自动开头\n(经由 codex-bridge.ps1)"| A["Codex 档位：astra (xhigh)\n主力开发（富裕默认）· 科研分析 · 难 Bug · 独立审查"]
    G -->|"任务书 + 自动开头\n(经由 codex-bridge.ps1)"| S["Codex 档位：sol (xhigh)\n配环境 · 只读 Git · 例行检查（省流模式含常规开发）"]
    A -.->|"阶段完工 -> 新开干净只读会话"| A2["独立只读 astra\n阶段漏洞与硬伤审查"]
    S -.->|"阶段完工 / 遇阻升级"| A
    S -->|"完整最终答复 + THREAD_ID"| G
    A -->|"完整最终答复 + THREAD_ID"| G
    A2 -->|"按影响分组过滤 -> 交回原线程修复"| G
```

### 核心特性

- **按需启动 + 渐进加载，上下文轻盈**：平时几乎零上下文开销。在任意项目的新对话里说一句 **“开启 Codex 协作”**，Gemini 只加载精简的主手册 `SKILL.md` 并整场保持；完整参数表、自动开头细则、worktree 收口步骤与排障细节放在 `references/operations.md` 按需读取。临时让 Codex 看一眼或单独查 token 用量也不会强行接管整场对话。
- **清晰的文档归属边界**：面向人或用于塑造后续会话认知的叙事与引导类文档（`README.md`、`AGENTS.md`/`GEMINI.md`、设计文档、实验结论总结，以及全部中文文档）由 Gemini 根据 Codex 返回的实测事实来写；代码、注释/docstring、测试、schema、原始指标表，以及按需维护的英文工作记录（交接清单、运行日志）交给 Codex。
- **三层任务路由 + 富裕 / 省流双模式**：按 **不确定性** 与 **隐蔽出错风险**（而非代码行数）分层：
  - **L1 明确机械层（始终给 `sol`）**：代码仓结构摸底、样板与批量重命名、环境与文件整理、只读 Git 检查、跑测试/lint/扫描、文档与代码核对、原始数据/指标导出。
  - **L2 标准工程层（富裕模式 [默认] 给 `astra`；省流模式给 `sol`）**：常规功能模块开发、常规重构、补模块单测、按明确修复清单改 bug。
  - **L3 高智 / 隐蔽风险层（始终给 `astra`）**：科研方案与可行性验证、数据分析与指标口径、疑难 Bug 根因排查、核心算法/并发/安全边界、独立阶段审查。
- **默认模式 & 轻模式按需切换**：首次开启协作时 Gemini 用一句话报出当前模式、模型与思考深度，随时可口头调整：
  - **默认模式**：Gemini 专注对接、清晰表达、写叙事文档，并按实际影响过滤 `astra` 的保守偏好；日常明确任务直接派活，不强行发散方案，需要讨论思路时在对话里直接提即可。
  - **轻模式（口头切换，适合搭配轻量 Gemini 模型）**：Gemini 退回纯粹的意图整理与原样翻译，由 `astra` 主导设计并给出**彻底/优雅与稳妥/最小改动两套对比方案及权衡**，审查意见不过滤、全量交给你拍板。
- **带新会话自动开头的流式桥接（`codex-bridge.ps1`）**：
  - 自动定位本机最新 `codex.exe`（兼容微软商店 / WindowsApps 桌面端自动更新）以及 npm 全局安装的 `codex.cmd`，无需写死路径。
  - 每次**新建**会话时自动按 `read-only` / `workspace-write` 注入极简英文开头（默认英文回复、聚焦事实与未决问题而非假设性免责；可写会话追加不改叙事文档、仅遇真阻塞才停），避免长对话中规则遗忘（可用 `-NoPreamble` 关闭，续聊 `-ThreadId` 不重复注入）。
  - 在脚本内部逐行流式解析 `codex exec --json`，过滤冗长的工具调用日志，只回传 `STATUS`、`THREAD_ID`、`MODEL`、`EFFORT`、`EXIT_CODE` 以及 **Codex 完整的最终答复**（报错时返回精简诊断）。
  - 彻底解决 Windows PowerShell 5.1 非交互终端 stdin 阻塞与中文 UTF-8 乱码，支持 `THREAD_ID` 续聊、中途换档位、默认不限时长且可选 `-TimeoutSeconds` 超时进程树清理，并保证并发安全。
  - **静默本地 Token 小账本（按需用 `codex-usage.ps1` 查账）**：`codex-bridge.ps1` 每次调用静默向 `$HOME\.gemini\codex-partner\usage.jsonl` 追加一行元数据记录，日常零上下文负担；想查消耗时直接问“今天用了多少 Codex token”或运行 `codex-usage.ps1`。
- **适度验收、独立阶段审查与安全并行**：Gemini 默认对照任务书完成标准核对回报与验证证据，不逐行翻 diff 当监工；实质性里程碑完工后新开一次干净只读的 `astra` 会话独立排查真实漏洞，结果按影响分三档（必改硬伤 / 值得改 / 保守偏好建议跳过），确认要修的项整理成清单交回原写代码线程收口。多路只读自由并行，同仓多路写入配合 `--worktree` 隔离。

---

## 环境要求

1. **Windows 10 / 11**，自带 Windows PowerShell 5.1+（脚本同样兼容 PowerShell 7+）。
2. **Antigravity**（自动加载 `~/.gemini/config/skills/` 下的全局 Skill）。
3. **OpenAI Codex 桌面端**（WindowsApps 安装版）**或 Codex CLI**，且已在本地登录（ChatGPT 账号或 OpenAI API Key 均可）。
   - 如果本机 Codex 桌面端已用 ChatGPT 账号登录，**直接复用现有登录态，无需额外配 API Key**。

---

## 快速上手

### 1. 克隆并一键安装

```powershell
git clone https://github.com/Chen13754/gemini-harness-gpt.git
cd gemini-harness-gpt
.\install.ps1
```

如果全新 Windows 环境的默认 `Restricted` 执行策略拦住了本地脚本，可直接用进程级绕过方式运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

`install.ps1` 会把 `skill/`（包含 `SKILL.md`、`references/` 与 `scripts/`）同步到 `$HOME\.gemini\config\skills\codex-partner\`，并写入轻量归属清单，方便后续直接覆盖升级、同时保护目录内其他无关文件（如目标目录已有非本脚本安装的同名文件，加 `-Force` 显式接管）。

后续拉取更新只需重新运行 `.\install.ps1`；如需卸载，运行 `.\install.ps1 -Uninstall`。

> **排坑提示（找不到 `codex`？）**：如果在受限终端下自动定位失败，或使用自定义安装路径，设置环境变量 `CODEX_EXE_PATH` 指向 `codex.exe`（或 `codex.cmd` / `.bat`），例如 `$env:CODEX_EXE_PATH = "C:\path\to\codex.exe"`。

### 2. 在任意 Antigravity 对话里启用

打开你的任意项目，直接对 Gemini 说一句：

> **“开启 Codex 协作”**（或 **“启动 codex-partner”**）

Gemini 会加载技能并用一句话报出当前默认配置，之后整场对话都由它替你编排 Codex 并用清晰的人话汇报结果。平时也可以随时直接问“今天用了多少 Codex token”按需查账。

---

## 模型与思考深度自定义

默认内置两个语义档位：

| 档位（`-Tier`） | 默认模型 | 默认思考深度 | 富裕模式（默认，质量优先） | 省流模式（额度紧缺） |
| :--- | :--- | :--- | :--- | :--- |
| `astra` | `gpt-6.2-astra` | `xhigh` | **L2 + L3**：标准模块开发、补常规单测、审计清单修复、科研分析、数据口径、核心/难 Bug、独立审查 | **仅 L3**：高不确定性或隐蔽高风险任务（科研、数据口径、核心算法/并发/安全、难 Bug、独立审查） |
| `sol` | `gpt-6.2-sol` | `xhigh` | **仅 L1**：结构摸底、样板与批量重命名、环境与文件整理、只读 Git 检查、跑测试与扫描、原始数据导出 | **L1 + L2**：全部 L1 机械任务 **+** 常规模块开发、常规重构、补单测与按清晰清单修 bug |

支持 **3 种方式**灵活调整模式与模型：

1. **直接在对话框里说（最省心）**：例如“切省流模式”、“切轻模式（Astra 主导方案）”、“这次全程用 Astra”或“把默认模型改成 `o3`，思考深度用 `high`”。
2. **通过环境变量覆盖**（升级 `install.ps1` 时保留；若换成不支持 `xhigh` 的模型，请同时设置 `CODEX_PARTNER_DEFAULT_EFFORT`，两个档位也可指向同一模型）：
   - `CODEX_PARTNER_SOL_MODEL`（覆盖 `-Tier sol` 对应的模型名）
   - `CODEX_PARTNER_ASTRA_MODEL`（覆盖 `-Tier astra` 对应的模型名）
   - `CODEX_PARTNER_DEFAULT_EFFORT`（覆盖档位默认思考深度）
   - `CODEX_EXE_PATH`（可选，手动指定 `codex.exe`、`codex.cmd` 或 `.bat` 路径）
   - `CODEX_PARTNER_USAGE_LOG`（可选，自定义本地 Token 账本 JSONL 路径，设为 `off` 可关闭记录）

   ```powershell
   # 成对覆盖示例（例如换为支持 high 档位的模型）
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_SOL_MODEL", "gpt-5.4-mini", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_ASTRA_MODEL", "gpt-5.4", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_DEFAULT_EFFORT", "high", "User")
   ```
3. **调用脚本时直接传参**：显式传入 `-Model <模型名>` 和/或 `-ReasoningEffort <档位>`，优先级始终高于 `-Tier` 和环境变量。

---

## 仓库结构

```text
gemini-harness-gpt/
├── README.md                      # 英文说明文档
├── README.zh-CN.md                # 简体中文说明文档
├── LICENSE                        # MIT 开源协议
├── install.ps1                    # 一键安装 / 更新 / 卸载脚本
├── docs/
│   └── design-decisions.zh-CN.md  # 设计取舍与 Skill 维护约定（不随 Skill 安装）
├── skill/
│   ├── SKILL.md                   # 精简版 Antigravity 全局协作手册
│   ├── references/
│   │   └── operations.md          # 按需读取的参数、自动开头细则、worktree 收口与排障参考
│   └── scripts/
│       ├── codex-bridge.ps1       # Windows PowerShell 5.1+ 流式桥接脚本
│       └── codex-usage.ps1        # 按需统计本地 Codex Token 消耗的查询脚本
└── tests/
    └── codex-bridge.Tests.ps1     # 离线模拟自动化测试套件（不消耗真实额度）
```

---

## 运行离线测试

仓库自带离线 Mock 测试套件，不调用线上 OpenAI 接口即可验证语法、参数构造、按沙箱区分的自动开头（含 `-NoPreamble` 与续聊跳过）、中文 UTF-8 管道、流式 JSONL 解析、错误处理、并发安全、超时清理、用量统计与安装卸载逻辑。自动化测试默认在 **Windows PowerShell 5.1** 下配合模拟 CLI 运行（包含 `--worktree` 参数透传校验）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-bridge.Tests.ps1
```

---

## 安全与隐私说明

- **凭证与会话**：`codex-bridge.ps1` 不会保存密钥，也不会修改 `~/.codex/config.toml` 或登录文件，仅复用你本机已有的 Codex 登录态。常规 `codex exec` 会按 Codex 默认行为在 `~/.codex/` 保存本地会话记录以支持 `THREAD_ID` 续聊。
- **本地 Token 账本**：用量统计采用静默、尽力记账方式写入 `$HOME\.gemini\codex-partner\usage.jsonl`（位于业务仓库之外），只存精简元数据——时间、项目目录名、会话 ID、模型与思考深度、耗时，以及相对该会话上次入账基线的增量 Token（不保存提示词正文或完整本机路径）。无历史基线的续聊累计记录会在 `codex-usage.ps1` 中单独列出，汇总也会注明含用量数据的调用数（`with_usage`）。可通过 `-UsageLogPath` / `CODEX_PARTNER_USAGE_LOG` 自定义路径（请避免放进公开仓库）或设为 `off` / 传 `-NoUsageLog` 关闭；卸载 Skill（`install.ps1 -Uninstall`）会保留历史账本。
- **安装与沙箱边界**：`install.ps1` 拦截根目录、`$HOME` 和符号链接/重解析点，并通过 `.gemini-harness-gpt-managed` 跟踪全部受管文件，升级与卸载不会误伤无关文件。续聊模式（`-ThreadId`）禁止显式传入 `-Sandbox`，避免误以为只读限制会在可写历史会话上生效；探索与审计建议始终使用 `-Sandbox read-only`。

---

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源。
