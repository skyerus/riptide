# Agent connectors

Each paired profile gets its own workspace in Riptide. Main Chat, side chats, and Inbox all use the same profile and backend session IDs, so two agents can return the same session ID without sharing a chat.

| Riptide option | Host interface |
| --- | --- |
| Codex | Authenticated Codex App Server WebSocket. See [Codex pairing](../README.md#pair-private-remotes). |
| Hermes | `hermes acp` or `hermes -p PROFILE acp`. [Hermes ACP](https://hermes-agent.nousresearch.com/docs/user-guide/features/acp) |
| OpenClaw | `openclaw acp`. Use a session whose history the bridge can replay. [OpenClaw ACP](https://docs.openclaw.ai/cli/acp) |
| Devin CLI | `devin acp` from an authenticated Devin CLI installation. [Cognition’s ACP configuration](https://docs.devin.ai/desktop/acp) |
| Grok Build | `grok --no-auto-update agent stdio` from an authenticated Grok Build installation. [Grok Build ACP](https://docs.x.ai/build/cli/headless-scripting#acp) |
| ACP-compatible agent | Your runtime’s ACP v1 command or a private bridge that translates its documented protocol to ACP v1. [ACP v1](https://agentclientprotocol.com/protocol/v1/overview) |

The Devin CLI and Grok Build presets connect to the installed runtimes. Devin Cloud has a separate REST session API. The hosted Grok Bot and Meta Muse interfaces documented by their providers do not expose a public session API for opening their existing chats. [Devin Cloud API](https://docs.devin.ai/api-reference/overview) · [Grok Bot](https://docs.x.ai/grok-bot/overview) · [Meta Muse](https://about.fb.com/news/2026/11/introducing-muse-in-the-uk-a-personal-ai-agent-you-control/)

## Feature support

| Workflow | Codex | ACP agents |
| --- | --- | --- |
| Main Chat, side chats, streaming, stop, approvals and local Inbox | App Server | ACP v1. Chat history and approval replay come from the agent. |
| Model, intelligence, Fast mode and context usage | App Server settings and usage | Advertised session settings and usage. Fast mode accepts ACP `speed` and the existing `service_tier` options. |
| Dictation | Codex relay | Any ACP host with an advertised Riptide dictation relay. Older Hermes relays keep their existing route. |
| Photos, files and rich replies | App Server attachments and shared rendering | Images where the agent advertises support, host staging for binary files, and the shared renderer. Standalone private file transfer is available through the restricted SSH host. |
| Active follow-ups | Native steering and queue | Steering with a compatible adapter. Otherwise the composer offers Queue during a reply. |
| Voice calls | Native Codex voice | Hermes and OpenClaw have dedicated voice transports. Generic ACP defines text turns and content blocks. |
| Background alerts | Private relay with Codex status publisher | Any host with a private relay publisher. Hermes SSH also has built-in host registration and private reply preload. |
| Reconnect and active turn status | Native thread resume and status | Standard session replay. Hermes also supports the optional history checkpoint and active-turn resume extensions. |
| Groups and shared browser takeover | Provider integration required | Hermes gateway integrations. ACP alone does not supply a shared browser or a gateway group. |

Hosted ACP bridge operators can enable composer dictation using `--codex-dictation-auth /absolute/path/to/auth.json` on the WebSocket bridge or the restricted SSH launcher. Use the host’s existing Codex ChatGPT authentication file. The bridge advertises the relay as `agentCapabilities._meta["riptide.app/dictation"] = 1` and carries the audio on the paired endpoint. [Relay configuration](../README.md#composer-dictation)

[iPhone simulator capture of Fast mode and a dictated draft](screenshots/agent-composer-parity.png)

## Pair an ACP runtime

1. Install and sign in to the runtime on the account that will run its ACP process. Choose an absolute host workspace and an existing, reloadable session in that workspace.

   ```sh
   python /path/to/riptide/Host/acp_setup.py --workspace /srv/agent-workspace -- /path/to/devin acp
   ```

   The setup tool requires Python 3.11 or later. Add `--session SESSION_ID` before `--` to verify that ID reopens. If there is no existing chat, `--create` asks the runtime to create an empty one and checks that a fresh process can reopen it. The tool discards replayed messages and sends no prompt.

2. Expose the stdio launcher with [pinned SSH](../README.md#direct-acp-over-ssh) or the private WebSocket bridge. For WebSocket, install [the host dependency](../Host/requirements.txt), then create a unique bearer token in a mode-`0600` file. Run the bridge from the workspace under the runtime’s host account and put it behind a certificate-validated TLS proxy on your private network. Forward the Authorization header to the bridge’s loopback address.

   ```sh
   python /path/to/riptide/Host/acp_bridge.py --token-file /private/path/to/token -- /path/to/agent acp
   ```

3. Choose the provider in Riptide, or choose **ACP-compatible agent** and enter its name. Enter the host connection, workspace and main chat ID. For WebSocket, enter the bridge’s `wss://…/acp` URL and host token. Provider credentials stay on the host. Pairing validates the existing chat before storing the connection.

## Implement an adapter

- Keep agent authorization, execution, and transcript storage in the runtime. Use [ACP v1 JSON-RPC](https://agentclientprotocol.com/protocol/v1/overview), with one message per line over stdio or one message per WebSocket frame. Return protocol version `1` to `initialize`.
- Advertise `loadSession: true`. For `session/load`, verify the requested session ID belongs to the supplied adapter workspace, replay its history through `session/update`, and then return. Reject unknown IDs and mismatched workspaces. Preserve stable, unique IDs across process restarts. Implement `session/new` for side chats.
- Advertise `sessionCapabilities.list` only if you implement listing. Include each session’s `cwd` and a cursor when paginating. Riptide scopes listed chats to the paired workspace. Agents that omit listing can still reopen the paired Main Chat and recent side chats opened on this device.
- Stream replies through `session/update` and complete `session/prompt` when the turn ends. Handle `session/cancel` against that active turn. Ask for consent through `session/request_permission` and reissue still-pending requests after reconnect. The composer reads supported configuration, attachment and usage data from protocol capabilities and session events. Only advertise behaviors your adapter implements.
- Use `configOptions` for model, model configuration, intelligence and response speed. For live steering, advertise `agentCapabilities._meta["riptide.app/steering"] = 1` (and `"riptide.app/steering-attachments": 1` to accept ACP `prompt` blocks with images) and implement Riptide’s `_riptide/session/steer` request. The existing Hermes and OpenClaw adapters retain their compatible steering route. [ACP config options](https://agentclientprotocol.com/protocol/v1/session-config-options) · [Steering contract](../Host/compat/acp-steering.md)
- Pair under **ACP-compatible agent** to use the shared chat UI with no app code changes. For a named preset, add its label, icon and default transport while keeping the same ACP route. [Connector kinds](../Sources/RiptideCore/RemoteProfile.swift) · [Pairing form](../App/PairRemoteScreen.swift)

The [loopback ACP fixture](../Host/ux_acp_fixture.py) exercises authenticated WebSocket pairing, history replay, and streaming without a provider account. `--omit-session-list` exercises ACP v1 without the optional catalog. Run the Devin fixture with `--composer-controls` to exercise the standard ACP speed toggle and the dictation relay. [Simulator coverage](../UITests/UniversalAgentUITests.swift)
