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
