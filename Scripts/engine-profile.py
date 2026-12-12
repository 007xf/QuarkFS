"""Build and offline verification of QuarkFS's source-pinned request identity profile."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PRISTINE = "9e3cebfac5e93d253c5e99f87cd6c219c5b8e68b3b5365ea8577b97248a274f8"
PREPARED = "de1ef6fb057ba496676c4b9499a4e7501471106df72b26cbc612bf5cd260e418"
IDENTITY = "QuarkFS"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def prepared(data):
    if digest(data) != PRISTINE:
        raise ValueError("unexpected provider source; update the pinned source and review the profile")
    text = data.decode("utf-8")
    def transform(pattern, replacement):
        nonlocal text
        text, count = re.subn(pattern, lambda m: replacement(m), text, flags=re.MULTILINE)
        if count != 1:
            raise ValueError("pinned provider structure did not match the reviewed profile")
    transform(r'^(\s*defaultUserAgent[ \t]*=[ \t]*)"[^"\n]+"$', lambda m: m[1] + '"' + IDENTITY + '"')
    # Keep QR login native. Preserve the pinned Drive API Origin and Referer
    # used in 1.2.2. The content client is separate and gets neither header.
    transform(r'^\treq\.Header\.Set\("Origin", [^\n]+\)\n', lambda _: '\treq.Header.Set("User-Agent", defaultUserAgent)\n')
    transform(r'^\treq\.Header\.Set\("Referer", [^\n]+\)\n', lambda _: '')
    out = text.encode("utf-8")
    if digest(out) != PREPARED:
        raise ValueError("provider output digest did not match")
    return out


def verify(engine):
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith("RCLONE_")}
    process = subprocess.run([str(engine.resolve()), "config", "providers", "--config", os.devnull],
                             env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=35, check=True)
    info = json.loads(process.stdout)
    providers = [p for p in info if p.get("Prefix") == "quark"]
    if len(providers) != 1 or [o.get("Default") for o in providers[0]["Options"] if o.get("Name") == "user_agent"] != [IDENTITY]:
        raise ValueError("bundled engine does not have the reviewed QuarkFS client profile")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["prepare", "verify"])
    parser.add_argument("target", type=Path)
    args = parser.parse_args()
    if args.command == "prepare":
        args.target.write_bytes(prepared(args.target.read_bytes()))
        print("Pinned provider source prepared and SHA-256 verified.")
    else:
        verify(args.target)
        print("Bundled provider identity verified (offline).")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
        print("Engine profile check failed: " + str(error), file=sys.stderr)
        sys.exit(1)
