#!/usr/bin/env python3
"""Build the Riptide helper against the pinned Codex call libraries."""

import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile


CODEX_REVISION = "fcff6f6317b59220fa4a928b10c8f75cc706960d"
CODEX_REPOSITORY = "https://github.com/openai/codex.git"
PACKAGE = "riptide-codex-voice"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def build(destination, upstream=None, cargo="cargo"):
    source = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="riptide-codex-voice-") as scratch:
        work = Path(scratch)
        checkout = work / "codex"
        if upstream is None:
            run("git", "init", "-q", str(checkout))
            run("git", "-C", str(checkout), "fetch", "--depth=1", "--no-tags", CODEX_REPOSITORY, CODEX_REVISION)
        else:
            run("git", "clone", "-q", "--no-checkout", "--shared", str(upstream), str(checkout))
        run("git", "-C", str(checkout), "checkout", "--detach", CODEX_REVISION)

        helper = work / "helper"
        helper.mkdir()
        for name in ("Cargo.toml", "Cargo.lock"):
            shutil.copyfile(source / name, helper / name)
        shutil.copytree(source / "src", helper / "src")
        target = work / "target"
        run(cargo, "build", "--locked", "--release", "--target-dir", str(target), cwd=helper)
        shutil.copy2(target / "release" / PACKAGE, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--upstream", type=Path, help="Local Git clone containing the pinned upstream revision.")
    parser.add_argument("--cargo", default="cargo")
    args = parser.parse_args()
    build(args.output.resolve(), upstream=args.upstream, cargo=args.cargo)


if __name__ == "__main__":
    main()
