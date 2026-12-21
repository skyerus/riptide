# Live steering over ACP

Riptide sends `_riptide/session/steer` to inject follow-up input into an active ACP turn.

## Wire contract

- **Capabilities:** Advertise `agentCapabilities._meta["riptide.app/steering"] = 1` for text steering and `"riptide.app/steering-attachments": 1` to accept standard ACP `prompt` content blocks (e.g. text + images).
- **Request params:** `sessionId` plus either literal `text` or `prompt` content blocks, and optional `admissionId` (returned by gateway adapters so reconnected clients verify the active execution generation).
- **Response:** Return `{"status": "steered"}` once the active turn accepts the input, or `{"status": "idle"}` if no turn is running. If the extension is unavailable or refuses the request, Riptide keeps the draft in the composer; standard ACP connections fall back to Queue.

## Adapter staging

- **Hermes:** Stage the versioned compat patch stack (including `hermes-acp-execution-steering.patch` and `hermes-acp-steering-attachments.patch`) via `Host/deploy/stage-hermes-execution-runtime.py` against pinned Hermes revision `2e0157dd930767521e3f9ed1a7f61a7b59a0576d`, then stage matching host payloads with `Host/update_ssh_release.py`.
- **OpenClaw:** Apply `Host/compat/openclaw-acp-steering.patch` against OpenClaw `e088e2e019ee1a31bd577e72191578b3859dc5ea`. The gateway must enable `gateway.sessionControl.steeringEnabled` and authorize `sessions.steerTarget` and `sessions.steerActive` for an authenticated user with session write access.
