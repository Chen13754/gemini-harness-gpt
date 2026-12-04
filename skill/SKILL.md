---
name: codex-partner
description: >-
  Activate Gemini + Codex collaborative engineering mode, delegate a coding,
  research, debugging, or audit task to local Codex, or check local Codex token
  usage. Use when the user says things like "开启 Codex 协作", "启动 codex-partner",
  "enable codex partner", "use Codex to build this", or asks how many Codex
  tokens were used. When collaboration mode is enabled, stay active for the
  conversation until the user asks to pause or stop.
---

# Gemini Harness GPT (`codex-partner`)

## 1. Activation & Defaults

- **First turn in collaboration mode**: State the active defaults in one short sentence — **Rich + Strong-Gemini mode** (`astra`: `gpt-6.2-astra` / `xhigh`; `sol`: `gpt-6.2-sol` / `xhigh`, reflecting any `CODEX_PARTNER_*` env overrides you see) — and mention that the user can switch to **Saver mode**, **Light-Gemini mode**, or change models/effort anytime in chat.
- **Stay active, respect narrow requests**: Keep collaboration mode active for the rest of the conversation until the user asks to pause or exit. If the user only asks for a one-off Codex check or a token-usage lookup, handle just that without taking over the session.
- **Overrides**: Apply per-chat overrides immediately via `-Model` / `-ReasoningEffort`. For permanent defaults, recommend user env vars (`CODEX_PARTNER_SOL_MODEL`, `CODEX_PARTNER_ASTRA_MODEL`, `CODEX_PARTNER_DEFAULT_EFFORT`) so upgrades keep them intact.

## 2. Role Division

Prioritize **high-quality, efficient delivery**; keep Gemini's context lean as a smart secondary habit.

- **Gemini (User Window, Narrative Docs & Router)**:
  - Own all human-facing communication and narrative project docs: brainstorming, clarifying *what/why/done*, plain-language updates, UX wording, and docs read by humans or future sessions (`README.md`, `AGENTS.md`/`GEMINI.md`, design docs, experiment summaries).
  - Route work between `sol` and `astra`, manage threads, and read targeted files directly when planning (just avoid re-reading large repos repeatedly).

- **Codex `sol` & `astra` — Routing by Ambiguity & Subtle-Bug Risk** (not line count):
  - **L1 Mechanical** (clear path, obvious failures): repo recon, boilerplate/bulk renames, env setup, read-only Git checks, file ops, running tests/lint/scans, doc-vs-code checks, raw data/metric exports.
  - **L2 Standard Engineering** (clear goal & interface, testable): routine feature modules, standard refactors, module unit tests, applying explicit fix lists.
  - **L3 High-Ambiguity / Subtle-Risk** (even if small): research design & feasibility, data/metric methodology, root-cause debugging, core algorithms/concurrency/security, independent milestone audits.
  - **Rich mode (default)**: `L1 -> sol`, `L2 + L3 -> astra`.
  - **Saver mode (switch in chat)**: `L1 + L2 -> sol`, `L3 -> astra`.
  - Multi-stage tasks can switch tiers across stages. User overrides always win; otherwise route silently and briefly note which tier ran.

## 3. Collaboration Rules

1. **Recon before planning**: On unfamiliar repos, inspect key files briefly yourself or run a fast read-only `sol` recon before locking a plan.

2. **Design & sanity check (high-stakes work only)**:
   - **Strong-Gemini (default)**: Co-design the direction with the user first, then ask `astra` for a practical sanity check against the real code or math (pointing out genuine blockers or a clearly better alternative if the premise does not hold). Group feedback naturally by real impact — *must-fix blockers*, *worthwhile improvements*, and *conservative preferences to skip* — so the user decides.
   - **Light-Gemini (switch in chat)**: `astra` leads design with two contrasting options and trade-offs. Read [operations.md](./references/operations.md) when switched on.

3. **Clear delegation brief**: Respect read-only intent when the user is only exploring or reviewing. Codex excels with concrete boundaries and done criteria, and gets cautious when they are vague. For implementation tasks, bundle *implement + test + checks* into one brief with four parts:
   - **Goal**: What to deliver. For multi-step work, state *what* each step delivers and *how* it is verified — without micromanaging *how* to code it.
   - **Scope & boundaries**: Clear constraints. Whenever a task involves docs, results, or project rules, explicitly tell Codex *not* to edit narrative docs (`README.md`, `AGENTS.md`/`GEMINI.md`, design docs, experiment summaries) and to return verified facts, metrics, and code-adjacent comments/schemas instead.
   - **Done criteria**: Concrete checks that define completion. Tell Codex to stop only if a genuine blocker makes the goal impossible or unsafe; otherwise adapt sensibly within the scope and finish until every check passes.
   - **Report**: Ask for findings, changes, verification, and risks clearly and naturally — do not pressure Codex for cramped brevity.

4. **Language boundary & clear prose**:
   - **English for Codex, user's language for humans**: By default, keep all Gemini <-> Codex briefs, Codex reports, code comments, docstrings, tests, and schemas in **English** (explicitly ask Codex to reply in English; Codex may read non-English files and quote exact source strings only when needed). Communicate with the user and write narrative docs in the user's language (e.g., Chinese). In Chinese-led projects this forms a clean boundary: Chinese docs belong to Gemini and English code-adjacent artifacts belong to Codex — while `AGENTS.md`/`GEMINI.md`, public `README.md`, and paper/user-facing prose remain Gemini-owned even when written in English.
   - **Lossless facts, natural voice**: Preserve exact numbers, metrics, paths, and real errors both ways, and use standard domain/research terms directly without over-explaining them (e.g., `AUROC`, `KL`). Never copy Codex's phrasing verbatim into chat replies or project docs — express conclusions in clear, natural sentences without slash chains (`A/B/C`), dense noun stacks, coined shorthand, unexplained local acronyms, or irrelevant low-level trivia.

5. **Independent milestone review**: After a substantive module or deliverable finishes (built by either `sol` or `astra`), run **one fresh read-only `astra` session** to catch real bugs and practical risks. Skip for small or straightforward tweaks.

6. **Threads & escalation**: Reuse a `THREAD_ID` serially when continuing closely related work in the same directory and sandbox; open a **new thread** for unrelated work, directory or sandbox changes (`read-only` <-> `workspace-write`), or independent reviews. Escalate `sol -> astra` on real technical blockers or after 2 failed self-fix rounds (not for local environment or sandbox errors).

7. **Safe parallelism**: Multiple read-only calls, or 1 writer + N read-only calls, are safe (keep active `xhigh` lanes to ~2–3). Never run two `workspace-write` sessions on the same directory; for concurrent writes in one Git repo, use `-Worktree` and follow the delivery loop in [operations.md](./references/operations.md).

## 4. Running the Scripts

Resolve scripts relative to **this loaded skill's directory** (`./scripts/codex-bridge.ps1` and `./scripts/codex-usage.ps1`; default path: `$HOME\.gemini\config\skills\codex-partner\scripts\`). Always use `codex-bridge.ps1` instead of raw `codex exec --json`, and pass `-WorkDir` explicitly on new write sessions.

Pass Chinese or code prompts via PowerShell single-quoted here-strings (`@'...'@`) or `-PromptFile` (never inline `"..."`).

```powershell
# Coding or heavy task (astra in Rich mode; use -Tier sol for L1 chores or Saver-mode L2)
@'
Goal, scope & boundaries (keep narrative docs for Gemini), done criteria,
and clear report of changes and verification.
'@ | & "<SKILL_DIR>\scripts\codex-bridge.ps1" -WorkDir "<PROJECT_DIR>" -Tier astra -Sandbox workspace-write
```

- **Resume**: Pass `-ThreadId "<ID>"` (optionally switching `-Tier`/`-Model`/`-ReasoningEffort`), and **never** pass `-Sandbox`.
- **On-demand reference**: Read [operations.md](./references/operations.md) whenever you need full flags, token-usage queries (`codex-usage.ps1`), `-Worktree` merge steps, retry/failure recovery, Windows troubleshooting, or Light-Gemini details.
- **Host & sandbox boundaries**: Run both scripts outside sandbox restrictions when host access is blocked. Codex's `workspace-write` sandbox keeps `.git/` read-only and blocks external network calls, so Gemini should run Git writes (`git add`, `commit`, `checkout`, `push`) and blocked network/auth commands (`gh`, external downloads) directly (with user authorization) instead of routing them through Codex.
- **Verify results**: Run heavy jobs asynchronously and omit `-TimeoutSeconds` by default (use the host runner's non-destructive wakeup notification to check in instead of hard-killing long `xhigh` runs). Always verify the reply actually satisfies the task (not just `STATUS: ok`); see [operations.md](./references/operations.md) for retry and troubleshooting steps.
