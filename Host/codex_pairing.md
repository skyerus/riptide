# Pair Riptide with a Codex host

Run the Riptide bridge as the OS user who owns the Unix socket of the Codex
App Server that has your live chats. The managed Codex daemon publishes
`$CODEX_HOME/app-server-control/app-server-control.sock`. To use that daemon from
the Codex terminal UI, run `codex --remote unix://`. For an App Server with a
custom Unix socket, pass that socket path to both clients.

Install `Host/requirements.txt` in a Python 3.11+ environment. Create a private
directory for Riptide's device database and start the bridge. Substitute your
actual socket path.

```sh
mkdir -p -m 700 "$HOME/.config/riptide/codex-bridge"
riptide_device_store="$HOME/.config/riptide/codex-bridge/devices.sqlite3"

python Host/codex_unix_bridge.py --port 8768 \
  --socket /absolute/path/to/app-server-control.sock \
  --device-store "$riptide_device_store"
```

The bridge listens on `127.0.0.1`. On your private, certificate-validated TLS
ingress, proxy these two exact WebSocket paths to the bridge and preserve each
path, the WebSocket upgrade, and the Authorization header.

| Client-facing path | Bridge upstream |
| --- | --- |
| `/codex` | `http://127.0.0.1:8768/codex` |
| `/codex/pair` | `http://127.0.0.1:8768/codex/pair` |

Exclude Authorization, WebSocket frames, and request bodies from proxy
logging. Pair only devices you trust to read and operate the App Server.
The pairing route exchanges the invitation for device access on the bridge.
The `/codex` route connects authenticated devices to the existing App Server.

## Issue a single-use invitation

In a second shell on the Mac, run the local pairing command. Use the
client-facing `wss://` endpoint and the same absolute database path.

```sh
riptide_device_store="$HOME/.config/riptide/codex-bridge/devices.sqlite3"

python Host/codex_device_pairing.py --device-store "$riptide_device_store" \
  issue 'wss://mac.example.internal/codex' --name 'My Mac'
```

The command prints an invitation for **Codex → Enter pairing code** in Riptide.
To show it as a QR code in the Mac setup window, build the helper from the
repository root and send a fresh invitation to an owner-only temporary file.

```sh
swiftc -parse-as-library Host/codex_pairing.swift \
  Sources/RiptideCore/{CodexPairingCode,RemotePairingFields}.swift \
  -o /tmp/riptide-codex-pairing

riptide_invitation_file="$(mktemp -t riptide-codex-invitation)"
python Host/codex_device_pairing.py --device-store "$riptide_device_store" \
  issue 'wss://mac.example.internal/codex' --name 'My Mac' > "$riptide_invitation_file" &&
  /tmp/riptide-codex-pairing --invitation-file "$riptide_invitation_file"
rm -f -- "$riptide_invitation_file"
```

In Riptide, choose **Codex → Scan pairing code**. Keep the payload private until
redeemed. The optional host label appears in Riptide.
Invitations last five minutes by default and accept `--ttl` of 1–900 seconds.
Issue a fresh invitation for each device.

When you confirm the invitation in Riptide, the phone creates its own
credential. An interrupted redemption can be retried with that same credential
until the invitation expires, while the device remains active.

## List or revoke devices on the host

```sh
python Host/codex_device_pairing.py --device-store "$riptide_device_store" list

python Host/codex_device_pairing.py --device-store "$riptide_device_store" \
  revoke DEVICE_ID
```

Use the ID from `list`. The list includes display names and Unix timestamps
for pairing and revocation. The bridge checks connected devices every half
second and closes revoked sessions. To re-enrol a revoked device, issue a new
invitation.

The mode-0600 SQLite database stores SHA-256 digests and device metadata.
Keep it and any backup in an owner-only directory. Use SQLite's online backup
facility or stop the bridge and pairing commands before taking a snapshot.
Restoring an older snapshot can restore revoked access or reopen a consumed
invitation. If you lose the current database, start with an empty device
store and issue fresh invitations.

## Existing shared-token connections

The bridge still accepts `--token-file /absolute/path/to/capability-token`.
The file must be mode 0600 and owned by the bridge user. Use `--token-file`
with `--device-store` if existing shared-token clients need to connect while
you migrate them. With only `--token-file`, proxy just `/codex`. Device
revocation applies to the issued device credential. Remove `--token-file`
and restart the bridge once clients have migrated to device credentials.

For an existing shared-token setup, use the Mac QR helper built above with
the endpoint and token file.

```sh
/tmp/riptide-codex-pairing 'wss://mac.example.internal/codex' \
  /absolute/path/to/capability-token 'My Mac'
```

Keep this legacy QR private because it contains the shared token.

## Reach the Mac through an existing VPS

The Mac can initiate an SSH reverse forward to a VPS with private TLS
ingress. Give the tunnel account a dedicated key and restrict it to a remote
forward on the chosen VPS loopback address and port.

```sh
ssh -NT -o ExitOnForwardFailure=yes \
  -R 127.0.0.1:18768:127.0.0.1:8768 codex-tunnel@your-vps
```

On the VPS, route the same WebSocket paths to its loopback port 18768. The
iPhone connects to the VPS's private TLS endpoint, so the Mac needs no
inbound connection.

### VPS with Tailscale Serve

Stage `Host/` from the chosen Riptide Git revision under
`/usr/local/libexec/riptide/codex-relay/releases/<full-git-sha>/Host`.
Use a dedicated Ed25519 key on the Mac. Copy only its public key to the VPS,
then run `bash Host/deploy/codex-vps-relay.sh stage /path/to/mac-key.pub`
as root from the release directory. This prepares `riptide-codex-tunnel`,
which accepts the key only for the VPS loopback reverse forward shown below.
The installer validates the SSH configuration and reloads the SSH service.

On the Mac, start the existing bridge on loopback port 8768 and connect with
the dedicated key and a verified VPS host key.

```sh
ssh -NT -i /path/to/mac-key -o IdentitiesOnly=yes -o BatchMode=yes \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/path/to/pinned-known-hosts \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -R 127.0.0.1:18768:127.0.0.1:8768 riptide-codex-tunnel@your-vps
```

Sign the VPS and iPhone into the same private tailnet and enable tailnet
HTTPS. On the VPS, run `bash Host/deploy/codex-vps-relay.sh publish` from
the release directory. This adds Tailscale Serve TLS on port 8443 for the
loopback reverse forward. Issue the pairing QR code for
`wss://<vps-tailnet-hostname>:8443/codex`.

Sharing live turns requires the socket of the App Server that owns them. A
desktop app's stdio-owned App Server may have no supported socket. A separate
App Server using the same Codex home can reopen saved chats. OpenAI's
ChatGPT mobile Remote uses its own enrollment flow.
