---
name: corvanib-qa
description: Run autonomous macOS GUI QA against Corvanib (dev) using cua-driver and Packaging/qa-preflight.sh. Use when verifying features, fixes, or releases on the experimental branch via the 5-check Golden Smoke Suite, failure-capture loop, or Regression Checks.
---

# Corvanib Autonomous GUI QA

Run deterministic, binary PASS/FAIL macOS GUI verification against `Corvanib (dev)` (`com.bonusobjective.murmur.dev`) using `cua-driver` and `Packaging/qa-preflight.sh`.

## Shared Accessibility & Debug Contract

Use these identifiers, titles, values, notifications, and script subcommands verbatim:

- **Target app**: `Corvanib (dev)` (`com.bonusobjective.murmur.dev`). Leave release `Corvanib` untouched.
- **Status bar item button**: `"corvanib-menubar-item"`
- **Menu bar popover panel**: `"corvanib-menubar-popover"`
- **Menu bar rows**: `"menu-row-talon"`, `"menu-row-quill"`, `"menu-row-settings"`, `"menu-row-paste-last"`
- **Talon capture overlay panel**: `"talon-capture-overlay"` (title `"Talon Capture Overlay"`)
- **Talon capture overlay HUD mode**: `"talon-hud-mode"` with value `"region"`, `"window"`, `"scrolling"`
- **Talon editor window**: `"talon"` + accessibility element `"talon-capture-dimensions"` with value `"<pixelW>x<pixelH>@<scale>x;logical=<logicalW>x<logicalH>"`
- **Quill window**: `"quill"` + editor `NSTextView` `"quill-markdown-editor"`
- **Floating Companion panel**: `"corvanib-floater"` (title `"Corvanib Companion"`)
- **Floating Companion state**: `"corvanib-floater-state"` with value `"phase=<phaseName>,dragging=<bool>,celebrating=<bool>"`
- **Debug paste notification**: `com.bonusobjective.murmur.dev.qa.triggerPaste` (posted via `DistributedNotificationCenter`, `#if DEBUG` only)
- **Diagnostic log**: `~/Library/Logs/Corvanib (dev)/corvanib.log`
- **Crash reports**: `~/Library/Logs/DiagnosticReports/`
- **Preflight script**: `Packaging/qa-preflight.sh` with subcommands:
  - `Packaging/qa-preflight.sh build` (runs `python3 Packaging/l10n.py check`, `swift test`, `./Packaging/dev.sh`; waits up to 10s for `Corvanib (dev)` PID; prints `QA_START_EPOCH=<unix_ts>` and `DEV_PID=<pid>`)
  - `Packaging/qa-preflight.sh crash-check --since <epoch> [--pid <pid>]` (checks PID alive/unchanged, scans `~/Library/Logs/DiagnosticReports/` for `Corvanib*.ips`/`.crash` newer than `<epoch>`, scans `~/Library/Logs/Corvanib (dev)/corvanib.log` for `[crash]` lines after `<epoch>`, allowing at most one expected `previous session did not end cleanly (` restart marker from the initial `---- session start:` caused by `./Packaging/dev.sh`)
  - `Packaging/qa-preflight.sh trigger-paste` (posts `com.bonusobjective.murmur.dev.qa.triggerPaste` via `DistributedNotificationCenter`)

> Note: Non-visual state/mode/dimension elements (`talon-hud-mode`, `talon-capture-dimensions`, `corvanib-floater-state`) must render as `Text(verbatim:)` (`AXStaticText`, e.g. 1×1 with `opacity(0.01)` and `.allowsHitTesting(false)`), not `Color.clear` (`AXUnknown`), so `cua-driver` preserves both identifier and value in `get_window_state`.

## 1. Preflight

1. **Check `cua-driver` health and permissions**:
   - Run `cua-driver status` and `cua-driver permissions status`.
   - If macOS Accessibility or Screen Recording permission is missing or denied for `cua-driver`, stop immediately and report blocked with the exact status output. Never alter system privacy/security settings.
2. **Enforce single-controller desktop rule**:
   - Only **one** `cua-driver` controller may drive the shared macOS desktop at a time. Distinct sessions or cursors do not isolate window focus, keyboard input, or application state.
3. **Lock target to dev channel**:
   - Target `Corvanib (dev)` (`com.bonusobjective.murmur.dev`) exclusively. Never quit, toggle, or edit release `Corvanib`.
4. **Capture run markers**:
   - Record `QA_START_EPOCH` and `DEV_PID` printed by `Packaging/qa-preflight.sh build` (Check 1) and pass both into `crash-check` (Check 5).
5. **Operate narrowly with `cua-driver`**:
   - Prefer targeted `get_window_state` reads with `query`, act via fresh returned `element_token` (`<snapshot_id>:N`), use `since:"latest"` for diffs, batch known actions with `run_steps` (`observe:{}`), and call `end_session` when finished (never `cua-driver stop` on a shared daemon).
   - Store verification and failure screenshots under `<appDataDir>/brain/<conversation-id>/` (never in the repository).

## 2. The 5-Check Golden Smoke Suite

Every check has binary **PASS / FAIL** criteria. Note any initial setting values or floater coordinates before changing them so you restore exact prior state when finished.

### Check 1 — Build & Unit Tests (`experimental`)

- **Run**: `Packaging/qa-preflight.sh build` (runs `python3 Packaging/l10n.py check`, `swift test`, and `./Packaging/dev.sh`).
- **Capture**: Record `QA_START_EPOCH=<unix_ts>` and `DEV_PID=<pid>` from stdout.
- **Verify**: Call `cua-driver list_windows({pid: DEV_PID})` (and/or confirm `corvanib-menubar-item` is observable). Note: `cua-driver list_apps` excludes `.accessory` apps launched outside `/Applications` (such as `build/DerivedData-dev/.../Corvanib (dev).app`), so do **not** treat absence from `list_apps` as a failure.
- **PASS**: Script exits `0`, prints non-empty `QA_START_EPOCH` and `DEV_PID`, and `cua-driver list_windows({pid: DEV_PID})` succeeds (with `corvanib-menubar-item` reachable).
- **FAIL**: Non-zero exit, missing/empty `QA_START_EPOCH` or `DEV_PID`, or `list_windows({pid: DEV_PID})` cannot find the dev process/status item.

### Check 2 — Talon Focus & Retina Capture Quality

- **Setup**: Ensure `moduleTalonEnabled` is `true` (if off, open Settings via `corvanib-menubar-item` → `menu-row-settings` → `Modules` and enable `Talon`; record prior state to restore). Hide Cua Driver's agent cursor overlay before clicking a target window so the overlay doesn't interfere with capture.
- **Trigger**: Start Talon via the configured global shortcut (if bound) or by clicking `corvanib-menubar-item` → `menu-row-talon`.
- **Verify**:
  1. Assert `talon-capture-overlay` (title `"Talon Capture Overlay"`) appears and takes focus within **2s**. Note: the overlay panel uses `panel.sharingType = .none`, so it is intentionally invisible in ScreenCaptureKit screenshots — verify it via the AX tree (`get_window_state`), not pixels.
  2. Send `Space` → assert `talon-hud-mode` accessibility value is `"window"`.
  3. Click a visible window → assert `talon` editor window appears within **3s**.
  4. Read `talon-capture-dimensions` value (`"<pixelW>x<pixelH>@<scale>x;logical=<logicalW>x<logicalH>"`) and parse `pixelW`, `pixelH`, `scale`, `logicalW`, `logicalH`.
  5. Assert `pixelW > 0 && pixelH > 0`.
  6. On Retina (`backingScaleFactor >= 2`), assert `scale >= 2.0 && pixelW >= logicalW * 1.9`.
  7. *(Optional extra)* Save the capture once, verify dimensions with `sips -g pixelWidth -g pixelHeight <path>`, then delete the temporary PNG.
- **Cleanup**: Close the editor (`Cmd+W`). Restore `moduleTalonEnabled` if changed.
- **PASS**: All assertions hold within timeouts.
- **FAIL**: Overlay missing/unfocused after 2s, `talon-hud-mode != "window"`, editor missing after 3s, missing/malformed `talon-capture-dimensions`, or Retina resolution check fails.

### Check 3 — Quill Menu Bar Focus & Typing

- **Setup**: Ensure `moduleQuillEnabled` is `true` (if off, enable `Quill` via Settings → `Labs`; record prior state to restore).
- **Trigger**: Click `corvanib-menubar-item` → `menu-row-quill` using a **real desktop-scope click** (not background `AXPress`, which leaves the previous frontmost app active instead of activating `Corvanib (dev)`).
- **Verify**:
  1. Assert `quill` window opens and takes key focus (`frontmostApplication == com.bonusobjective.murmur.dev`).
  2. Wait **500 ms** and re-check focus — assert `quill` remains key/focused (catches `.accessory` focus-drop).
  3. Press `Cmd+N`, type sentinel text `corvanib-qa-focus-check`.
  4. Assert `quill-markdown-editor` value contains `corvanib-qa-focus-check`.
- **Cleanup**: Delete the temporary QA note and close Quill (`Cmd+W`). Restore `moduleQuillEnabled` if changed.
- **PASS**: Window stays focused after 500 ms settle and `quill-markdown-editor` contains `corvanib-qa-focus-check`.
- **FAIL**: Window fails to open, drops focus within 500 ms, or sentinel text is missing from `quill-markdown-editor`.

### Check 4 — Floating Companion Drag & Paste Dismissal

- **Setup**: Ensure `overlayStyle == "floater"` (if not, switch via Settings and record prior style to restore). Close Settings before dragging (or use a desktop-scope drag), because `delivery_mode: "foreground"` refuses to focus the non-activating floater panel while Settings holds app focus.
- **Locate**: Find `corvanib-floater` (title `"Corvanib Companion"`), read its initial frame and `corvanib-floater-state`.
- **Verify**:
  1. Drag `corvanib-floater` **≥100 pt** and release (prefer desktop-scope drag if Settings is open).
  2. Wait **400 ms** and read `corvanib-floater-state` → assert it contains `dragging=false` (exited fly animation).
  3. Run `Packaging/qa-preflight.sh trigger-paste` (or click `menu-row-paste-last` if enabled).
  4. Wait **2.2 s** and read `corvanib-floater-state` → assert exact value is `phase=hidden,dragging=false,celebrating=false`.
- **Cleanup**: Restore prior floater position (and prior `overlayStyle`) if changed.
- **PASS**: `dragging=false` after drag release + 400 ms, and `phase=hidden,dragging=false,celebrating=false` after paste trigger + 2.2 s.
- **FAIL**: Panel missing, stuck in `dragging=true`, `trigger-paste` exits non-zero, or state does not reach `phase=hidden,dragging=false,celebrating=false` after 2.2 s.

### Check 5 — Smoke Crash & Hang Check

- **Trigger**: Open Settings (`corvanib-menubar-item` → `menu-row-settings`) → toggle `Conspiracy` and `Talon` off and back on in the `Modules` tab, then switch to the `Labs` tab and toggle `Quill` off and back on, restoring each to its exact initial state.
- **Verify**:
  1. Assert the Settings window still responds to `get_window_state` within **3s**.
  2. Run `Packaging/qa-preflight.sh crash-check --since $QA_START_EPOCH --pid $DEV_PID`.
- **PASS**: Settings responds within 3s and `crash-check` exits `0` (PID alive and unchanged, zero new `Corvanib*.ips`/`.crash` reports in `~/Library/Logs/DiagnosticReports/`, zero unexpected `[crash]` lines after `$QA_START_EPOCH` in `~/Library/Logs/Corvanib (dev)/corvanib.log` — at most one expected `previous session did not end cleanly (` line from `./Packaging/dev.sh`'s initial restart is allowed).
- **FAIL**: Settings hangs/times out past 3s, or `crash-check` exits non-zero.

## 3. Failure Capture & Loop Protocol

On **any** failing check:

1. Capture a fresh screenshot (`get_window_state` or `get_desktop_state`) saved under `<appDataDir>/brain/<conversation-id>/`.
2. Collect the last 50 lines of `~/Library/Logs/Corvanib (dev)/corvanib.log`.
3. Emit a structured failure report:

````markdown
### QA Failure Report
- **Check**: <Check N — Name>
- **Expected**: <Exact expected AX value / state / exit code>
- **Actual**: <Exact observed AX value / state / error>
- **Screenshot Path**: `<absolute path>`
- **Log Excerpt** (last 50 lines of `~/Library/Logs/Corvanib (dev)/corvanib.log`):
```text
<log lines>
```
````

4. Bounce the failure directly back to `@coder` (or the owning author worker) with the exact report.
5. After the fix lands, rebuild via `Packaging/qa-preflight.sh build` (refreshing `QA_START_EPOCH` and `DEV_PID`) and re-run the failing check plus any impacted checks (and Check 5 `crash-check`).
6. **Do NOT ping the user** until all 5 Golden Smoke Suite checks + `swift test` + `python3 Packaging/l10n.py check` are green.

## 4. Default `/swarm` QA Verifier Worker Template

Paste this into Track 2+ feature/bug swarms on `experimental`:

```text
swarm(
  action: "add",
  name: "qa",
  workspace: "inherit",
  brief: """
You are the live macOS QA verifier. Do NOT edit source files.
Read `.agents/skills/corvanib-qa/SKILL.md` and `/Users/jerome/.gemini/config/skills/cua-driver/SKILL.md` completely.
Enforce a single `cua-driver` desktop controller and target ONLY `Corvanib (dev)` (`com.bonusobjective.murmur.dev`). Leave release `Corvanib` untouched.

1. Run preflight (`cua-driver status`, `cua-driver permissions status`). Stop and report `@coordinator [blocked]` if permissions are missing/denied.
2. Run the full 5-check Golden Smoke Suite from `.agents/skills/corvanib-qa/SKILL.md` plus every relevant entry in `## Regression Checks`.
3. Restore any modified Settings or floater position and delete temporary QA notes/PNGs.
4. On any failure, capture a screenshot under your artifact directory, include the last 50 lines of `~/Library/Logs/Corvanib (dev)/corvanib.log`, emit the structured Failure Report, and bounce directly to `@coder` (or the owning author). Loop until green.
5. Only when all checks + `swift test` + `python3 Packaging/l10n.py check` pass, post `@coordinator [done] Golden Smoke Suite 5/5 PASS` with a concise Check | Status | Evidence | Screenshot table.
"""
)
```

## Regression Checks

Every UI bug-fix PR on `experimental` appends one 3-line check here (*never fix the same bug twice*):

```markdown
### <Short Bug Title> (`#<PR or issue>`)
- **Trigger**: <Exact UI action / AX identifier / shortcut / preflight command>
- **Assert**: <Binary PASS/FAIL condition with exact AX identifier/value or timing>
- **Cleanup**: <Exact teardown restoring app state and removing temp artifacts>
```

### MCP Settings AX Unshadowing & Talon Cache / SQLite Inode Auto-Reopen (`Track 2 hardening`)
- **Trigger**: Open Settings → `Labs`, inspect AX identifiers for `mcp-settings-header` and `mcp-enable-toggle`, toggle MCP on, capture a Talon screenshot (or remove `context-index.sqlite*` while running and trigger `Rebuild Index` / a new capture).
- **Assert**: Both `mcp-settings-header` and `mcp-enable-toggle` are individually addressable in `get_window_state` (no parent `Section` ID shadowing child controls), `talon-captures/` PNGs appear once in `Local index` / `get_recent_talon_captures`, and no `disk I/O error` or `talon_captures_fts` vtable errors appear after external DB deletion/replacement.
- **Cleanup**: Toggle `mcp-enable-toggle` back to its prior state, delete any QA-created `mcp-config.json` / `context-index.sqlite*` / temp Talon PNGs, and confirm `corvanib-mcp` leaves `context-index.sqlite` absent when disabled.

### Menu Bar Popover Alignment on Module Toggles (`0.13.1`)
- **Trigger**: Open `corvanib-menubar-item` → `menu-row-settings` → `Modules` / `Labs`, toggle `Conspiracy`, `Talon`, and `Quill` off and back on, then re-open `corvanib-menubar-item`.
- **Assert**: `corvanib-menubar-popover` resizes cleanly below the menu bar icon with top-aligned content, matching `glassView`/`hostingView` bounds, and no clipped header/footer or vertical offset.
- **Cleanup**: Restore `Conspiracy`, `Talon`, and `Quill` toggles to their initial state and dismiss the popover.
