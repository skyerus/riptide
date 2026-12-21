# Riptide project instructions

Native iOS ACP v1 client (`Sources/RiptideCore`, `App`, `Rendering`, `Host`).

## Build and test

- Guidance & invariant checks: `python3 -BS scripts/check-agent-guidance.py --strict`
- Rendering tests: `node --test Rendering/hermes-screen.test.mjs`
- Host Python stdlib suites: `(cd Host && PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=. python3 -BS -m unittest test_acp_setup test_agent_guidance_checks test_ssh_acp test_riptide_ui_mcp ...)` (see [CI workflow](.github/workflows/ci.yml) for the full CI suite list; `test_acp_bridge` and `test_agent_profile` also run with `websockets`/Pillow)
- Core Swift tests: `swift test`
- Renderer bundle & Xcode project: `npm run build --prefix Rendering && xcodegen generate`

## Chat intent

- Never infer user intent or trigger workflows by matching chat message phrases. Pass natural language to the agent and handle decisions via structured tool calls, protocol events, and explicit UI consent actions.

## Cross-runtime features

- Keep user-facing agent features harness- and agent-agnostic using a shared structured contract and capability discovery. Verify the full workflow on every supported transport route (WSS mux/SSH and private WebSocket) before finishing.

## UI changes

- Prefer native iOS controls, pickers, sheets, and system defaults for appearance, navigation, and dismissal wherever they fit.
- For every user-visible UI change, run the updated app on an iPhone simulator or device with fixture or sanitized data and attach screenshots of the changed states in the final reply (or explain the blocker; never substitute mockups).

## VPS changes

- Commit all VPS runtime code, config templates, and deployment scripts to this repository before applying them through the versioned deployment path—never rely on manual host edits or dashboard clicks.
