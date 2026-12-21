# Hermes execution runtime (Codex / Antigravity)

Hermes owns the paired session ID, canonical transcript, and workspace. On an Antigravity-enabled host, profiles switch between Codex and Antigravity while idle via ACP `configOptions` (`execution_runtime`, `model`, `thought_level`).

## Runtime architecture

- **Codex:** Runs through Hermes's native App Server adapter (configure `approval_policy = "on-request"` and `approvals_reviewer = "auto_review"` in the gateway's Codex config for **Approve for me**).
- **Antigravity:** Runs Google's authenticated `agy acp` as the gateway user. By default Hermes launches `agy acp --sandbox` and selects **Auto** mode over ACP (surfacing escalated approvals in the Hermes chat and refusing to run if Auto is unavailable). When Hermes yolo bypass is active, it launches `agy acp --dangerously-skip-permissions`. ACP updates renew Hermes's turn liveness watchdog up to the 1-hour hard turn cap.
- **Conversation seeding & resume:** The first Antigravity turn (or after intervening Codex turns) seeds Hermes instructions and a bounded transcript summary into a fresh ACP session and binds the returned conversation ID; subsequent Antigravity turns resume natively via `session/resume`. Returning to Codex reseeds a fresh thread with combined history.

## Versioned staging (pinned Hermes `2e0157dd930767521e3f9ed1a7f61a7b59a0576d`)

1. Install the Google CLI and scoped Ubuntu AppArmor profile as root via `bash Host/deploy/install-hermes-antigravity-cli.sh`, then sign in with `agy acp --gemini-dir .riptide-antigravity --login`.
2. Install daily SHA-512 verified harness auto-updates (`Host/deploy/riptide-harness-update.timer`) via `python3 Host/deploy/update-hermes-harnesses.py --install-timer`.
3. Stage the versioned runtime adapter and compat patches against a pinned checkout:
   ```sh
   python3 Host/deploy/stage-hermes-execution-runtime.py --hermes-source <pinned-checkout> --releases <abs-release-dir> --enable-all
   ```
   Use `--enable <profile-home> <workspace> --mcp-config <private-json>` for scoped MCP servers, and `--owned-codex-voice` when enabling native Codex WebRTC calls (`Host/deploy/stage-hermes-voice.py`).
4. Stage matching host wrappers with `Host/update_ssh_release.py` and drain/reload the gateway.

## Dictation and live calls

- **Dictation (`riptide-antigravity-dictation`):** Requires `ffmpeg` on Linux and a signed-in `riptide-antigravity` account; streams audio over loopback into unmodified CLI dictation and returns the unsent draft via external-editor handoff.
- **Live calls (`Host/deploy/install-hermes-antigravity-audio.sh`):** Uses per-call PulseAudio + WebRTC against a disposable per-call `HOME` SQLite snapshot of the active conversation. An `always_on` rule routes spoken requests through `answer_in_chat` back to Hermes so canonical workspace tools and approvals never contend on the live database.
