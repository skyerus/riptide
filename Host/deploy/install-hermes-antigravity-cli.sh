#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $EUID != 0 || "$(uname -s -m)" != "Linux x86_64" ]]; then
    echo "Run this installer as root on the Linux x86_64 Hermes host." >&2
    exit 2
fi

# Artifact and SHA-512 published in Google's official CLI linux_amd64 manifest.
version=1.5.22
artifact="https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.22-5241614164164608/linux-x64/cli_linux_x64.tar.gz"
sha512=eeaee801572073a8fa8c1b9faaac62fd2d7e9b76e8b9bd27d5f14707cfa5c64ee8661e08e57ebba8a25efe0714c5fe9d029a29e0412c352eb6714c9699d1fb35
release="/usr/local/libexec/riptide/antigravity/$version"
policy="$(dirname -- "$0")/riptide-antigravity-root.apparmor"
command -v apparmor_parser >/dev/null
apparmor_parser --skip-kernel-load --skip-read-cache "$policy"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

curl --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
    --fail --silent --show-error --location "$artifact" -o "$scratch/agy.tar.gz"
printf '%s  %s\n' "$sha512" "$scratch/agy.tar.gz" | sha512sum --check
tar -xOzf "$scratch/agy.tar.gz" antigravity > "$scratch/agy"
test -s "$scratch/agy"

install -d -o root -g root -m 0755 "$release"
install -o root -g root -m 0700 "$scratch/agy" "$release/agy"
ln -sfn "$version" "/usr/local/libexec/riptide/antigravity/current"
install -o root -g root -m 0644 "$policy" /etc/apparmor.d/riptide-antigravity-root
apparmor_parser --replace --skip-read-cache /etc/apparmor.d/riptide-antigravity-root
printf 'Installed Google Antigravity CLI %s at %s/agy (current -> %s)\n' "$version" "$release" "$version"
