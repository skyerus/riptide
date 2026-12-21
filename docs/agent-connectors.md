# Agent connectors

Each paired profile gets its own workspace in Riptide. Main Chat, side chats, and Inbox key by profile and backend session ID so two agents can emit the same session ID without sharing a chat.

| Riptide option | Host interface |
| --- | --- |
| Hermes | `hermes acp` or `hermes -p PROFILE acp`. [Hermes ACP](https://hermes-agent.nousresearch.com/docs/user-guide/features/acp) |
| OpenClaw | `openclaw acp`. Use a session whose history the bridge can replay. [OpenClaw ACP](https://docs.openclaw.ai/cli/acp) |
| Devin CLI | `devin acp` from an authenticated Devin CLI installation. [Devin ACP](https://docs.devin.ai/desktop/acp) |
| Grok Build | `grok --no-auto-update agent stdio` from an authenticated Grok Build installation. [Grok Build ACP](https://docs.x.ai/build/cli/headless-scripting#acp) |
| ACP-compatible agent | Your runtime's ACP v1 stdio command or a private bridge translating its protocol to [ACP v1](https://agentclientprotocol.com/protocol/v1/overview). |

*Direct Codex WebSocket connections and their dedicated VPS relay have been retired (`RemoteKind.retiredCodex`). Clean up legacy hosts by staging and running `Host/deploy/retire-codex-vps.sh` as root.*

## Pair an ACP runtime

1. Verify an absolute host workspace and reloadable session with `Host/acp_setup.py` (Python 3.11+ stdlib only):
   ```sh
   python3 Host/acp_setup.py --workspace /srv/agent-workspace -- /path/to/agent acp
   ```
   Pass `--session SESSION_ID` to confirm reloadability, or `--create` to create an empty session and verify a fresh process can reopen it. The tool discards replayed history and sends no prompt.
2. Expose the stdio launcher via `Host/riptide_acp_daemon.py` / `Host/ssh_acp.py` (WSS Device Key or restricted SSH) or `Host/acp_bridge.py` (private WebSocket behind a certificate-validated TLS proxy forwarding `Authorization: Bearer <token>` from a mode-`0600` token file):
   ```sh
   python3 Host/acp_bridge.py --token-file /private/path/to/token -- /path/to/agent acp
   ```
   Enable hosted composer dictation on either transport with `--codex-dictation-auth /absolute/path/to/auth.json` (routing `/riptide-dictation` alongside `/acp` for WebSocket).
3. Pair in Riptide under the matching preset or **ACP-compatible agent**. Provider credentials stay on the host; host tokens and device keys stay in Keychain.

## Implement an adapter

- Keep authorization, execution, and transcript storage in the runtime. Speak [ACP v1 JSON-RPC 2.0](https://agentclientprotocol.com/protocol/v1/overview) (one message per line on stdio or one per WebSocket frame) and return `protocolVersion: 1` from `initialize`.
- Advertise `loadSession: true`. On `session/load`, verify `sessionId` belongs to `cwd`, replay history via `session/update`, and return; reject unknown IDs and mismatched workspaces. Preserve stable IDs across restarts and implement `session/new` for side chats.
- Advertise `sessionCapabilities.list` (`cwd`, `cursor`) only when implemented; agents omitting listing still reopen Main Chat and local side chats.
- Stream via `session/update`, finish `session/prompt` when the turn ends, handle `session/cancel`, and ask consent via `session/request_permission` (reissuing still-pending requests on reconnect). Only advertise behaviors the adapter actually implements.
- Expose composer settings through ACP [configOptions](https://agentclientprotocol.com/protocol/v1/session-config-options) (`model`, `model_config`, `thought_level`, `speed` / `service_tier`, and `execution_runtime`).
- Advertise Riptide extensions in `agentCapabilities._meta`:
  - Adapter extensions: `riptide.app/steering = 1` and `riptide.app/steering-attachments = 1` ([steering contract](../Host/compat/acp-steering.md)).
  - Host-managed capabilities (via `Host/ssh_acp.py` / `Host/acp_bridge.py`): `riptide.app/dictation`, `riptide.app/demo-media`, `riptide.app/usage`, `riptide.app/jobs`, `riptide.app/sender`.
- Pair under **ACP-compatible agent** for zero app changes, or add a named preset in `Sources/RiptideCore/RemoteProfile.swift` and `App/PairRemoteScreen.swift`.

Use `Host/ux_acp_fixture.py` (with `--omit-session-list` or `--composer-controls`) and `UITests/UniversalAgentUITests.swift` for loopback testing. [Composer parity capture](screenshots/agent-composer-parity.png)
