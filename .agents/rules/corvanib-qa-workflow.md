---
trigger: model_decision
description: Enforce the Corvanib autonomous QA verifier worker in /swarm runs and the never-fix-the-same-bug-twice regression rule on experimental.
---

# Corvanib QA Workflow (`experimental`)

## 1. Autonomous QA Verifier in `/swarm` Runs

Whenever spinning up a `/swarm` to implement a feature or fix a bug on `experimental`, include a dedicated `qa` verifier worker with `workspace: "inherit"` that follows [`.agents/skills/corvanib-qa/SKILL.md`](../skills/corvanib-qa/SKILL.md):

- **Single desktop controller**: Only the `qa` worker drives macOS UI via `cua-driver` (one controller at a time).
- **Target dev build only**: Build and launch `Corvanib (dev)` (`com.bonusobjective.murmur.dev`) via `Packaging/qa-preflight.sh build` (runs `python3 Packaging/l10n.py check`, `swift test`, and `./Packaging/dev.sh`). Leave release `Corvanib` untouched.
- **Verify end-to-end**: Execute the 5-check Golden Smoke Suite plus any relevant checks under `## Regression Checks` in `.agents/skills/corvanib-qa/SKILL.md`, and restore any modified settings, companion position, or temporary test artifacts afterward.
- **Failure loop**: On any failure, capture a fresh screenshot and the last 50 lines of `~/Library/Logs/Corvanib (dev)/corvanib.log`, and bounce the exact failure report (`Check`, `Expected`, `Actual`, screenshot path, log excerpt) directly back to the owning coder worker. Re-run after fixes.
- **Green gate**: Notify the user or `@coordinator` only when the build, `swift test`, `python3 Packaging/l10n.py check`, and the 5-check Golden Smoke Suite (+ applicable regression checks) are all green (or when blocked by missing system permissions / out-of-scope pre-existing failures).

## 2. Never Fix the Same Bug Twice

Every UI bug-fix PR on `experimental` must append a concise 3-line regression check under `## Regression Checks` in `.agents/skills/corvanib-qa/SKILL.md`:

```markdown
- **<Bug / Issue Title>**
  - **Trigger:** <Minimal deterministic step using AX IDs or `Packaging/qa-preflight.sh`>
  - **Assert:** <Binary PASS/FAIL condition on AX state, focus, pixels, or `crash-check`>
  - **Cleanup:** <Restore settings/position and delete temporary notes/files>
```
