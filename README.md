# Gemini Harness GPT

**English** | [简体中文](./README.zh-CN.md)

**Gemini Harness GPT** is a lightweight, zero-dependency Antigravity global skill + Windows PowerShell bridge that lets **Gemini act as your conversational window, coordinator, and narrative doc owner** while delegating heavy engineering, research verification, debugging, and independent code reviews to **OpenAI Codex (GPT)** — without switching windows or copy-pasting between agents.

---

## Why This Architecture?

Most multi-agent setups assume one strong planner micromanaging weak workers. Daily engineering often works better the other way around:

- **Gemini** excels at clear communication, crisp framing, and natural human-facing writing — keeping both your conversation and your project docs free of dense machine jargon (and ready to brainstorm whenever you ask).
- **OpenAI Codex (GPT)** excels at autonomous codebase navigation, implementation, debugging, testing, and thorough auditing — and many users have generous Codex capacity alongside a tighter Gemini budget.

**Gemini Harness GPT** combines their strengths into a **Triangular ("One Window, Dual Core") Architecture**:

```mermaid
flowchart TD
    U["User (Single Chat Window)"] <--> G["Gemini in Antigravity\nCommunication · Coordination · Narrative Docs"]
    G -->|"Task Brief + Auto Preamble\n(via codex-bridge.ps1)"| A["Codex Tier: astra (xhigh)\nCoding (Rich default) · Research · Hard Bugs · Reviews"]
    G -->|"Task Brief + Auto Preamble\n(via codex-bridge.ps1)"| S["Codex Tier: sol (xhigh)\nEnv Setup · Read-Only Git · Checks (+ Routine Code in Saver)"]
    A -.->|"Milestone Complete -> Fresh Isolated Read-Only Session"| A2["Fresh Read-Only astra\nIndependent Review"]
    S -.->|"Milestone Complete / Escalation"| A
    S -->|"Full Final Reply + THREAD_ID"| G
    A -->|"Full Final Reply + THREAD_ID"| G
    A2 -->|"Filtered Findings -> Resume Writer for Fixes"| G
```

### Key Features

- **On-Demand Global Skill with Progressive Disclosure**: Inactive by default (near-zero context overhead). Saying *"Enable Codex collaboration"* / *"开启 Codex 协作"* activates the compact `SKILL.md` handbook for the conversation, while full script flags, worktree delivery steps, and troubleshooting stay in `references/operations.md` until needed. One-off Codex tasks and token-usage lookups run without taking over the session.
- **Clear Document Ownership**: Gemini owns narrative and steering docs (`README.md`, `AGENTS.md`/`GEMINI.md`, design docs, experiment conclusions, and all Chinese docs) using verified facts from Codex. Codex owns code, comments/docstrings, tests, schemas, raw metric tables, and structured English working logs/checklists when requested.
- **3-Layer Task Routing + Rich / Saver Modes**: Work is routed by **ambiguity** and **subtle-bug risk** (not line count):
  - **L1 Mechanical** (always `sol`): repo recon, boilerplate/bulk renames, workspace setup, read-only Git checks, file ops, running tests/lint/scans, doc-vs-code checks, raw data/metric exports.
  - **L2 Standard Engineering** (`astra` in **Rich mode [default]**; `sol` in **Saver mode**): routine features, standard refactors, module unit tests, applying explicit fix lists.
  - **L3 High-Ambiguity / Subtle-Risk** (always `astra`): research design & feasibility, data/metric methodology, tricky root-cause bugs, core algorithms/concurrency/security, and independent milestone reviews.
- **Default Mode vs. Light-Gemini Mode**: On activation, Gemini states the active mode, models, and effort in one short line so you can override anytime:
  - **Default mode**: Gemini focuses on coordination, clear translation, narrative docs, and filtering conservative review preferences by real impact — without forcing unsolicited brainstorming unless you ask for options.
  - **Light-Gemini mode (switchable in chat)**: Ideal when pairing a lighter/faster Gemini model with `astra` — Gemini organizes intent and translates faithfully while `astra` leads design with **two contrasting options (ambitious/clean vs. minimal/pragmatic)** and unfiltered audit findings.
- **Streaming Bridge with Automatic New-Session Preamble (`codex-bridge.ps1`)**:
  - Auto-discovers `codex.exe` (including Microsoft Store / WindowsApps desktop installations across auto-updates) as well as npm `codex.cmd` shims, with no hardcoded paths.
  - Automatically prepends a short, sandbox-aware English preamble on **new** sessions (`read-only` vs. `workspace-write`) so rules like English replies, concrete reporting without speculative caveats, narrative-doc protection, and stopping only on genuine blockers are applied consistently on every new session even in long chats (opt out with `-NoPreamble`; never injected on `-ThreadId` resume).
  - Streams and parses `codex exec --json` internally so noisy tool logs never bloat Gemini's context — returning `STATUS`, `THREAD_ID`, `MODEL`, `EFFORT`, `EXIT_CODE`, and Codex's **full final reply** (with bounded diagnostics on errors).
  - Handles Windows PowerShell 5.1 non-TTY stdin EOF, UTF-8 / CJK quoting, explicit `THREAD_ID` resumption, mid-thread model/effort switching, unlimited default runtime with optional `-TimeoutSeconds` process-tree cleanup, and concurrent runs cleanly.
  - **Silent Local Token Ledger (`codex-usage.ps1`)**: `codex-bridge.ps1` silently logs one compact metadata record per run to `$HOME\.gemini\codex-partner\usage.jsonl` with zero context overhead. Ask *"How many Codex tokens did we use today?"* or run `codex-usage.ps1` directly whenever you want a summary.
- **Trust-First Acceptance, Independent Reviews & Safe Parallelism**: Gemini checks Codex's report against the brief's done criteria rather than micromanaging diffs; substantive milestones get one fresh read-only `astra` review whose findings are grouped by real impact (*must-fix blockers*, *worthwhile improvements*, *conservative preferences to skip*) before accepted fixes return to the original writer thread. Read-only calls run freely in parallel, and concurrent writers in one Git repo isolate via `--worktree`.

---

## Prerequisites

1. **Windows 10 / 11** with built-in Windows PowerShell 5.1+ (scripts are also compatible with PowerShell 7+).
2. **Antigravity** (loads global skills from `~/.gemini/config/skills/`).
3. **OpenAI Codex Desktop App** (WindowsApps installation) **or Codex CLI**, already signed in with your ChatGPT account or OpenAI API key.
   - No separate OpenAI API key is needed if your Codex Desktop App / CLI is already signed in.

---

## Quick Start

### 1. Clone & Install

```powershell
git clone https://github.com/Chen13754/gemini-harness-gpt.git
cd gemini-harness-gpt
.\install.ps1
```

If a fresh Windows machine blocks local scripts under the default `Restricted` execution policy, run the installer with a process-level bypass:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

`install.ps1` syncs `skill/` (`SKILL.md`, `references/`, and `scripts/`) into `$HOME\.gemini\config\skills\codex-partner\` and writes a lightweight manifest marker so future updates overwrite cleanly while protecting unrelated files (pass `-Force` to take ownership of an existing unmanaged copy).

To update after pulling changes, re-run `.\install.ps1`. To remove it, run `.\install.ps1 -Uninstall`.

> **Tip (`codex` not found?)**: If auto-discovery fails in a restricted shell or you use a custom install location, set `CODEX_EXE_PATH` to your `codex.exe` (or `codex.cmd` / `.bat`) path, e.g. `$env:CODEX_EXE_PATH = "C:\path\to\codex.exe"`.

### 2. Activate in Any Antigravity Conversation

Open any project in Antigravity and say:

> *"Enable Codex collaboration"* (or *"开启 Codex 协作"*)

Gemini loads `codex-partner`, announces the active defaults in one line, and coordinates Codex behind the scenes for the rest of the chat. You can also ask *"How many Codex tokens did we use today?"* anytime for an on-demand usage check.

---

## Model & Reasoning Effort Customization

Out of the box, the two semantic tiers map to:

| Tier (`-Tier`) | Default Model | Default Effort | Rich Mode (Default) | Saver Mode (Quota-Tight) |
| :--- | :--- | :--- | :--- | :--- |
| `astra` | `gpt-6.2-astra` | `xhigh` | **L2 + L3**: Standard engineering, module tests, audit fixes, research, data/metrics, subtle/hard bugs, isolated reviews | **L3 only**: High-ambiguity or subtle-risk work (research, data/metrics, core algorithms/concurrency/security, hard bugs, isolated reviews) |
| `sol` | `gpt-6.2-sol` | `xhigh` | **L1 only**: Repo recon, boilerplate/bulk renames, workspace setup, read-only Git checks, file ops, checks/scans, raw data exports | **L1 + L2**: All L1 mechanical work **plus** routine features, standard refactors, module tests, and explicit fix lists |

You can customize modes and models in **three ways**:

1. **In chat (easiest)**: Say *"Switch to Saver mode"*, *"Switch to Light-Gemini mode"*, *"Use `o3` with `high` for this session"*, or *"Change my default `sol` and `astra` models to ..."*.
2. **Via environment variables** (survives `install.ps1` upgrades — if switching to a model that does not support `xhigh`, set `CODEX_PARTNER_DEFAULT_EFFORT` alongside it; both tiers may also share one model):
   - `CODEX_PARTNER_SOL_MODEL` (overrides `-Tier sol` model)
   - `CODEX_PARTNER_ASTRA_MODEL` (overrides `-Tier astra` model)
   - `CODEX_PARTNER_DEFAULT_EFFORT` (overrides default effort for tiers)
   - `CODEX_EXE_PATH` (optional explicit path to `codex.exe`, `codex.cmd`, or `.bat`)
   - `CODEX_PARTNER_USAGE_LOG` (custom JSONL ledger path, or `off` to disable logging)

   ```powershell
   # Paired example (e.g., mapping both tiers to models using "high" effort)
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_SOL_MODEL", "gpt-5.4-mini", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_ASTRA_MODEL", "gpt-5.4", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_DEFAULT_EFFORT", "high", "User")
   ```
3. **Direct bridge flags**: Pass `-Model <slug>` and/or `-ReasoningEffort <level>` directly to `codex-bridge.ps1` (explicit flags always take precedence over `-Tier` and environment variables).

---

## Repository Layout

```text
gemini-harness-gpt/
├── README.md                      # English documentation
├── README.zh-CN.md                # Simplified Chinese documentation
├── LICENSE                        # MIT License
├── install.ps1                    # One-command installer / updater / uninstaller
├── docs/
│   └── design-decisions.zh-CN.md  # Maintainer design rationale & skill upkeep notes (not installed)
├── skill/
│   ├── SKILL.md                   # Concise Antigravity global skill handbook
│   ├── references/
│   │   └── operations.md          # On-demand flags, preamble details, worktree wrap-up, and troubleshooting
│   └── scripts/
│       ├── codex-bridge.ps1       # Windows PowerShell 5.1+ streaming Codex bridge
│       └── codex-usage.ps1        # On-demand local token usage summary script
└── tests/
    └── codex-bridge.Tests.ps1     # Offline mock test suite (no API calls required)
```

---

## Running Offline Tests

The repository includes an offline mock test suite covering syntax, CLI argument construction, automatic sandbox-aware preambles (`-NoPreamble` and resume opt-out), UTF-8 / CJK stdin piping, streaming JSONL parsing, error handling, concurrency safety, timeouts, usage summaries, and installer behavior without calling live OpenAI endpoints. Automated test coverage runs under **Windows PowerShell 5.1** against mock CLI binaries (including argument-forwarding checks for `--worktree`):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-bridge.Tests.ps1
```

---

## Security & Privacy Notes

- **Credentials & sessions**: `codex-bridge.ps1` never stores credentials or edits `~/.codex/config.toml` or auth files; it reuses your existing local Codex login. Standard `codex exec` runs still save local session history under `~/.codex/` so `THREAD_ID` resumption works.
- **Local token ledger**: Usage records are written on a best-effort, silent basis to `$HOME\.gemini\codex-partner\usage.jsonl` (outside any project repo). Each entry stores only compact metadata — timestamp, project folder name, thread ID, model/effort, duration, and token deltas since the last logged baseline for that thread (never raw prompts or full local paths). Resumed calls without a prior logged baseline are reported separately in `codex-usage.ps1`, and the summary shows how many matched calls included usage counters (`with_usage`). Redirect the ledger via `-UsageLogPath` / `CODEX_PARTNER_USAGE_LOG` (keep it out of public repos) or disable it with `CODEX_PARTNER_USAGE_LOG=off` / `-NoUsageLog`. Uninstalling via `install.ps1 -Uninstall` preserves your ledger.
- **Safe installs & sandboxes**: `install.ps1` blocks root, home, and symlink/reparse targets and tracks all managed files via `.gemini-harness-gpt-managed` so upgrades and uninstalls never touch unrelated files. Resume calls (`-ThreadId`) reject `-Sandbox` to avoid false assumptions about permissions on an existing session; use `-Sandbox read-only` for exploration and audits.

---

## License

Released under the [MIT License](./LICENSE).
