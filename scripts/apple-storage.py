#!/usr/bin/env python3
"""Standalone Apple build storage. Run clean only when this checkout is idle."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys

REPO = Path(__file__).resolve().parents[1]
DEV = Path("/") / "Volumes" / "Dev"
GB = 10**9


def preflight():
    free = shutil.disk_usage("/").free
    if sys.platform == "darwin" and free < 50 * GB:
        print(f"warning: {free / GB:.1f} GB free internally (below 50 GB). "
              "Review unused build output before starting more builds.", file=sys.stderr)


def scratch(clean=False):
    configured = os.environ.get("DEV_BUILD_ROOT")
    base = Path(configured).expanduser() if configured else DEV / "build"
    if not base.is_absolute():
        sys.exit("DEV_BUILD_ROOT must be absolute")
    resolved = base.resolve()
    if (resolved == DEV or DEV in resolved.parents) and not DEV.is_mount():
        if clean and sys.platform == "darwin":
            print("Dev is offline. Only local scratch can be cleaned.", file=sys.stderr)
        elif configured:
            print("warning: Dev is offline, using local scratch", file=sys.stderr)
        base = REPO / ".build"
    # A recreated worktree at the same path must not inherit old scratch.
    identity = f"{REPO}:{REPO.stat().st_ino}"
    tag = hashlib.sha256(os.fsencode(identity)).hexdigest()[:16]
    return base / f"apple-{tag}"


def managed(path, clean):
    marker = path / ".checkout"
    if path.is_symlink() or marker.is_symlink():
        sys.exit(f"Refusing symlinked scratch: {path}")
    if not path.exists():
        if clean:
            return
        path.mkdir(parents=True, mode=0o700)
        marker.write_text(str(REPO))
    if not marker.is_file() or marker.read_text() != str(REPO):
        sys.exit(f"Unrecognized build directory: {path}")
    if clean:
        shutil.rmtree(path)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["root", "swift", "check", "clean"])
    action = parser.parse_args().action
    if action != "clean":
        preflight()
    if action == "check":
        return
    if action == "swift" and os.environ.get("SCRATCH_PATH"):
        print(os.environ["SCRATCH_PATH"])
        return
    # Serialize creation and marking across parallel make recipes.
    fd = os.open(REPO, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        local = REPO / ".build"
        if local.is_symlink():
            sys.exit("Refusing a redirected .build directory")
        if action == "clean":
            path = scratch(clean=True)
            for candidate in {path, local / path.name}:
                managed(candidate, True)
            return
        if action == "swift" and (REPO / ".git").is_dir():
            path = local
        else:
            path = managed(scratch(), False)
            if action == "swift":
                path = path / "swift"
        if path.is_symlink():
            sys.exit(f"Refusing symlinked scratch: {path}")
        path.mkdir(exist_ok=True)
        if sys.platform == "darwin" and (local == path or local in path.parents):
            subprocess.run(["tmutil", "addexclusion", str(local)], stdout=subprocess.DEVNULL)
        print(path)
    finally:
        os.close(fd)


if __name__ == "__main__":
    main()
