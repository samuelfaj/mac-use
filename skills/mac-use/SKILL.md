---
name: mac-use
description: Use the mac-use MCP for macOS windows or Chrome background tabs. Apply before calling its tools to track ownership, close resources the agent opens, restore temporary state, and verify cleanup without disturbing the user's existing work.
---

# mac-use

Complete the requested task and leave no unrequested resources or changes behind. Cleanup is part of completion, including after errors. Preserve the user's requested output and anything the user explicitly asks to keep open.

## Own only what you create

- Before opening a native window or app, look at what is there with `list_windows`; your browser session has one tab of its own, and `browser_open` uses it again. Record resources you create and how to close them in the task context, using exact returned identities or session handles. A matching title, URL, or process name does not prove ownership.
- Open the minimum resources needed and close each as soon as its purpose is complete. Choose a supported, targeted cleanup method before creating a resource. Keep a browser open/use/close cycle on the same MCP connection; a new server session cannot release an old session's tab.
- Existing tabs, windows, applications, processes, and user files are borrowed. Do not close them as cleanup. A resource the user takes over becomes user-owned, even if you created it.
- Treat cleanup as a `finally` step: run it on success, failure, blocked work, and cancellation while tools remain available, before handing off or sending the final response. Carry unresolved resource identities into a handoff. Do not rely on MCP exit or extension disconnect to clean up.

## Stealth first, then escalate

Do the work without disturbing the user whenever a route for it exists, and do not stop when none does.

1. Start with the routes that never take focus or move the pointer: a background Chrome tab through the browser tools, Accessibility actions (`click_element`, `set_value`, `menu_shortcut`), and background delivery. For anything on the web, open your own background tab instead of acting on the Chrome window the user is looking at.
2. `human_activity` means the user is on the target: they typed in that app or moved the pointer over that window in the last two seconds, or they selected your tab. First look for a route around them, such as another background tab or a short wait and one retry. A read reports `user_activity: "unknown"` during the first 2 s after mac-use starts; actions still wait until the input monitor can vouch for those 2 s.
3. If no quiet route can do the work, escalate instead of stopping. Retry the refused call with `allow_while_user_active: true`, and use `delivery_mode: "foreground"`, `bring_to_front` or `restore_window` when the app ignores background input. Do the minimum, then tell the user what you interrupted.
4. Never escalate when the user said they do not want to be interrupted, in this conversation or in their standing instructions. Stop and report what is still pending.

Escalation is about focus and timing only. A consequential action still needs the user's authorization.

## Fastest way first

Every round of yours takes seconds; the decision model behind this server answers in about half of one. Give it the steps, and save rounds where you act yourself.

1. **Two or more clicks or fields: call `run_subtask`.** `{"goal": "...", "browser": true, "url": "https://..."}` for a page, `{"goal": "...", "target_app": "..."}` for a window. It reads the screen, presses and fills, checks that the goal is reached and returns the final `screen`. A whole form takes it one decision. Put text to type in `inputs`, each named after its field because the model sees the names, or in double quotes in the goal.
2. **When it stops, go on from its `screen`** with the other tools or by calling it again; do not start over. `NEEDS_INPUT` names the field and what it lets one choose, `BLOCKED` says what was withheld, `NEEDS_AGENT` gives the reason.
3. **By hand, do not look twice.** `browser_open` returns the page. Every action returns the rows that changed, and natively a new state token and the windows it opened. Read again only when that does not answer your question, and then with `query`.
4. **Never sleep.** `wait_for` returns as soon as a text shows or is gone, a window opens or closes, nothing changes any more, or plain-language `criteria` hold, in a window or with `browser: true` in your tab.
5. **Send steps you already know together** with `run_steps`.
6. **Ask by meaning.** When no row contains your `query`, the decision model returns the rows closest to it: `save` finds "Salvar".

## The decision model

With `OPENROUTER_API_KEY`, `run_subtask`, `jev_decide`, the `criteria` of `verify_state` and `wait_for`, and a `query` without a match are answered by `nace-ai/drex-max-v2` (Nace.AI); `liquid/d1.3-ultra` (Liquid, same endpoint and key) answers only when drex-max-v2 is unreachable. `engine` names the model that answered and `fallback_reason` marks a fallback; treat a fallback answer as less calibrated. A Jev key without OpenRouter calls Jev directly.

- **What it is sent.** `run_subtask` sends what the window or page shows, field values included, with the values of `secret_inputs` redacted; a screenshot follows only when the text leaves it stuck. `jev_decide` and `verify_state` on a window send labels and a screenshot (1024 px), which shows field contents; check `image_attached` and `image_skip_reason`. A window with a password field is never captured. Do not use these tools on content the user would not want sent to OpenRouter.
- **What it proves.** `SUBTASK_COMPLETE` means the model saw the goal reached on the screen; `inputs_not_typed` lists values that seem to have gone nowhere. Check that before you repeat anything: the model judges it, and a form sent twice is worse than a field left empty. Before you report something that matters, check the returned `screen` or call `verify_state` with `expect.criteria`. Treat `fail` and `unknown` as unverified.
- **What it cannot do.** It never authorizes anything. Controls that delete, send, buy or close are withheld, and Enter where it would send, unless you list the category in `allowed_risks` (`delete`, `send`, `purchase`, `close`). List only what the user's goal explicitly authorizes.
- **Without a key,** `jev_decide` returns local candidates (`mode: llm`) and criteria return `unknown` with evidence: decide yourself. Do not invent a model result or silently ignore a model error.

More on `run_subtask`: `verification` (up to 8 criteria; the goal itself without them), `constraints`, `max_actions` (default 30), `shortcuts`, `secret_inputs` (keys of `inputs` whose values are typed but never shown to the model or returned), `dry_run`, `min_confidence`, `min_margin`. It stops after 45 s, on human activity and when the user presses Esc twice. It works in one window or tab: a window that a step opened is named in `windows_opened`, and a step that opened another tab ends the run with its address, also in `tab_opened`. A step is taken a second time only when the goal needs it once more, such as a number of times or for another item. Otherwise the run ends with `NEEDS_AGENT`, because the step may have worked unseen: look for its effect before you press it yourself. A complete run whose last press showed no effect says so in `reason`. It does not see inside iframes.

`jev_decide` gives advice for one step and takes none. Check its choice against the goal, `alternatives` and `signals`: a high `consequential` signal needs the user's authorization no matter what the model chose.

## Sessions, recordings and temporary state

- Before creating a named identity with `start_session`, inspect `get_session_state` and track the returned session and capture scope under the ownership rules above. Do not reuse or end an unfamiliar session. The agent cursor overlay is visual only, click-through and non-focusing; it never moves the real pointer.
- Track every recording you start and its output directory. In the `finally` cleanup, call `stop_recording` for your recording, then `end_session` for each session you started; inspect `get_recording_state` and `get_session_state` to verify cleanup. Do not stop another task's recording. Replay repeats real actions; authorize and verify them as live actions.
- Use `kill_app` only for an exact application PID you launched and still own, never a pre-existing application or one the user took over. Prefer closing the owned window when an application contains borrowed windows.
- If you overwrite the clipboard, first capture enough prior content to restore it safely. Track the overwrite, restore the prior clipboard only if it is still your change, and verify restoration. Never overwrite intervening user activity; if safe restoration is unavailable, do not overwrite it for convenience.
- Keep input in background mode by default. `delivery_mode: "foreground"` temporarily activates the target and restores the prior app; `bring_to_front` is a separate persistent activation. Both, and `allow_while_user_active`, are escalations: follow "Stealth first, then escalate" before using them. Window-scope `move_cursor` changes only the overlay; desktop scope moves the real pointer and is an escalation too.

## Chrome: open, use, close, verify

Use the browser tools for HTTP(S) work through the connected Chrome extension. They operate on one owned background tab per MCP server session; they do not accept arbitrary tab IDs. Tabs opened by mac-use are placed in a collapsed "mac-use" tab group; moving a tab out of the group or selecting it gives control back to the user. The owned tab keeps rendering while it stays in the background, so dialogs, menus and animated pages work there as they do in a visible tab.

All browser actions, including `browser_navigate`, `browser_click`, `browser_type`, `browser_pointer`, `browser_dialog`, `browser_set_input_files`, `browser_download` and `page`, act only on that owned tab. Do not click through a Chrome window with the native tools when a background tab can do the work: web content answers snapshot refs reliably and pixel clicks poorly. The extension needs `"debugger"` and `"downloads"` permissions; Chrome shows its yellow debugging bar from `browser_open` until `browser_close`.

1. Call `browser_open` with `{"url":"https://example.com"}`, or `run_subtask` with `browser: true` and `url`. It returns the page once its content is there, as rows in reading order: text as it is, controls as `[ref] role "name" = "value"` with their state. `query` returns only the rows you need; of a long page the middle is left out and says so. Opening again uses the same tab. Record the cleanup obligation as soon as you attempt this: an error or timeout can occur after a tab was created.
2. If it cannot reach Chrome, call `browser_status` with `{}`. `busy` means another call is running, so retry shortly; `outdated`, `not_connected` and `not_installed` come with a `hint` to act on or pass to the user.
3. Act with `browser_click`, `browser_type`, `browser_pointer` and `browser_act` (fill, select options, scroll) by `ref`. They wait for what they caused and return the rows that changed. A `ref` stays valid while the page does; `stale_reference` says what the control is now, or which equal one is there instead: use that only if it is the one you mean. A text that ends in `\n` submits a single-line field. A link or form that would open another tab is followed in yours, which leaves the page: what was typed on it can be lost, so submit first. A tab that a script opens comes to the front of the user's Chrome and is named in `tab_opened`: open that address with `browser_open` instead of pressing again, and tell the user, because the browser tools cannot close it.
4. As soon as you have the needed result, call `browser_close` with `{}` on the same connection, including when an action fails. If an open attempt failed ambiguously, inspect `browser_status` before cleanup or another open.
5. Inspect the close result; when it does not say `closed: true`, call `browser_status`. `closed: true` confirms removal; `released: true` and `hasTab: false` confirm only that the session released its handle. They do **not** prove that the tab disappeared. `closed: false` may mean user takeover, an already removed tab, or failed removal. Never report all tabs closed from release alone.

On `human_activity`, the user selected your tab. Release it through `browser_close`, which leaves the tab they selected open, then `browser_open` a new background tab and continue there. If the work cannot be redone in a new tab, pass `allow_while_user_active: true` on the calls for that tab, under "Stealth first, then escalate". Do not switch the user's tab away, force-close it through native automation, or reconnect just to regain ownership.

`tab_unresponsive` means the page did not answer within 30 seconds. Its tab was already released, and closed unless the user had selected it. Call `browser_open` again; other sessions were not affected.

The extension makes a best-effort activity check before removal; selection and removal are not atomic. If cleanup is uncertain, do not manufacture proof or accumulate replacement sessions. Use a safe, supported inspection/recovery path for the exact owned resource, or report what remains unverified. Never quit Chrome, close all tabs, or disconnect the shared extension as cleanup.

## Prefer a cua Space when it fits

Call `cua_status` before touching the user's Mac. If it reports `available: true` and the task does not need the user's own apps, windows, files or signed-in sessions, do the work in a cua Space through the `cua` MCP server instead (`list_spaces`, `create_space` with `reuse: true`, then its tools), name the Space in the answer, and delete any cloud Space you created. Use mac-use for work that must happen on the real Mac or in the user's Chrome profile.

## Native macOS windows

Work in this order; each step keeps the next one small.

1. **Read by app name.** `get_ui_tree` with `target_app` reads the app's front window and returns its exact `target_pid` and `target_window_id`, which actions need, and the app's other windows. `list_windows` is for choosing among them; `doctor` for permission problems.
2. **Read narrowly.** The tree has one row per element, `- [ax_12] AXButton "Save" (description) = "value" [Press]`, 250 rows by default. Pass `query` (a substring, `a|b` for alternatives) to get only the rows you need with their ancestors, and `max_elements` to change the limit. A browser or Electron window has hundreds of rows; never read it whole to find one control.
3. **Act on the element.** Use `click_element`, `set_value`, `click` or `type_text` with `element_id`; `click_element` and `set_value` also take your latest `state_token` as `expected_state_token`. An element keeps its id for as long as it exists. `stale_state_token` means that element changed or disappeared, or the token is more than eight reads old: read again. `role` plus `label` works without an id when exactly one element matches.
4. **Use pixels only for what the tree does not show.** `screenshot` returns the window scaled to `max_image_dimension` (1366 by default; `0` for the native frame) and states `image_size`. `click` and the other pixel tools take `x`,`y` in that image. `zoom` returns a native-detail crop of a region.
5. **Read the result before building on it.** It lists the rows that changed, `windows_opened` and `window_closed`, or carries a screenshot when you work with `x`,`y` (`observe` chooses). `effect: "ui_changed"` means the app was seen to react. `effect: "unverified"` means the input was sent and nothing was observed, which is not proof either way: look before repeating anything, above all a toggle. A `warning` about a covered window means a Chromium page that is not being shown took no input: use the browser tools for web pages, or foreground delivery.

More on acting:

- `set_value` fills fields, sliders, checkboxes and pop-ups. `menu_shortcut` and `hotkey` press the enabled menu item bound to a chord such as `MOD+S` without focusing the window.
- Keys go to whatever holds focus. Pass `element_id` to `press_key` or `hotkey` to give that element focus first. In `type_text`, a newline or tab is sent as a real Return or Tab key press, so `"query\n"` types and submits. A browser's own address bar is the exception: it does not submit in the background, so use `browser_navigate` in your tab, or foreground delivery.
- An accepted Accessibility action proves acceptance, not delivery. If `AXPress` is demonstrably ineffective, use `click` with the `element_id` and `action: "pointer"` for one explicit pointer route. Read back before retrying any send. `type_text` refuses an accepted AX insertion when its value cannot be verified, instead of retrying the text through another route.
- `run_steps` runs several calls in one round trip, stops at the first failure and returns what they changed, or the image of the last one.
- The user can stop `run_steps` and `run_subtask` by pressing Esc twice within 1 s; the next step does not run and the result says `stopped: the user pressed Esc twice`. Do not restart the run without asking.
- Minimized windows and hidden apps allow only the Accessibility tools (`get_ui_tree`, `click_element`, `set_value`, `menu_shortcut`); pointer and key input need `restore_window` first, which changes focus and is an escalation. When human activity rejects an action, follow "Stealth first, then escalate". Stop when target validation rejects it.
- An unknown argument is refused with the list of accepted ones; nothing is dropped in silence. The earlier `left_click`, `right_click`, `type`, `key`, `mouse_move` and `cursor_position` still run but are no longer listed: `click`, `type_text`, `press_key`, `move_cursor` and `get_cursor_position` do their jobs.
- Close a task-created native window through its freshly observed close control, or a supported exact-window close action. There is no generic native `close_window` MCP tool. Do not quit an application that also contains the user's windows, discard the user's unsaved work, or use blind global shortcuts.

- `get_ui_tree` takes `ocr: auto|always|never`; OCR text follows the tree on an `ocr:` line and needs Screen Recording.
- `launch_app` starts an app in the background and waits up to 3 s for its first window.

## Other resources and final cleanup

- Close task-created dialogs, windows, and tabs. Stop only task-owned processes, servers, recordings, or automation sessions, using their exact identities. Do not stop shared MCP/native hosts or pre-existing applications.
- Remove only disposable downloads, screenshots, profiles, and temporary files created for this task. Keep requested deliverables. Do not clear shared history, cookies, caches, or other user data to simulate isolation.
- Avoid changing clipboard, focus, window geometry, settings, or permissions for convenience. If an authorized temporary change is necessary, record its prior value and restore it only while it remains your change; never overwrite intervening user activity. If safe restoration is unavailable, choose an isolated environment or stop before changing it.
- Verify cleanup with close results and fresh observations appropriate to the resource, such as `browser_status`, `list_windows`, or exact process/file checks. Check both that owned temporary resources are gone and that borrowed resources remain. Report unresolved cleanup and intentional handoffs briefly.

This skill is an agent workflow, not an automatic sandbox. The current Chrome profile retains normal browsing side effects such as history, cookies, and site state. If the task requires zero persistent browser/desktop state, use an authorized isolated environment; this MCP's shared-profile mode cannot provide that guarantee. Do not undo the actual user-requested changes in the name of cleanup.
