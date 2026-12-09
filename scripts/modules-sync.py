#!/usr/bin/env python3
"""Seed and upgrade the feature-app folder from the image into the volume.

`modules/` is a symlink to /data/modules. That is what makes the App Store
authoritative (a removed app stays removed across rebuilds), but it also means
the image's copy of a *built-in* app stops being the thing that runs the moment
the volume has one. This script closes that gap:

  * first boot: copy every module from the image
  * later boots: copy a module the volume does not have, unless the operator
    removed that name (apps-removed.txt, written by appstore.psm1)
  * later boots: replace a module whose image version is newer than the volume's
    - so shipping a fix in a new image actually reaches an existing install
  * never touch the volume's copy when the versions are equal or older

Exit code is always 0: a failure here must not stop the app booting.
"""
import json
import os
import shutil
import sys


def version_of(folder):
    p = os.path.join(folder, "module.json")
    try:
        # utf-8-sig, not utf-8: a manifest edited on Windows can carry a BOM, and
        # plain utf-8 then raises on line 1. That made version_of return () for the
        # *image* copy, so it compared as older than everything and a new module
        # version never reached the volume - a silent no-upgrade, which is the one
        # failure this script must not have.
        with open(p, encoding="utf-8-sig") as f:
            d = json.load(f)
    except Exception:
        return ()
    raw = str(d.get("version") or "0").strip()
    parts = []
    for bit in raw.replace("-", ".").split("."):
        try:
            parts.append(int(bit))
        except ValueError:
            parts.append(0)
    return tuple(parts)


def main():
    image = sys.argv[1] if len(sys.argv) > 1 else "/app/modules"
    volume = sys.argv[2] if len(sys.argv) > 2 else "/data/modules"
    removed_file = sys.argv[3] if len(sys.argv) > 3 else "/data/apps-removed.txt"

    if not os.path.isdir(image):
        print("[modules] no image modules at %s" % image)
        return 0

    removed = set()
    try:
        with open(removed_file, encoding="utf-8") as f:
            removed = {line.strip() for line in f if line.strip()}
    except FileNotFoundError:
        pass

    first_boot = not os.path.isdir(volume)
    os.makedirs(volume, exist_ok=True)

    copied = upgraded = skipped = 0
    for name in sorted(os.listdir(image)):
        src = os.path.join(image, name)
        if not os.path.isdir(src):
            continue
        dst = os.path.join(volume, name)
        if name in removed:
            print("[modules] %s was removed by the operator - not restoring" % name)
            skipped += 1
            continue
        if not os.path.exists(dst):
            shutil.copytree(src, dst)
            copied += 1
            print("[modules] %s: installed from the image" % name)
            continue
        if version_of(src) > version_of(dst):
            old = version_of(dst)
            shutil.rmtree(dst, ignore_errors=True)
            shutil.copytree(src, dst)
            upgraded += 1
            # Report the version that was replaced, not the one just copied: the
            # first version of this line printed the new number twice
            # ("upgraded 1.5 -> 1.5"), which reads like a no-op.
            print("[modules] %s: upgraded %s -> %s"
                  % (name, ".".join(map(str, old)) or "0",
                     ".".join(map(str, version_of(dst))) or "0"))
        # Equal or older: the volume copy is the one that runs, and it may hold
        # edits (or a store install) that the image knows nothing about.

    if first_boot:
        # Top-level files (a README, shared assets) come across on the first boot
        # only; after that the volume is the truth.
        for name in sorted(os.listdir(image)):
            src = os.path.join(image, name)
            if os.path.isfile(src) and not os.path.exists(os.path.join(volume, name)):
                shutil.copy2(src, os.path.join(volume, name))

    print("[modules] %d installed, %d upgraded, %d removed-not-restored"
          % (copied, upgraded, skipped))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # never block boot
        print("[modules] sync failed: %s" % exc)
        sys.exit(0)
