#!/bin/bash
set -euo pipefail

# Run on the VPS from a versioned Riptide Host release.
deployment_dir=$(cd -- "$(dirname -- "$0")" && pwd)
tunnel_user=riptide-codex-tunnel
tunnel_port=18768
https_port=8443
ssh_config=/etc/ssh/sshd_config.d/90-riptide-codex-tunnel.conf
authorized_keys=/etc/ssh/riptide-codex-tunnel.authorized_keys

fail() { printf '%s\n' "$*" >&2; exit 1; }

stage() (
    local key_file=$1
    local key_type key_data root_before tunnel_config candidate
    [[ -f "$key_file" && $(wc -l < "$key_file") == 1 ]] || fail "Provide one SSH public key file."
    read -r key_type key_data _ < "$key_file"
    [[ "$key_type" == ssh-ed25519 && "$key_data" =~ ^[A-Za-z0-9+/]+=*$ ]] || fail "Use an Ed25519 SSH key."
    ssh-keygen -lf "$key_file" >/dev/null
    systemctl is-active --quiet ssh.service
    root_before=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1)

    candidate=$(mktemp)
    new_config=0
    new_keys=0
    trap 'rm -f -- "$candidate"; if (( new_config )); then rm -f -- "$ssh_config"; fi; if (( new_keys )); then rm -f -- "$authorized_keys"; fi' EXIT
    printf 'restrict,port-forwarding,permitlisten="127.0.0.1:%s" %s %s\n' "$tunnel_port" "$key_type" "$key_data" > "$candidate"

    if [[ -e "$ssh_config" ]]; then
        cmp -s "$deployment_dir/riptide-codex-tunnel.sshd.conf" "$ssh_config" || fail "The existing tunnel SSH policy differs."
    fi
    if [[ -e "$authorized_keys" ]]; then
        cmp -s "$candidate" "$authorized_keys" || fail "The existing tunnel key differs."
    fi
    if ! getent passwd "$tunnel_user" >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$tunnel_user"
    fi
    [[ $(getent passwd "$tunnel_user" | cut -d: -f6,7) == '/nonexistent:/usr/sbin/nologin' ]] || fail "The tunnel user already has a different home or shell."

    if [[ ! -e "$authorized_keys" ]]; then
        new_keys=1
        install -o root -g root -m 0644 -- "$candidate" "$authorized_keys"
    fi
    if [[ ! -e "$ssh_config" ]]; then
        new_config=1
        install -o root -g root -m 0644 -- "$deployment_dir/riptide-codex-tunnel.sshd.conf" "$ssh_config"
    fi
    if ! sshd -t || [[ $(sshd -T -C user=root,host=localhost,addr=127.0.0.1) != "$root_before" ]]; then
        printf '%s\n' "SSH validation failed. The new tunnel files will be removed." >&2
        return 1
    fi
    tunnel_config=$(sshd -T -C "user=$tunnel_user,host=localhost,addr=127.0.0.1")
    if ! grep -qx 'maxsessions 0' <<< "$tunnel_config" ||
       ! grep -qx 'allowtcpforwarding remote' <<< "$tunnel_config" ||
       ! grep -qx "permitlisten 127.0.0.1:$tunnel_port" <<< "$tunnel_config"; then
        printf '%s\n' "The effective tunnel restrictions do not match the deployment policy." >&2
        return 1
    fi
    if ! systemctl reload ssh.service; then return 1; fi
    new_config=0
    new_keys=0
    printf '%s\n' "Restricted SSH tunnel account staged."
)

publish() {
    local target="127.0.0.1:$tunnel_port"
    ss -H -lnt "sport = :$tunnel_port" | awk -v target="$target" '$4 != target { exit 1 } $4 == target { found = 1 } END { if (!found) exit 1 }' ||
        fail "Start the Mac reverse tunnel on the VPS loopback before publishing."
    tailscale status --json | python3 -c 'import json, sys; sys.exit(json.load(sys.stdin).get("BackendState") != "Running")' ||
        fail "Sign the VPS into the private tailnet before publishing."
    tailscale serve status --json | python3 -c '
import json, sys
config = json.load(sys.stdin)
port, target = sys.argv[1:]
listener = (config.get("TCP") or {}).get(port)
funnel = any(allowed and addr.endswith(":" + port) for addr, allowed in (config.get("AllowFunnel") or {}).items())
conflict = listener is not None and (listener.get("TCPForward") != target or not listener.get("TerminateTLS"))
sys.exit(funnel or conflict)
' "$https_port" "$target" || fail "The Tailnet TLS port already belongs to another route."
    tailscale serve --bg --tls-terminated-tcp="$https_port" "tcp://$target"
}

[[ $(id -u) == 0 ]] || fail "Run the VPS setup as root."
case ${1-} in
    stage) [[ $# == 2 ]] || fail "Provide the Mac tunnel public key file."; stage "$2" ;;
    publish) [[ $# == 1 ]] || fail "Publish does not take any arguments."; publish ;;
    *) fail "Usage: $0 stage /path/to/mac-key.pub | publish" ;;
esac
