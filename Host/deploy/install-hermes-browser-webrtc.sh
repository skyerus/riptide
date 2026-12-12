#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID != 0 || $# != 1 || "$1" != /* || ! -x "$1" ]]; then
    echo "Run as root with the absolute Hermes Python executable." >&2
    exit 2
fi

hermes_python=$1
requirements="$(dirname -- "$0")/requirements-antigravity-call.txt"

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-remove \
    ffmpeg xclip x11-xserver-utils x11-utils python3-venv

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
python3 -m venv "$scratch/pip"
"$scratch/pip/bin/python" -m pip --python "$hermes_python" install --only-binary=:all: -r "$requirements" websockets Pillow
"$hermes_python" -IB -c 'import aiortc, av, websockets, PIL'
