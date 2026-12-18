---
name: glider
description: Control macOS screens, execute batched GUI actions, and draw live on-screen annotations and guides with the Glider MCP server. Use when a task requires clicking, typing, navigating native macOS apps, verifying UI state, or highlighting elements on screen.
---

# Glider Desktop Control for Claude Code

Glider pairs AI planners with a native Swift 6.2 macOS motor daemon. It provides four execution modes (`dryRun`, `background`, `drive`, `guide`), batched execution, Accessibility and Apple Vision OCR grounding, Set-of-Marks badges, Privacy Shield redaction, Speaker Echo Shield, live HUD overlays, and hardware human takeover.

## Tools (13 MCP Tools)

- `glider_observe`: Capture displays, windows, cursor position, Privacy-Shield-redacted Accessibility + Vision OCR element catalog (`#1..#N`), redacted Set-of-Marks screenshot, and optional magnified crop (`zoom_cursor` or `zoom_rect`). Respects Private Single-App Mode.
- `glider_act`: Run an ordered batch of ID-addressed JSON steps (`actions`) or line-by-line Glider grammar (`commands`) with optional `mode` (`dry_run`, `background`, `drive`, `guide`). Supports `click`, `double_click`, `right_click`, `hover`, `drag`, `hold_mouse`, `release_mouse`, `type`, `key`, `hold_key`, `release_key`, `scroll`, `wait`, `wait_change`, `wait_settle`, `open_app`, `open_url`, `focus_window`, `focus_element`, `tile_window`, `menu`, `ax_set_value`, `inspect`, `point`, `say`, `done`, `annotate`, `clear_annotations`.
- `glider_annotate`: Draw on-screen circles, ellipses, boxes, highlights, spotlights, arrows, freehand ink, numbered steps, callout badges, toast cards, or interactive guides without clicking.
- `glider_point`: Draw a labelled pointing pin on screen (`x`, `y`, `label`) without clicking.
- `glider_status`: Check permissions, active mode, Live Mode status, egress disclosure, event-tap health, live GUI IPC connection, and batch or hold state.
- `glider_set_mode`: Switch execution mode (`dry_run`, `background`, `drive`, `guide`).
- `glider_run_task`: Queue or execute a persistent agent task and return its task record and ID.
- `glider_task_status`: Read one persistent task record by `task_id`.
- `glider_tasks`: List recent persistent agent tasks (`limit`).
- `glider_decide`: Run the structured decision helper (`question`, `options`, optional `context`) on the configured decision backend.
- `glider_undo`: Reverse supported recorded actions from the last mutating batch.
- `glider_stop`: Trigger immediate emergency stop, release all held keys and buttons, and clear queued actions.
- `glider_close`: Stop active work, clear session approvals, clear temporary overlays, and release control.

## Operating Rules

1. **Observe first**: Call `glider_observe` before your first action batch so you see window IDs, the active app, and numbered `#id` badges from the current snapshot generation.
2. **Respect execution modes**:
   - `guide` is read-only: draw overlays with `glider_annotate` or `glider_point`, never post clicks or keys.
   - `dry_run` previews intended targets without posting OS input.
   - `background` uses Accessibility APIs and avoids moving the user's cursor.
   - `drive` posts direct pointer and keyboard input when explicitly enabled.
3. **Batch deterministic paths**: Group deterministic steps into one `glider_act` call so Glider executes them in one turn.
4. **Recover cleanly from holds**: Inspect the returned frame, rewrite the failed step by reusing its `id`, or drop queued steps with `remove`.
5. **Respect SafetyGate and human takeover**: Protected system dialogs, password vaults, lock/logout/force-quit hotkeys, and secure input fields are hard-blocked. `Cmd+Q` and `Cmd+W` always require explicit user confirmation. Check `user_took_control` in `structuredContent` (or `status == "stopped"`). When true, stop immediately and wait for the user.
6. **Finish clean**: Call `glider_close` when done to clear session approvals and temporary overlays.
