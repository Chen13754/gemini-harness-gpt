# Gemini Harness GPT

**English** | [简体中文](./README.zh-CN.md)

**Gemini Harness GPT** is a lightweight, zero-dependency Antigravity global skill + Windows PowerShell bridge that lets **Gemini act as your upper-level conversational window and orchestrator** while delegating heavy engineering, deep research, and independent code auditing to **OpenAI Codex (GPT)** — without you ever needing to switch windows or copy-paste between agents.

---

## Why This Architecture?

Most multi-agent templates assume a single smart planner micromanaging weak, cheap workers. Real-world daily workflows often look different:

- **Gemini** excels at broad creative ideation, high-level framing, and natural human-friendly communication — without flooding you with low-level technical noise.
- **OpenAI Codex (GPT)** excels at deep codebase navigation, strong autonomous engineering planning, implementation, debugging, testing, and rigorous auditing — and many users have generous Codex capacity alongside a tighter Gemini budget.

**Gemini Harness GPT** pairs their strengths into a **Triangular ("One Window, Dual Core") Architecture**:

```mermaid
flowchart TD
    U["User (Single Chat Window)"] <--> G["Gemini in Antigravity\nIdeation · Human-Facing Docs · Routing"]
    G -->|"4-Part Handoff Contract\n(via codex-bridge.ps1)"| A["Codex Tier: astra (xhigh)\nCoding (Rich default) · Research · Hard Bugs · Audits"]
    G -->|"4-Part Handoff Contract\n(via codex-bridge.ps1)"| S["Codex Tier: sol (xhigh)\nEnv Setup · Downloads · Git · Checks (+ Routine Code in Saver)"]
    A -.->|"Milestone Complete -> Fresh Isolated Read-Only Session"| A2["Fresh Read-Only astra\nIndependent Audit"]
    S -.->|"Milestone Complete / Escalation"| A
    S -->|"Compact Reply + THREAD_ID"| G
    A -->|"Compact Reply + THREAD_ID"| G
    A2 -->|"Compact Findings"| G
```

### Key Features

- **On-Demand Global Skill, Persistent Per Conversation**: Inactive by default (near-zero context overhead). Say *"Enable Codex partner"* / *"开启 Codex 协作"* in any project conversation, and it stays active for that entire chat until you turn it off.
- **3-Layer Task Spectrum + Two Quota Modes (Rich vs. Saver)**: Tasks are routed by two objective criteria — **ambiguity** and **subtle-bug risk** (not line count) — and switching modes simply slides one cutoff line:
  - **L1 Mechanical / Deterministic** (always `sol`): repo structure recon, boilerplate/bulk renames, workspace setup, local Git/file ops, running tests/lint/privacy scans, factual notes.
  - **L2 Standard Engineering** (`astra` in **Rich mode [default]**; `sol` in **Saver mode**): routine feature modules, standard refactors, module unit tests, applying clear audit fix lists.
  - **L3 High-Ambiguity / Subtle-Risk** (always `astra`): research validation, data analysis/metrics, tricky root-cause bugs, core algorithms/concurrency/security, and isolated milestone audits.
- **Upfront Default Reporting & Flexible Design Modes (Strong vs. Light Gemini)**: On first activation in a chat, Gemini briefly states the active modes, models, and reasoning effort so you can override anytime.
  - **Strong-Gemini mode (default)**: For major architecture or novel research plans, Gemini co-designs the ideal direction with you first, then asks `astra` to red-team for fatal flaws (allowing a concise alternative if a clearly superior route exists), presenting *real blockers* vs. *conservative preferences* transparently for your call.
  - **Light-Gemini mode (switchable in chat)**: Ideal when pairing a lighter/faster Gemini model with `astra` — Gemini stays purely your intent organizer and plain-language translator while `astra` leads design with **two contrasting options (ambitious/clean vs. minimal/pragmatic)** and unfiltered, plain-language risk reporting.
- **Token-Lean Bridge (`codex-bridge.ps1`)**:
  - Automatically discovers `codex.exe` (including Microsoft Store / WindowsApps desktop installations across auto-updates) as well as npm-installed `codex.cmd` shims, with no hardcoded paths.
  - Streams and parses `codex exec --json` internally so massive tool-call logs never bloat Gemini's context window — returning only `STATUS`, `THREAD_ID`, `MODEL`, `EFFORT`, `EXIT_CODE`, and the concise final reply (or a bounded error summary).
  - Solves Windows PowerShell 5.1 non-TTY stdin blocking and UTF-8 / CJK encoding pitfalls cleanly.
  - Supports explicit `THREAD_ID` resumption, mid-thread model/effort switching, optional `-TimeoutSeconds` with process-tree cleanup, and safe concurrent invocations.
  - **Silent Local Token Ledger & On-Demand Query (`codex-usage.ps1`)**: Appends one compact JSONL record per Codex run (model, effort, duration, input/cached/output/reasoning tokens) to `$HOME\.gemini\codex-partner\usage.jsonl` without polluting Gemini's context. Whenever you're curious, ask Gemini *"How many Codex tokens did we use today?"* or run `codex-usage.ps1` directly.
- **Isolated Milestone Audits**: When a module or milestone finishes (whether built by `astra` or `sol`), Gemini spins up a **fresh read-only `astra` session** (isolated context, avoiding self-confirmation bias) to audit for bugs, edge cases, and security issues.
- **Safe Multi-Lane Parallelism**: Run read-only analysis, audits, and implementation in parallel — or isolate concurrent writers using Codex's native `--worktree` flag.

---

## Prerequisites

1. **Windows 10 / 11** with Windows PowerShell 5.1+ (built-in) or PowerShell 7+.
2. **Antigravity** (uses global skills from `~/.gemini/config/skills/`).
3. **OpenAI Codex Desktop App** (WindowsApps installation) **or Codex CLI** already signed in with your ChatGPT account or OpenAI API key.
   - No extra OpenAI API key is required if your Codex Desktop App / CLI is already signed in.

---

## Quick Start

### 1. Clone & Install

```powershell
git clone https://github.com/Chen13754/gemini-harness-gpt.git
cd gemini-harness-gpt
.\install.ps1
```

`install.ps1` copies `skill/` into `$HOME\.gemini\config\skills\codex-partner\` (writing a lightweight ownership marker so future updates overwrite smoothly while protecting unrelated directories; pass `-Force` if replacing an existing unmanaged copy).

To update later after pulling new changes, simply re-run `.\install.ps1`. To remove it, run `.\install.ps1 -Uninstall`.

> **Tip (`codex` not found?)**: If auto-discovery fails in a restricted shell or you use a custom install location, set `CODEX_EXE_PATH` to your `codex.exe` (or `codex.cmd` / `.bat`) path, e.g. `$env:CODEX_EXE_PATH = "C:\path\to\codex.exe"`.

### 2. Activate in Any Antigravity Conversation

Open any project in Antigravity and say:

> *"Enable Codex collaboration"* (or *"开启 Codex 协作"*)

Gemini will load `codex-partner`, briefly announce the active default models & reasoning effort, and coordinate Codex behind the scenes for the rest of the conversation.

---

## Model & Reasoning Effort Customization

Out of the box, the two semantic tiers map to:

| Tier (`-Tier`) | Default Model | Default Effort | Rich Mode (Default) | Saver Mode (Quota-Tight) |
| :--- | :--- | :--- | :--- | :--- |
| `astra` | `gpt-6.2-astra` | `xhigh` | **L2 + L3**: Standard engineering, module tests, audit fixes, research, data analysis, subtle/hard bugs, isolated audits | **L3 only**: High-ambiguity or subtle-risk work (research, data/metrics, core algorithms/concurrency/security, hard bugs, isolated audits) |
| `sol` | `gpt-6.2-sol` | `xhigh` | **L1 only**: Structure recon, boilerplate/bulk renames, workspace setup, local Git/file ops, running checks/scans | **L1 + L2**: All L1 mechanical work **plus** routine feature modules, standard refactors, module tests, and explicit audit fixes |

You can customize modes and models in **three ways**:

1. **In chat (easiest)**: Just tell Gemini *"Switch to Saver mode"*, *"Switch to Light-Gemini mode"*, *"Use `o3` with `high` for this session"*, or *"Change my default `sol` and `astra` models to ..."*.
2. **Via environment variables** (applies globally without editing scripts — when switching to a model that does not support `xhigh`, set `CODEX_PARTNER_DEFAULT_EFFORT` together with your model; both tiers can also point to the same model):
   - `CODEX_PARTNER_SOL_MODEL` (overrides `-Tier sol` model)
   - `CODEX_PARTNER_ASTRA_MODEL` (overrides `-Tier astra` model)
   - `CODEX_PARTNER_DEFAULT_EFFORT` (overrides default effort for tiers; `low`, `medium`, `high`, or `xhigh`)
   - `CODEX_EXE_PATH` (optional explicit path to `codex.exe`, `codex.cmd`, or `.bat`)
   - `CODEX_PARTNER_USAGE_LOG` (optional custom path for the local usage JSONL ledger, or set to `off` to disable logging)

   ```powershell
   # Paired example (e.g., mapping both tiers to a model using "high" effort)
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_SOL_MODEL", "gpt-5.4-mini", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_ASTRA_MODEL", "gpt-5.4", "User")
   [Environment]::SetEnvironmentVariable("CODEX_PARTNER_DEFAULT_EFFORT", "high", "User")
   ```
3. **Direct bridge flags**: Pass `-Model <slug>` and/or `-ReasoningEffort <level>` directly to `codex-bridge.ps1` (explicit flags always take precedence over `-Tier` and environment variables).

---

## Repository Layout

```text
gemini-harness-gpt/
├── README.md                    # English documentation
├── README.zh-CN.md              # Simplified Chinese documentation
├── LICENSE                      # MIT License
├── install.ps1                  # One-command installer / updater / uninstaller
├── skill/
│   ├── SKILL.md                 # Antigravity global skill handbook
│   └── scripts/
│       ├── codex-bridge.ps1     # Windows PowerShell 5.1+ streaming Codex bridge
│       └── codex-usage.ps1      # On-demand local token usage summary tool
└── tests/
    └── codex-bridge.Tests.ps1   # Offline mock test suite (no API calls required)
```

---

## Running Offline Tests

The repository includes an offline mock test suite that verifies syntax, CLI argument construction, UTF-8 / CJK stdin piping, streaming JSONL parsing, error boundaries, concurrency safety, timeouts, and installer behavior without hitting live OpenAI endpoints:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\codex-bridge.Tests.ps1
```

---

## Security & Privacy Notes

- `codex-bridge.ps1` never stores credentials or edits `~/.codex/config.toml` or auth files; it reuses your existing local Codex login. Note that standard `codex exec` runs persist local session history under `~/.codex/` so `THREAD_ID` resumption works.
- By default, local token usage logs are written to `$HOME\.gemini\codex-partner\usage.jsonl` (outside any project repository) and store only compact per-call metadata (timestamp, project folder name, thread ID, model/effort, duration, and per-call delta tokens whenever a thread baseline exists — unbaselined resumed calls are listed separately in `codex-usage.ps1` so daily totals are never inflated; raw prompts and full local paths are never stored). You can redirect the log via `-UsageLogPath` / `CODEX_PARTNER_USAGE_LOG` (avoid pointing it inside a public Git repo) or disable it with `CODEX_PARTNER_USAGE_LOG=off` / `-NoUsageLog`. Uninstalling the skill via `install.ps1 -Uninstall` preserves your historical ledger.
- `install.ps1` guards against root/home/symlink paths and tracks ownership via a marker file so uninstall and updates will not overwrite or delete unrelated files.
- Resume calls (`-ThreadId`) explicitly reject `-Sandbox` to prevent accidental false assumptions about read-only permissions on a writable session.
- Always review sensitive repositories before running `workspace-write` delegations, and use `-Sandbox read-only` for audits and exploration.

---

## License

Released under the [MIT License](./LICENSE).
