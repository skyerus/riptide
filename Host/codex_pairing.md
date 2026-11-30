# Pair a Codex host with a QR code

Start with an authenticated Codex App Server already reachable from the phone
through a certificate-validated private `wss://` endpoint. On that Mac, build
and run the Riptide setup window from the repository root.

```sh
swiftc -parse-as-library Host/codex_pairing.swift \
  Sources/RiptideCore/{CodexPairingCode,RemotePairingFields}.swift \
  -o /tmp/riptide-codex-pairing

/tmp/riptide-codex-pairing 'wss://mac.example.internal/codex' \
  /path/to/existing/capability-token 'My Mac'
```

The host name is optional. Use the existing capability-token file for your
private endpoint. The setup window keeps the QR code in memory.
Keep it private because the QR code contains that token.

In Riptide choose **Codex → Scan pairing code**. On Simulator, choose
**Copy pairing code** on the Mac, then **Enter pairing code** in Riptide
and paste it into the secure field. Keep the setup window open while you
paste. The Mac clears its copy after two minutes or when the window closes.
Review the imported host address, tap **Continue**, and choose a project or
**Pair host** after Riptide checks the signed-in account.

## Share an existing App Server over its Unix socket

Use the control socket of the process that owns the chats you want to steer.
The managed Codex daemon listens at
`$CODEX_HOME/app-server-control/app-server-control.sock`. The Codex terminal UI
can use that same daemon with `codex --remote unix://`. For an App Server
configured with a custom Unix socket, pass its path to both clients.

With the existing App Server already running, install `Host/requirements.txt`
in a Python 3.11+ environment and run the bridge as the OS user who owns the
socket. Substitute the existing daemon socket and mode-0600 capability token
file for your host.

```sh
python Host/codex_unix_bridge.py --port 8768 \
  --socket /absolute/path/to/app-server-control.sock \
  --token-file /absolute/path/to/capability-token
```

Route only `/codex` on your private TLS ingress to
`http://127.0.0.1:8768/codex`, preserving the WebSocket upgrade and Authorization
header. Pair Riptide to `wss://mac.example.internal/codex` with the same token.
Only give that token to devices you trust with the existing App Server. Keep
the bridge listener on loopback and exclude Authorization from proxy logs.

The bridge connects to the existing process, so a terminal UI connected to
that socket and Riptide can work with the same live turns. The local ChatGPT
desktop app may instead own its App Server through stdio. If that process
has no supported socket, this bridge cannot attach to its active turns. A
separate App Server using the same Codex home can reopen saved chats. OpenAI's
ChatGPT mobile Remote pairing uses its own enrollment flow.

### Reach the Mac through an existing VPS

The Mac can initiate an SSH reverse forward to a VPS with private TLS
ingress. Give the tunnel account a dedicated key and restrict it to a remote
forward on the chosen VPS loopback address and port. From the Mac, run:

```sh
ssh -NT -o ExitOnForwardFailure=yes \
  -R 127.0.0.1:18768:127.0.0.1:8768 codex-tunnel@your-vps
```

On the VPS, route the private TLS endpoint's `/codex` WebSocket path to
`http://127.0.0.1:18768/codex`. Preserve the Authorization header on the
forward and keep the upstream loopback-only. The iPhone connects to the
VPS's private TLS endpoint, so the Mac needs no inbound connection.
