# Gemini Harness GPT

[English](./README.md) | **简体中文**

**Gemini Harness GPT** 是一套轻量、零外部依赖的 Antigravity 全局 Skill + Windows PowerShell 桥接工具：让你**在 Antigravity 中只和 Gemini 对话**，由 Gemini 负责发散创意、需求沟通、任务拆解与路由，把繁重的工程开发、科研可行性验证、数据分析、复杂 Debug 和独立漏洞审查放心交给 **OpenAI Codex（GPT）**——全程不用切换窗口，也不用来回复制粘贴。

---

## 为什么采用这套架构？

市面上大多数多 Agent 方案默认“一个强规划者微操一群弱小弟”，但实际使用中往往刚好相反：

- **Gemini** 思路开阔、擅长高层构思，沟通自然顺畅、不堆砌生硬技术术语，非常适合作为面向你的“上层交流窗口”；
- **OpenAI Codex（GPT）** 具备极强的自主工程规划、代码读写、排错测试与深度推理能力，而且很多用户的 Codex 套餐额度比 Gemini 更充裕。

**Gemini Harness GPT** 把两者的优势组合成 **“一窗双核”三角分工架构**：

```mermaid
flowchart TD
    U["用户（单一对话窗口）"] <--> G["Antigravity 中的 Gemini\n创意发散 · 人类文档 · 路由统筹"]
    G -->|"4 要素任务单\n(经由 codex-bridge.ps1)"| A["Codex 档位：astra (xhigh)\n主力开发（富裕默认）· 科研分析 · 难 Bug · 审计"]
    G -->|"4 要素任务单\n(经由 codex-bridge.ps1)"| S["Codex 档位：sol (xhigh)\n配环境 · 下载 · Git · 例行检查（省流模式含常规开发）"]
    A -.->|"阶段完工 -> 新开干净只读会话"| A2["独立只读 astra\n阶段安全与漏洞审查"]
    S -.->|"阶段完工 / 遇阻升级"| A
    S -->|"极简结果 + THREAD_ID"| G
    A -->|"极简结果 + THREAD_ID"| G
    A2 -->|"极简审计结论"| G
```

### 核心特性

- **按需启动的全局 Skill，开启后整场对话持续生效**：平时几乎不占上下文额度；在任意项目的新对话里说一句 **“开启 Codex 协作”**，整场对话就会默认保持这套分工，直到你说退出。
- **三层任务光谱 + 富裕 / 省流双模式**：按 **不确定性** 与 **隐蔽出错风险** 两把客观尺子（而非代码行数）分层，切换模式只需挪动一条分割线：
  - **L1 明确机械层（始终给 `sol`）**：代码仓结构摸底、纯样板/批量重命名、环境与本地 Git/文件整理、跑测试/lint/隐私扫描、核对参数与事实记录。
  - **L2 标准工程层（富裕模式 [默认] 给 `astra`；省流模式给 `sol`）**：常规功能模块开发、常规重构、给模块补常规单测、按明确审计清单修 bug。
  - **L3 高智 / 隐蔽风险层（始终给 `astra`）**：科研思路与实验设计、数据分析与指标口径、疑难 Bug 根因排查、核心算法/并发/安全边界、独立阶段审计。
- **开局播报默认配置 & 强/轻双设计模式（Gemini 强模式 ↔ 轻模式）**：首次启动时 Gemini 一句话报出当前模式、模型与思考深度，随时可口头切换：
  - **Gemini 强模式（默认）**：遇到重大架构或科研新方案时，先由 Gemini 与你构思理想方向，再请 `astra` 做硬伤体检（优先沿原方向查致命漏洞；若原前提有死穴或存在明显更优路线，也可附简短备选），并将反馈透明分为“必改硬伤”与“保守/防御偏好（建议跳过）”两栏交由你拍板。
  - **Gemini 轻模式（口头切换，适合搭配轻量 Gemini 模型如氢）**：Gemini 退回纯粹的“意图整理 + 人话翻译窗”，由 `astra` 主导方案并强制给出**彻底/优雅与稳妥/最小改动两套对比方案及权衡**，审计风险原样转译不删减，由你直接裁决。
- **极度省 Token 的流式桥接脚本（`codex-bridge.ps1`）**：
  - 自动定位本机最新 `codex.exe`（兼容微软商店 / WindowsApps 桌面端自动更新后的版本号变化）以及 npm 全局安装的 `codex.cmd`，无需写死路径。
  - 在脚本内部逐行流式解析 `codex exec --json`，吞掉冗长的工具调用日志和噪音警告，只把 `STATUS`、`THREAD_ID`、`MODEL`、`EFFORT`、`EXIT_CODE` 和精简最终答复（或有上限的错误摘要）回传给 Gemini。
  - 彻底解决 Windows PowerShell 5.1 下非交互终端 stdin 阻塞与中文 UTF-8 乱码问题。
  - 支持按 `THREAD_ID` 续聊、续聊中途切换模型/思考深度、`-TimeoutSeconds` 超时终止与临时文件清理，以及多路并发安全。
  - **旁路本地 Token 小账本与按需查账（`codex-usage.ps1`）**：每次调用静默向 `$HOME\.gemini\codex-partner\usage.jsonl` 追加一行极简用量记录（模型、思考深度、耗时、输入/缓存/输出/推理 Token），日常不回传给 Gemini、零额外上下文负担；想看消耗时直接问 Gemini“今天/刚才用了多少 Codex token”，或直接运行 `codex-usage.ps1` 即可汇总。
- **上下文隔离的阶段审计**：每当一个完整小模块完工或到达阶段交付节点（无论代码由 `astra` 还是 `sol` 编写），由 Gemini 新开一个干净只读的 `astra` 会话独立排查逻辑漏洞与边界隐患，彻底避免“自己审自己”的盲区。
- **多路安全并行**：支持同时在后台并行跑多路不同模型的 Codex（多路只读、一写多读，或在 Git 仓库中配合 `-Worktree` 实现隔离并行写入）。

---

## 环境要求

1. **Windows 10 / 11**，自带 Windows PowerShell 5.1+ 或 PowerShell 7+。
2. **Antigravity**（自动加载 `~/.gemini/config/skills/` 下的全局 Skill）。
3. **OpenAI Codex 桌面端**（WindowsApps 安装版）**或 Codex CLI**，且已在本地完成登录（ChatGPT 账号登录或 OpenAI API Key 均可）。
   - 如果本机 Codex 桌面端已用 ChatGPT 账号登录，**直接复用现有登录态，无需额外配 API Key**。

---

## 快速上手

### 1. 克隆并一键安装

```powershell
git clone https://github.com/Chen13754/gemini-harness-gpt.git
cd gemini-harness-gpt
.\install.ps1
```

`install.ps1` 会把 `skill/` 目录同步安装到 `$HOME\.gemini\config\skills\codex-partner\`（同时写入轻量归属标记文件，方便后续直接覆盖更新，且防止误伤无关目录；若目标目录已有非本脚本安装的同名文件，可加 `-Force` 显式覆盖）。

后续拉取更新只需重新运行 `.\install.ps1`；如需卸载，运行 `.\install.ps1 -Uninstall`。

> **排坑提示（找不到 `codex`？）**：如果在受限终端下自动定位失败，或使用自定义路径安装，可设置环境变量 `CODEX_EXE_PATH` 指向 `codex.exe`（或 `codex.cmd` / `.bat`），例如 `$env:CODEX_EXE_PATH = "C:\path\to\codex.exe"`。

### 2. 在任意 Antigravity 对话里启用

打开你的任意项目，直接对 Gemini 说一句：

> **“开启 Codex 协作”**（或 **“启动 codex-partner”**）

Gemini 会加载技能、用一句话报出当前默认模型与思考深度，之后整场对话都由它替你编排 Codex 干活并把结果用好懂的话汇报给你。

---

## 模型与思考深度自定义

默认内置两个语义档位：

| 档位（`-Tier`） | 默认模型 | 默认思考深度 | 富裕模式（默认，质量优先） | 省流模式（额度紧缺） |
| :--- | :--- | :--- | :--- | :--- |
| `astra` | `gpt-6.2-astra` | `xhigh` | **L2 + L3**：标准模块开发、补常规单测、审计清单修复、科研分析、核心/难 Bug、独立审计 | **仅 L3**：高不确定性或隐蔽高风险任务（科研、数据口径、核心算法/并发/安全、难 Bug、独立审计） |
| `sol` | `gpt-6.2-sol` | `xhigh` | **仅 L1**：结构摸底、样板与批量重命名、环境/本地 Git/文件整理、跑测试与隐私/语法扫描 | **L1 + L2**：全部 L1 机械任务 **+** 常规模块开发、常规重构、补单测与按清晰清单修 bug |

支持 **3 种方式**自由调整模式与模型（方便不同账号或套餐的用户）：

1. **直接在对话框里说（最省心）**：例如“切省流模式”、“切轻模式（Astra 主导方案）”、“这次全程用 Astra”或“把默认模型改成 `o3`，思考深度用 `high`”。
2. **通过环境变量覆盖**（无需修改脚本源码；若换成不支持 `xhigh` 的模型，请同时设置 `CODEX_PARTNER_DEFAULT_EFFORT`，两个档位也可以指向同一个模型）：
   - `CODEX_PARTNER_SOL_MODEL`（覆盖 `-Tier sol` 对应的模型名）
   - `CODEX_PARTNER_ASTRA_MODEL`（覆盖 `-Tier astra` 对应的模型名）
   - `CODEX_PARTNER_DEFAULT_EFFORT`（覆盖档位默认思考深度：`low` / `medium` / `high` / `xhigh`）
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
├── README.md                    # 英文说明文档
├── README.zh-CN.md              # 简体中文说明文档
├── LICENSE                      # MIT 开源协议
├── install.ps1                  # 一键安装 / 更新 / 卸载脚本
├── skill/
│   ├── SKILL.md                 # Antigravity 全局协作手册
│   └── scripts/
│       ├── codex-bridge.ps1     # Windows PowerShell 5.1+ 流式桥接脚本
│       └── codex-usage.ps1      # 按需统计本地 Codex Token 消耗的查询脚本
└── tests/
    └── codex-bridge.Tests.ps1   # 离线模拟自动化测试套件（不消耗真实额度）
```

---

## 运行离线测试

仓库自带完整的离线 Mock 测试套件，不调用线上 OpenAI 接口即可验证语法、参数构造、中文 UTF-8 管道、流式 JSONL 解析、错误边界、并发安全、超时清理与安装脚本：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-bridge.Tests.ps1
```

---

## 安全与隐私说明

- `codex-bridge.ps1` 不会保存任何密钥，也不会修改 `~/.codex/config.toml` 或登录凭证文件，仅复用你本机已有的 Codex 登录态；需要注意的是，常规 `codex exec` 会按 Codex 默认行为在本地 `~/.codex/` 记录会话历史以支持 `THREAD_ID` 续聊。
- Token 用量小账本默认写入用户本机的 `$HOME\.gemini\codex-partner\usage.jsonl`（位于业务代码仓之外），只记录精简元数据（时间、项目目录名、会话 ID、模型/思考深度、耗时，以及存在会话基线时的单次增量 Token；无历史基线的续聊累计记录会在 `codex-usage.ps1` 中单独列出，避免虚高当日总量；不保存提示词正文或完整本机绝对路径）。如需自定义路径可通过 `-UsageLogPath` 或 `CODEX_PARTNER_USAGE_LOG` 指定（请避免指向公开 Git 仓库），也可设为 `off` 或传 `-NoUsageLog` 关闭。卸载 Skill（`install.ps1 -Uninstall`）不会删除你的历史账本。
- `install.ps1` 内置根目录、`$HOME`、符号链接/重解析点防护以及归属标记校验，确保安装与卸载不会误覆盖或误删无关文件。
- 续聊模式（`-ThreadId`）会强制拒绝显式传入 `-Sandbox`，避免误以为只读限制会在可写历史会话上生效。
- 涉及敏感代码仓时，建议探索与审查一律使用 `-Sandbox read-only`，确认方案后再切到 `-Sandbox workspace-write`。

---

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源。
