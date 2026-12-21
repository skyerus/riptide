# Riptide

A native iPhone client for agents you already run: Hermes, OpenClaw, Devin CLI, Grok Build, or another compatible ACP v1 runtime. Open an agent's Main Chat, switch to a side chat, or triage across agents in Inbox.

<img src="docs/screenshots/agent-connectors.png" alt="Riptide first-run connector choices on iPhone" width="235">
<img src="docs/screenshots/pair-acp.png" alt="Riptide's private ACP pairing form on iPhone" width="235">
<img src="docs/screenshots/unified-agent-chat.png" alt="A paired ACP chat using Riptide's iPhone composer and transcript" width="235">

## Run locally

Requires Xcode with Swift 6.2+, an iOS 18+ simulator, XcodeGen, Node.js, and Python 3.11+ for Host tools.

```sh
npm ci --prefix Rendering
npm run build --prefix Rendering
xcodegen generate
open Riptide.xcodeproj
```

Run the **Riptide** scheme to pair an agent, or set `RIPTIDE_DEMO=1` in the Debug scheme to run against local fixtures (send `approval` for a permission card or `formatting demo` for rich Markdown, Mermaid, code, and diff rendering).

Verify locally:

```sh
python3 -BS scripts/check-agent-guidance.py --strict
node --test Rendering/hermes-screen.test.mjs
swift test
```

Run Host Python tests from `Host/` (see [CI workflow](.github/workflows/ci.yml) for the full zero-dependency stdlib unittest list, plus `test_acp_bridge` and `test_agent_profile` when `websockets` and Pillow are installed).

## Architecture

- **`Sources/RiptideCore/`** — ACP v1 JSON-RPC client (`ACPClient.swift`), multiplexed WSS/SSH transport, and shared structured contracts (`ActionCard.swift`, `ShoppingCards.swift`, `DemoArtifact.swift`, `SignetCronMandates.swift`, `SessionControls.swift`, `SenderAttribution.swift`, `RemoteProfile.swift`).
- **`App/`** — Native SwiftUI client (Inbox, Agents, Groups, shared `ChatComposer`, model/speed/intelligence controls, context ring, and rich transcript).
- **`Rendering/`** — Offline bundled Mermaid (strict mode) and Highlight.js renderers.
- **`Host/`** — Host-side adapters, MCP servers, and versioned deployment automation:
  - `Host/riptide_acp_daemon.py` & `Host/ssh_acp.py` — Multiplexed WSS (`/mux`) and restricted SSH ACP wrapper.
  - `Host/acp_bridge.py` — Private WebSocket (`/acp` + `/riptide-dictation`) ACP bridge.
  - `Host/acp_setup.py` — Read-only ACP v1 launcher verification tool (Python 3.11+ stdlib only).
  - `Host/riptide_ui_mcp.py`, `Host/agent_profile.py`, `Host/agent_pairing_mcp.py`, `Host/hermes_browser_mcp.py` — Host-owned MCP servers for interactive UI cards, staged demo media, profile updates, one-tap Hermes pairing, and CUA browser/desktop tools.
  - `Host/attention_relay.py`, `Host/hermes_attention.py`, `Host/desktop_presence.swift` — Private push and desktop-presence notification relays.
  - `Host/update_ssh_release.py` & `Host/deploy/` — Reproducible versioned host staging and rollout scripts.

## Pair private remotes

On first launch (or via **pencil → Pair remote**), choose your agent backend and connection transport (`App/PairRemoteScreen.swift`):

- **WSS (Device Key)** — Connect to `wss://host.example/mux` by authorizing Riptide's on-device Ed25519 public key on your Riptide daemon host (`Host/riptide_acp_daemon.py`). Chats, alerts, terminal, and browser channels multiplex over TLS on port 443 with no SSH required. Existing pinned SSH pairings also remain compatible through `Host/ssh_acp.py` and `Host/update_ssh_release.py`.
- **WebSocket** — Connect to a private TLS `wss://` endpoint fronted over `Host/acp_bridge.py` with a mode-`0600` host bearer token.

Provider credentials and host tokens stay on the host or in the iPhone Keychain—never in this repository. Pairing validates the existing main session and workspace before saving the remote.

## Documentation

- [Agent connectors & ACP v1 adapter contract](docs/agent-connectors.md)
- [Live steering over ACP](Host/compat/acp-steering.md)
- [Hermes execution runtime (Codex / Antigravity), staging & voice](Host/compat/hermes-execution-runtime-acp.md) — automated staging against pinned Hermes revision `2e0157dd930767521e3f9ed1a7f61a7b59a0576d` via `Host/deploy/stage-hermes-execution-runtime.py` and `Host/deploy/stage-hermes-voice.py`
- [Native iOS UI rehearsal](docs/stageshow-rehearsal.md) (on-demand demo skill: [Stageshow](.agents/skills/stageshow/SKILL.md))
- Runtime Hermes skills: [Browser handoff](Host/hermes-browser-handoff/SKILL.md) · [Hermes pairing](Host/hermes-pairing/SKILL.md)
