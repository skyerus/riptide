---
name: riptide-browser-handoff
description: Browse in the shared Hermes Chrome window and hand it to the user for sign-in, verification, or other manual steps.
---

# Chrome handoff

## Prefer Agent Signet MCP & API expansion over browser computer use

Before opening Chrome for any SaaS or API-backed service (Gmail, Google Workspace,
GitHub, Netlify, FreeAgent, Sentry, Linear, Slack, etc.):

1. Check `agent-signet` (`signet_search`) first and batch reads/writes in
   `signet_execute` instead of clicking through web UIs.
2. If the service is connected in Agent Signet (or exposes a REST/GraphQL/MCP
   API) but lacks the specific endpoint or OAuth scope needed for the task,
   **prefer expanding the Agent Signet MCP server or asking the user to add /
   re-authorize the scope** rather than running a slow multi-step browser
   clicking loop.
3. Reserve browser/desktop computer use for genuinely UI-only tasks (OAuth/2FA
   sign-in, visual verification, sites without an API, or checkout confirmation).

## Check the route before opening a sign-in page

Riptide can route multiple Hermes agents to one existing Chrome desktop.
The host owner can allow individual profiles or opt into sharing with the
trusted targets in the Riptide pairing manifest. A shared route grants access
to the owner's desktop and its signed-in Chrome sessions.

1. Call `cua_observe(target="status")` (or `computer_use(action="status")` on
   older connectors) before observing or navigating. `shared` means this
   chat reaches the configured owner's desktop. `isolated` means it reaches
   the paired agent's desktop. If `shared_desktop_configured` is true and the
   route is isolated, tell the user shared Chrome exists and access for this
   pairing depends on the host policy. If the status says `reconnect_required`,
   wait for a fresh connector and recheck before sending browser input.
2. On older connectors without `status`, use an authorized read-only host
   check of `riptide-shared-browser.json` in the root Hermes home. Compare the
   current agent slug with the explicit `members` and any configured
   `pairing_manifest`, then verify the live connector's route. If you can't
   verify the route, say so. A blank window only describes the current
   desktop. The host owner controls changes to sharing policy.
3. Verify the requested Chrome profile on that desktop before navigating.
   The Chrome profile and the signed-in website account are separate checks.

When `cua_driver: "available"`, legacy pixel-only `computer_use(action="capture")` and `chrome_input` are hidden/disabled — use the typed CUA tools instead:
- Call `cua_observe(target="browser")` (after `cua_browser(action="prepare")` if needed) for ranked `semantic_v2` DOM `ref` handles on Chromium pages, or `cua_observe(target="window")` for accessibility `element_token` handles + screenshot. For subsequent desktop re-reads, pass `since="latest"` and `include_screenshot=false` for compact diffs.
- For fast read-only page lookups (prices, variants, cart totals, tables, links), prefer `cua_observe(target="extract", queries=[...], include_text=true, include_browser_state=true)` (or `target="page"`) to pull compact structured data in ONE read-only call instead of multi-turn scrolling.
- Use `cua_browser` (`prepare`, `navigate`, `click`, `type`, `select`, `pointer`, `dialog`, `batch`) for Chromium pages — always prefer semantic `ref` tokens over pixel coordinates.
  - Single actions (`navigate`, `click`, `type`, `select`, `dialog`) and `batch` automatically return a fresh `semantic_v2` `observation` (`observe_after=true` by default) and refresh Agent Signet's capture — chain directly to the next `cua_browser` call without an extra `cua_observe` turn.
  - For low-risk multi-step sequences on the same page (e.g., filling shipping fields, picking variants, scrolling), batch up to 12 declarative steps in one `cua_browser(action="batch", steps=[...], observe_after=true)` call. Agent Signet verifies every DOM `ref` against the fresh snapshot in a single judge pass and hard-escalates any sensitive target (payments, checkout submit, passwords, auth, delete, external send).
  - Verify state directly in the returned post-action observation before claiming success; if a batch fails mid-way (`may_have_mutated: true`), inspect the page before retrying.
- Use `cua_desktop` (`click`, `double_click`, `right_click`, `type_text`, `set_value`, `press_key`, `hotkey`, `scroll`, `drag`, `invoke_menu`, `launch_app`, `bring_to_front`, `batch`) for native desktop windows, file dialogs, or non-browser apps on the paired desktop. Batch multi-step `element_token`-grounded desktop flows via `cua_desktop(action="batch", steps=[...], observe_after=true)` (or pass `observe_after=true` on single desktop actions) to cut round-trips.
- Only fall back to `computer_use(action="capture")` and `chrome_input` on older hosts where `cua-driver` is unavailable. Every mutating browser or desktop input is reviewed by Agent Signet or the Codex approval reviewer.

When a task reaches a password, two-factor code, CAPTCHA, or other manual step, leave Chrome on that page and pass the browser to the user naturally in your reply—there is no blocking handoff tool. If `present_ui_card` is available, include a non-blocking `kind: "browser"` card (`title`, `subtitle`, and current `url`) verbatim in your message and end your turn; otherwise simply tell the user what to complete in the browser (Riptide attaches a direct Open Browser control to browser turns automatically). Once the user replies or taps Done in the browser, observe Chrome again and continue.

Leave the intended tab active. Opening a card attaches to the current Chrome tab without replaying its URL. The user types directly into Chrome with the phone keyboard. Keep credentials out of chat, tool inputs, and stored notes.

For a one-time API token, prepare the approved private VM destination and
provider-specific verifier before generating it. Use the portal's Copy control
or focus the token field and use Chrome's keyboard copy. Don't capture a visible
token or put it into a tool argument. Copying in Bot Screen targets the VM's
clipboard, not the iPhone clipboard; transfer it before leaving the browser.
Verify the exact account or bot, scopes, and required resources before claiming
the connection works. A portal confirmation only proves the provider step.
If the Copy control leaves the clipboard empty but the token is still visible,
use keyboard copy in the browser. If the portal exposes only selectable page
text, copy from the verified portal and extract only the intended credential
inside the private verifier (for example, match the pre-verified bot ID and
reject zero or multiple candidates). Never return or persist the page text.

If handback reports `browser_restarted` or `browser_unavailable`, do not assume
the copy survived. Check the private destination first. If no verified
credential was saved, inspect the provider state before issuing a replacement;
do not repeat a rotation on an ambiguous result. Never reset an existing
credential without permission to invalidate its previous value.
