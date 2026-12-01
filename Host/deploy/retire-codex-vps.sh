#!/bin/bash
set -euo pipefail

source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
relay_root=/usr/local/libexec/riptide/codex-relay
accounts=(riptide-codex-device riptide-codex-tunnel)
fail() { printf '%s\n' "$*" >&2; exit 1; }

[[ $(id -u) == 0 ]] || fail "Run the Riptide Codex retirement as root."
[[ "$source_dir" =~ ^/usr/local/libexec/riptide/retirements/[a-f0-9]{40}$ ]] ||
    fail "Run the script from a versioned Riptide retirement directory."
[[ $(realpath -m -- "$relay_root") == "$relay_root" ]] || fail "The relay directory resolves elsewhere."
exec 9>/run/lock/riptide-codex-relay.lock
flock -x 9

services=(ssh.service hermes-gateway.service riptide-hermes-attention.service)
for service in "${services[@]}"; do systemctl is-active --quiet "$service"; done
hermes_before=$(systemctl show --value -p MainPID "${services[@]:1}")
sshd -t
root_before=$(sshd -T -C 'user=root,host=localhost,addr=127.0.0.1')
default_before=$(sshd -T -C 'user=nobody,host=localhost,addr=127.0.0.1')

for account in "${accounts[@]}"; do
    shell=/bin/sh
    if [[ "$account" == riptide-codex-tunnel ]]; then shell=/usr/sbin/nologin; fi
    if record=$(getent passwd "$account"); then
        IFS=: read -r name _ uid _ _ home existing_shell <<< "$record"
        [[ "$name" == "$account" && "$uid" != 0 && "$home" == /nonexistent && "$existing_shell" == "$shell" ]] ||
            fail "Unexpected account configuration for $account."
        [[ $(getent passwd | awk -F: -v uid="$uid" '$3 == uid { print $1 }') == "$account" ]] ||
            fail "The UID for $account is not exclusive."
    fi
    policy="/etc/ssh/sshd_config.d/90-$account.conf"
    keys="/etc/ssh/$account.authorized_keys"
    for file in "$policy" "$keys"; do
        [[ ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] || fail "Unexpected file type at $file."
    done
    if [[ -f "$policy" ]]; then
        [[ $(awk '/^[[:space:]]*[Mm]atch[[:space:]]/ { $1=$1; print }' "$policy") == $'Match User '"$account"$'\nMatch all' ]] ||
            fail "The SSH drop-in for $account has unexpected scope."
    fi
done

backup=$(mktemp -d)
restore=1
cleanup() {
    if (( restore )); then
        for account in "${accounts[@]}"; do
            if [[ -f "$backup/90-$account.conf" ]]; then
                mv -- "$backup/90-$account.conf" "/etc/ssh/sshd_config.d/90-$account.conf"
            fi
            if [[ -f "$backup/$account.authorized_keys" ]]; then
                mv -- "$backup/$account.authorized_keys" "/etc/ssh/$account.authorized_keys"
            fi
        done
        sshd -t && systemctl reload ssh.service
    fi
    rm -rf -- "$backup"
}
trap cleanup EXIT

for account in "${accounts[@]}"; do
    for path in "/etc/ssh/sshd_config.d/90-$account.conf" "/etc/ssh/$account.authorized_keys"; do
        if [[ -e "$path" ]]; then mv -- "$path" "$backup/"; fi
    done
done
sshd -t
[[ $(sshd -T -C 'user=root,host=localhost,addr=127.0.0.1') == "$root_before" ]] || fail 'Root SSH policy changed.'
[[ $(sshd -T -C 'user=nobody,host=localhost,addr=127.0.0.1') == "$default_before" ]] || fail 'Default SSH policy changed.'
systemctl reload ssh.service
restore=0

for account in "${accounts[@]}"; do
    if record=$(getent passwd "$account"); then
        uid=$(cut -d: -f3 <<< "$record")
        pkill -TERM -u "$uid" || true
        for attempt in {1..20}; do
            if ! pgrep -u "$uid" >/dev/null; then break; fi
            sleep 0.2
        done
        if pgrep -u "$uid" >/dev/null; then fail "An existing $account session did not terminate."; fi
        userdel "$account"
        if group=$(getent group "$account"); then
            IFS=: read -r _ _ gid members <<< "$group"
            if [[ -z "$members" && -z $(getent passwd | awk -F: -v gid="$gid" '$4 == gid { print $1 }') ]]; then
                groupdel "$account"
            fi
        fi
    fi
done

if [[ -n $(ss -H -ltn 'sport = :18768') ]]; then fail 'The dedicated Codex tunnel port still has a listener.'; fi
rm -rf --one-file-system -- "$relay_root"
for service in "${services[@]}"; do systemctl is-active --quiet "$service"; done
[[ $(systemctl show --value -p MainPID "${services[@]:1}") == "$hermes_before" ]] || fail 'A Hermes service restarted.'
printf '%s\n' 'Riptide Codex relay removed. SSH and Hermes services are healthy.'
