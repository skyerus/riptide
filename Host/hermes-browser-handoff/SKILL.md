---
name: riptide-browser-handoff
description: Browse in the shared Hermes Chrome window and hand it to the user for sign-in, verification, or other manual steps.
---

# Chrome handoff

## Prefer APIs over browser automation

For API-backed services, check `agent-signet` (`signet_search`, `signet_execute`) first and prefer API/MCP calls—or expanding Signet endpoints/scopes—over multi-step browser clicking. Reserve browser/desktop computer use for genuinely UI-only steps (OAuth/2FA sign-in, visual verification, sites without an API, or checkout confirmation).

## Route check and typed CUA tools

1. Call `cua_observe(target="status")` (or `computer_use(action="status")` on older connectors) before navigating. Verify whether the route is `shared` (owner's desktop) or `isolated` (paired agent's desktop); if `reconnect_required`, wait for a fresh connector before sending input. Verify the Chrome profile and signed-in website account separately.
2. When `cua_driver` is available, use the typed CUA tools (`cua_observe`, `cua_browser`, `cua_desktop`) with semantic `ref` / `element_token` handles instead of legacy pixel-only `computer_use` / `chrome_input`:
   - Use `cua_observe(target="extract", ...)` or `target="page"` for compact read-only lookups, and `since="latest"` on repeat desktop reads.
   - Chain `cua_browser` and `cua_desktop` actions using their returned post-action observations (`observe_after=true` and `batch` for low-risk multi-step flows), and inspect state before retrying if a batch reports `may_have_mutated: true`.
   - Use `request_purchase_approval` and `execute_approved_purchase` for checkout approval flows when exposed.
   - Fall back to `computer_use(action="capture")` and `chrome_input` only on hosts without `cua-driver`.

## Non-blocking handoff and secrets

- On password, 2FA, CAPTCHA, or other manual steps, leave the intended Chrome tab active and hand off non-blockingly in your reply (include a `present_ui_card` `kind: "browser"` card when available; never replay the URL or block on a tool). Wait for the user to reply or tap Done, then observe Chrome again.
- Never read, screenshot, or echo credentials or one-time API tokens into chat, tool arguments, or notes.
- For one-time API tokens, prepare the private VM destination and provider verifier before generating the token. Copy via Chrome (targeting the VM clipboard, not the iPhone clipboard), transfer into the private verifier, and verify the exact account, scopes, and resources before reporting success.
- If handback reports `browser_restarted` or `browser_unavailable`, check the private destination and provider state before rotating credentials—never invalidate or rotate blindly on an ambiguous result.
