# Retired Riptide Codex connector

Riptide's direct Codex connection and its dedicated VPS relay have been retired. The native ChatGPT and Codex device connection uses its own enrollment.

If an existing Riptide VPS still has the dedicated relay, stage `Host/deploy/retire-codex-vps.sh` from the current Git revision at `/usr/local/libexec/riptide/retirements/<full-git-sha>/retire-codex-vps.sh` and run it as root. It removes the two `riptide-codex-*` SSH accounts, key files, scoped SSH configuration, and relay releases. It verifies that SSH and the existing Hermes services are healthy before and after the change.
