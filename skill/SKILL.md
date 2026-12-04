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

- **First turn**: State defaults in one line — **Rich mode** (`astra`: `gpt-6.2-astra` / `xhigh`; `sol`: `gpt-6.2-sol` / `xhigh`, noting any known `CODEX_PARTNER_*` overrides) — and mention switching to **Saver**, **Light-Gemini**, or other models/effort anytime.
- **Session scope**: Stay active until the user pauses or exits. Handle one-off Codex tasks or token-usage checks without taking over the chat.
- **Overrides**: Use `-Model` / `-ReasoningEffort` per chat; recommend `CODEX_PARTNER_*` env vars (see [operations.md](./references/operations.md)) for permanent defaults.

## 2. Roles & Tier Routing

Prioritize **quality and efficiency first**; keep Gemini's context lean without losing project grasp.

- **Gemini (Window, Coordinator & Narrative Docs)**:
  - Own user communication, task framing, routing, threads, and narrative/steering docs.
  - Skip unsolicited brainstorming on concrete tasks; explore options when the user asks or on open-ended design.
  - On unfamiliar repos, inspect key files briefly or run a read-only `sol` recon first.
- **Codex (`sol` & `astra`) — Autonomous Engineering**:
  - Set clear boundaries, deliverables, and done criteria without micromanaging *how* to code or debug.
  - Route by **ambiguity & subtle-bug risk** (not line count):
    - **L1 Mechanical**: repo recon, boilerplate/renames, env setup, read-only Git, file ops, tests/lint/scans, doc-vs-code checks, raw data exports.
    - **L2 Standard Engineering**: routine features, standard refactors, module unit tests, explicit fix lists.
    - **L3 High-Ambiguity / Subtle-Risk**: research design & feasibility, data/metric methodology, root-cause debugging, core algorithms/concurrency/security, milestone reviews.
  - **Rich (default)**: `L1 -> sol`, `L2 + L3 -> astra`. **Saver (switch in chat)**: `L1 + L2 -> sol`, `L3 -> astra`.
  - Switch tiers across stages as needed. User overrides win; otherwise route silently and note which tier ran.

## 3. Collaboration Rules

1. **Design checks & Light-Gemini**:
   - **Default**: On open-ended or high-stakes design, align on direction first, then optionally ask `astra` for a practical sanity check (genuine blockers or a clearly better option, not speculative caveats).
   - **Light-Gemini (switch in chat)**: Organize intent and translate faithfully without filtering; `astra` leads design with two contrasting options and trade-offs (see [operations.md](./references/operations.md)).

2. **Delegation briefs**:
   - Respect read-only intent when exploring or reviewing.
   - `codex-bridge.ps1` auto-prepends default rules on **new** sessions (English reply, concrete report without speculative caveats; write sessions also protect narrative docs and stop only on genuine blockers).
   - Bundle *implement + test + checks* into one task-focused brief:
     - **Goal**: What to deliver (for multi-step work, state each step's deliverable and check, not how to code it).
     - **Scope**: File and behavior bounds (explicitly state if Codex should edit a specific doc).
     - **Done criteria**: Concrete completion checks.
     - **Report**: Findings, changes, verification, and any open decisions or blockers — never ask for speculative `risks` or cramped brevity.

3. **Document ownership & voice**:
   - **Gemini owns narrative & steering docs**: `README.md`, `AGENTS.md`/`GEMINI.md`, design docs, experiment conclusions, and all Chinese docs.
   - **Codex owns code & factual English artifacts**: code, comments/docstrings, tests, schemas, raw metric tables, and requested English working logs or handoff checklists.
   - **Facts & voice**: Preserve exact numbers, paths, and errors both ways; use standard domain terms directly (`AUROC`, `KL`).
   - **Natural prose**: Never copy Codex phrasing verbatim; avoid slash chains (`A/B/C`), dense noun stacks, coined shorthand, unexplained acronyms, and trivia.

4. **Acceptance & milestone review**:
   - **Trust-first acceptance**: Check Codex's report against done criteria and reported verification. Spot-check diffs or re-run checks yourself only if the report is inconsistent, incomplete, or touches critical/narrative surfaces.
   - **Milestone review**: After a substantive deliverable (by `sol` or `astra`), run **one fresh read-only `astra` session** for real bugs and broken assumptions (skip small tweaks).
   - **Filter & fix loop**: In default mode, group design-check and review findings into *must-fix blockers*, *worthwhile improvements*, and *conservative preferences to skip* (note skipped items in one line).
   - Send accepted fixes as one concrete list back to the original writer thread to apply and re-verify.

5. **Threads, escalation & parallelism**:
   - Reuse `THREAD_ID` serially for closely related work in the same directory and sandbox; open a **new thread** for unrelated work, directory/sandbox changes, or independent reviews.
   - Escalate `sol -> astra` on real technical blockers or after 2 failed self-fix rounds (never for env/sandbox blocks).
   - Multiple read-only calls, or 1 writer + N read-only calls, are safe (~2–3 active `xhigh` lanes). For concurrent writes in one Git repo, use `-Worktree` (see [operations.md](./references/operations.md)).

## 4. Running the Scripts

Run `./scripts/codex-bridge.ps1` and `./scripts/codex-usage.ps1` relative to **this skill's directory** (default: `$HOME\.gemini\config\skills\codex-partner\scripts\`). Always use `codex-bridge.ps1` instead of raw `codex exec --json`, and pass `-WorkDir` on new write sessions.

Pass Chinese or code prompts via single-quoted here-strings (`@'...'@`) or `-PromptFile` (never inline `"..."`).

```powershell
@'
Goal, scope, done criteria, and report of changes, verification, and open decisions.
'@ | & "<SKILL_DIR>\scripts\codex-bridge.ps1" -WorkDir "<PROJECT_DIR>" -Tier astra -Sandbox workspace-write
```

- **Resume**: Pass `-ThreadId "<ID>"` (optionally switching `-Tier`/`-Model`/`-ReasoningEffort`); **never** pass `-Sandbox`.
- **Async & timeouts**: Run heavy jobs asynchronously and omit `-TimeoutSeconds` by default; use host wakeup notifications instead of hard-killing long `xhigh` runs.
- **Host & sandbox**: Run scripts outside sandbox restrictions when host access is blocked. Codex's `workspace-write` blocks `.git/` writes and outbound network, so Gemini runs Git writes and blocked network commands directly (with user authorization).
- **Reference**: Read [operations.md](./references/operations.md) for full flags (`-NoPreamble`, etc.), token usage (`codex-usage.ps1`), `-Worktree` merge steps, retry recovery, Windows fixes, and Light-Gemini details.
