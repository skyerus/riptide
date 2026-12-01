#!/bin/bash
set -euo pipefail

deploy=$(cd -- "$(dirname -- "$0")" && pwd)
release=$(cd -- "$deploy/../.." && pwd)
device=riptide-codex-device
tunnel=riptide-codex-tunnel

fail() { printf '%s\n' "$*" >&2; exit 1; }
config_file() { printf '/etc/ssh/sshd_config.d/90-%s.conf\n' "$1"; }
key_file() { printf '/etc/ssh/%s.authorized_keys\n' "$1"; }
effective_config() { sshd -T -C "user=$1,host=localhost,addr=127.0.0.1"; }

install_policy() (
    local account=$1 shell=$2 config keys backup root_before effective
    config=$(config_file "$account")
    keys=$(key_file "$account")
    backup=$(mktemp)
    had_config=0
    installed=0
    trap 'if (( installed )); then if (( had_config )); then install -m 644 -- "$backup" "$config"; else rm -f -- "$config"; fi; fi; rm -f -- "$backup"' EXIT
    if [[ -e "$config" ]]; then
        cat -- "$config" > "$backup"
        had_config=1
    fi
    systemctl is-active --quiet ssh.service
    root_before=$(effective_config root)
    if ! getent passwd "$account" >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell "$shell" "$account"
    fi
    [[ $(getent passwd "$account" | cut -d: -f6,7) == "/nonexistent:$shell" ]] ||
        fail "Existing SSH account has a different home or shell."
    if [[ ! -e "$keys" ]]; then install -m 644 /dev/null "$keys"; fi
    installed=1
    sed "s|@RELEASE@|$release|g" "$deploy/$account.sshd.conf" > "$config"
    chmod 644 "$config"
    sshd -t
    [[ $(effective_config root) == "$root_before" ]] || fail "The effective root SSH config changed."
    effective=$(effective_config "$account")
    grep -Fxq "authorizedkeysfile $keys" <<< "$effective"
    if [[ "$account" == "$tunnel" ]]; then
        grep -Fxq 'permitlisten 127.0.0.1:18768' <<< "$effective"
        grep -Fxq 'allowtcpforwarding remote' <<< "$effective"
        grep -Fxq 'maxsessions 0' <<< "$effective"
    else
        grep -Fxq 'authorizedkeyscommand none' <<< "$effective"
        grep -Fxq 'trustedusercakeys none' <<< "$effective"
        grep -Fxq 'disableforwarding yes' <<< "$effective"
        grep -Fxq "forcecommand $release/venv/bin/python -I $release/Host/codex_ssh_relay.py" <<< "$effective"
    fi
    systemctl reload ssh.service
    installed=0
    printf 'Staged restricted SSH account %s\n' "$account"
)

authorize_key() (
    local account=$1 public_key=$2 key_type key_data entry keys candidate
    [[ -f "$public_key" ]] || fail "Provide an Ed25519 public key file."
    read -r key_type key_data _ < "$public_key"
    [[ "$key_type" == ssh-ed25519 && "$key_data" =~ ^[A-Za-z0-9+/]+=*$ ]] ||
        fail "Provide an Ed25519 public key."
    [[ $(wc -l < "$public_key") == 1 ]] || fail "Provide one public key."
    ssh-keygen -lf "$public_key"
    keys=$(key_file "$account")
    [[ -f "$keys" && -f "$(config_file "$account")" ]] || fail "Stage this SSH account first."
    if [[ "$account" == "$tunnel" ]]; then
        entry="restrict,port-forwarding,permitlisten=\"127.0.0.1:18768\" $key_type $key_data"
        [[ ! -s "$keys" ]] || grep -Fxq -- "$entry" "$keys" || fail "The Mac tunnel key already exists."
    else
        entry="restrict $key_type $key_data"
    fi
    if ! grep -Fxq -- "$entry" "$keys"; then
        candidate=$(mktemp "${keys}.XXXXXX")
        trap 'rm -f -- "$candidate"' EXIT
        cat -- "$keys" > "$candidate"
        printf '%s\n' "$entry" >> "$candidate"
        chmod 644 "$candidate"
        mv -f -- "$candidate" "$keys"
    fi
)

[[ $(id -u) == 0 ]] || fail "Run the VPS setup as root."
[[ "$release" =~ ^/usr/local/libexec/riptide/codex-relay/releases/[a-f0-9]{40}$ ]] ||
    fail "Use a versioned Codex relay release directory."
exec 9>/run/lock/riptide-codex-relay.lock
flock -x 9
case ${1-} in
    stage-device)
        [[ $# == 1 ]] || fail "Usage: $0 stage-device"
        "$release/venv/bin/python" -I -c 'from websockets.asyncio.client import connect'
        install_policy "$device" /bin/sh
        ;;
    stage-tunnel)
        [[ $# == 2 ]] || fail "Usage: $0 stage-tunnel /path/to/mac-key.pub"
        install_policy "$tunnel" /usr/sbin/nologin
        authorize_key "$tunnel" "$2"
        ;;
    authorize-device)
        [[ $# == 2 ]] || fail "Usage: $0 authorize-device /path/to/iphone-key.pub"
        authorize_key "$device" "$2"
        ;;
    *) fail "Usage: $0 stage-device | stage-tunnel /path/to/mac-key.pub | authorize-device /path/to/iphone-key.pub" ;;
esac
