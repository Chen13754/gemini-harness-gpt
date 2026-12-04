# Codex Partner — Operations Reference

Read this file on demand when you need full script flags, automatic preamble details, token usage queries, `-Worktree` delivery steps, failure recovery, Windows troubleshooting, or Light-Gemini mode details.

## 1. Script Flags & Environment Variables

Resolve scripts relative to the skill root (`./scripts/codex-bridge.ps1` and `./scripts/codex-usage.ps1`; default install location: `$HOME\.gemini\config\skills\codex-partner\scripts\`).

### `codex-bridge.ps1`

| Flag | Purpose |
| :--- | :--- |
| `-Tier sol\|astra` | Semantic tier (`gpt-6.2-sol` / `gpt-6.2-astra` by default, effort `xhigh`). |
| `-Model <slug>` | Explicit model override (takes precedence over `-Tier` and env vars). |
| `-ReasoningEffort <level>` | Override effort (`low`, `medium`, `high`, `xhigh`; `max`/`ultra` also accepted when the user explicitly asks). |
| `-WorkDir <dir>` | Working directory for Codex (defaults to `.`; always pass explicitly on new write sessions). |
| `-Sandbox read-only\|workspace-write` | Sandbox for **new** sessions only; rejected when `-ThreadId` is set. |
| `-ThreadId <id>` | Resume an existing thread serially (supports changing tier, model, or effort). |
| `-NoPreamble` | Skip the automatic new-session collaboration preamble (harmless no-op on `-ThreadId` resume; use `-PromptFile` when exact line endings matter). |
| `-TimeoutSeconds <int>` | Optional hard-kill ceiling in seconds (`0` = unlimited, default). Omit for normal/heavy jobs; set only when a strict cap is explicitly wanted. |
| `-Worktree` | Pass `--worktree` for isolated concurrent writes in a Git repo (**new** sessions only; rejected with `-ThreadId`). |
| `-Prompt <text>` / `-PromptFile <path>` | Prompt input alternatives to UTF-8 pipeline input (`@'...'@`). |
| `-CodexPath <path>` | Explicit path to `codex.exe`, `codex.cmd`, or `.bat`. |
| `-UsageLogPath <file>` / `-NoUsageLog` | Redirect or disable silent local token logging. |
| `-AsJson` | Emit machine-readable JSON instead of plain text. |

### Automatic New-Session Preamble

On every **new** session (`!$ThreadId`), unless `-NoPreamble` is passed, `codex-bridge.ps1` prepends a short sandbox-aware English header (separated by a blank line) that yields whenever the task prompt explicitly overrides it:
- **`read-only`**: Reply in English (quoting non-English source text only when needed); report concrete findings, verification, and any open decisions or genuine blockers rather than speculative caveats.
- **`workspace-write`**: Adds two rules — do not edit narrative or steering docs (`README`, `AGENTS.md`/`GEMINI.md`, design docs, experiment conclusions, or Chinese docs) unless explicitly asked, and stop only for a genuine blocker that makes the goal impossible or unsafe (otherwise adapt within scope until checks pass).
- **Resumed sessions (`-ThreadId`)**: Never prepend a preamble. Empty or whitespace-only prompts are still rejected before preamble injection.

**Permanent user overrides (environment variables)** — survive `install.ps1` upgrades:
- `CODEX_PARTNER_SOL_MODEL`, `CODEX_PARTNER_ASTRA_MODEL`
- `CODEX_PARTNER_DEFAULT_EFFORT`
- `CODEX_EXE_PATH`
- `CODEX_PARTNER_USAGE_LOG` (custom JSONL path, or `off` to disable logging)

### Common Invocation Patterns

```powershell
# L1 read-only recon (sol / read-only)
@'
Inspect repo layout and test entry points. Return paths and facts only.
'@ | & "<SKILL_DIR>\scripts\codex-bridge.ps1" -WorkDir "<PROJECT_DIR>" -Tier sol -Sandbox read-only

# Independent milestone review (fresh astra / read-only)
@'
Review the recent changes for real bugs, broken assumptions, or practical flaws. Report concrete findings with file/line evidence; skip speculative caveats.
'@ | & "<SKILL_DIR>\scripts\codex-bridge.ps1" -WorkDir "<PROJECT_DIR>" -Tier astra -Sandbox read-only

# Resume an existing thread serially (never pass -Sandbox)
@'
Follow-up fix list or escalation details.
'@ | & "<SKILL_DIR>\scripts\codex-bridge.ps1" -WorkDir "<PROJECT_DIR>" -ThreadId "<THREAD_ID>" -Tier astra
```

## 2. On-Demand Token Usage Queries (`codex-usage.ps1`)

`codex-bridge.ps1` silently appends one compact metadata record per run to `$HOME\.gemini\codex-partner\usage.jsonl` (never included in normal replies). Only run `codex-usage.ps1` when the user asks about Codex token spend:

```powershell
& "<SKILL_DIR>\scripts\codex-usage.ps1" -Period today
```

- `-Period today|week|month|all`: `week` and `month` cover the last 7 and 30 local calendar days including today.
- `-Last <int>`: show the N most recent matching runs (scans all dates unless `-Period` is also passed).
- Filters & output: `-Model <substr>`, `-Project <substr>`, `-ThreadId <id>`, `-UsageLogPath <file>`, `-AsJson`.
- **Reading the numbers**:
  - `codex-usage.ps1` reads only the local JSONL file (no network needed).
  - Delta totals reflect token growth since the last logged baseline for each thread (best-effort silent logging; skipped or unlogged intermediate runs fold into the next logged delta).
  - Resumed calls without a prior baseline are shown separately (`Unbaselined cumulative`) so they do not inflate delta totals, and `with_usage` shows how many matched calls reported usage counters.

## 3. Parallel `-Worktree` Delivery Loop

Even separate subdirectories inside one Git repo share `.git/index`, branch refs, and build outputs. For concurrent writes in the same repo:

1. **Isolate & report**: Launch each writer with `-Worktree` and require it to report its exact worktree path, branch/commit hash, and whether any changes remain uncommitted.
2. **Integrate once**: Gemini (who owns Git writes) integrates the finished worktree changes onto the target branch cleanly (or merges in sequence with user authorization).
3. **Verify & close fixes on the target tree**: Run the isolated read-only `astra` review and final tests against that integrated target tree. If accepted fixes are applied in a writer worktree, bring them back onto the target tree and re-verify before pushing from that single verified tree.

## 4. Timeouts, Failures & Safe Retries

- Run heavy Codex tasks asynchronously and **omit `-TimeoutSeconds`** by default (`0` = unlimited) so long `xhigh` builds or audits finish cleanly instead of being hard-killed near completion. Use the host runner's non-destructive notification timeout (e.g., 600–900s) to check in on progress, and only stop a task manually if workspace files and logs show a genuine stall (or pass `-TimeoutSeconds` when a strict cap is explicitly requested).
- Inspect both exit code/stderr and `STATUS`: PowerShell parameter-binding errors fail before `-AsJson` can emit JSON.
- `STATUS: ok` only confirms clean CLI exit — verify that the reply covers every done criterion and reported check from the brief (spot-check files yourself only if the report is inconsistent, missing a check, or touches critical/narrative surfaces).
- On `STATUS: error`, read `--- ERROR ---` and diagnose plainly.
- **Before retrying any write, install, or push** after a timeout, disconnect, empty reply, or cleanup error, inspect workspace and remote state first so you do not duplicate edits, commits, or pushes.

## 5. Windows Troubleshooting

- **Execution policy blocked (`Restricted`)**: Invoke scripts explicitly with process-level bypass:
  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<SKILL_DIR>\scripts\codex-usage.ps1" -Period today
  ```
- **`Codex was not found`**: Run outside sandboxed shell restrictions (AppX/WindowsApps discovery needs host access), or pass `-CodexPath` / set `CODEX_EXE_PATH` to `codex.exe`, `codex.cmd`, or `.bat`.
- **PowerShell 5.1 prompt quoting**: Always use single-quoted here-strings (`@'...'@`) or UTF-8 `-PromptFile`. Never pass Chinese or code prompts in inline `"..."` (expands `$vars`/backticks and breaks on Chinese curly quotes `“”`).
- **Sandbox / `.git/` / network blocks**: Prefer keeping dependencies inside the project (and on Windows, install shared runtimes such as Python in a system-wide directory like `C:\Program Files\` so Codex's elevated sandbox can access them). Codex's `workspace-write` sandbox locks `.git/` read-only and blocks outbound network calls — do not escalate `sol` to `astra` for these; Gemini runs Git writes (`git add`, `commit`, `checkout`, `push`) and single blocked commands (`gh`, external downloads) directly with user authorization and hands any needed result back.

## 6. Light-Gemini Mode Details

When the user switches to **Light-Gemini mode** (for example, pairing a lighter/faster Gemini model with `astra`):
- Gemini acts strictly as the user's intent organizer and plain-language translator.
- `astra` leads technical or research design and must propose **two contrasting options** — one clean/ambitious redesign and one minimal/pragmatic option — with concrete trade-offs.
- Translate every audit finding and open risk faithfully without filtering so the user makes the final decision.
