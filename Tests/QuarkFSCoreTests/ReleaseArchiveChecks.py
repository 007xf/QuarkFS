"""Offline gate after Scripts/03: pass a trusted ZIP SHA-256, not a self-computed expectation.
Optional --exercise-engine SHA256 pins the tested executable before running EngineIntegration.py.
Never opens the app, mounts a volume, installs or publishes anything.
"""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from zipfile import ZipFile

TESTS = Path(__file__).resolve().parent
REPO = TESTS.parents[1]


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


def check_digest(stream, expected):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    require(digest.hexdigest() == expected.lower(), "SHA-256 mismatch: " + Path(stream.name).name)


def extract(stream, folder):
    # Mirror the release archive's ordinary POSIX files. No escaping paths,
    # symlinks, duplicate targets or Finder sidecars in an installable ZIP.
    with ZipFile(stream) as archive:
        for entry in archive.infolist():
            parts = entry.filename.rstrip("/").split("/")
            mode = entry.external_attr >> 16
            require(parts[0] == "QuarkFS.app" and all(
                p not in ("", ".", "..", "__MACOSX") and not p.startswith("._") for p in parts
            ), "unexpected archive path")
            path = folder.joinpath(*parts)
            if entry.is_dir():
                require(stat.S_ISDIR(mode), "unexpected archive directory type")
                continue
            require(stat.S_ISREG(mode), "non-regular file in release")
            path.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as src, path.open("xb") as dst:
                shutil.copyfileobj(src, dst)
            path.chmod(mode & 0o755)


def check_binary(binary):
    arch = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).strip()
    require(arch == "arm64" and os.access(binary, os.X_OK), "expected executable arm64: " + binary.name)
    load = subprocess.check_output(["/usr/bin/otool", "-l", binary], text=True)
    target = re.search(r"\bplatform\s+(?:1|MACOS)\s+minos\s+([0-9.]+)", load)
    require(target and tuple(map(int, target[1].split("."))) <= (14, 0, 0),
            "deployment target must support macOS 14.0: " + binary.name)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("archive", type=Path)
parser.add_argument("sha256")
parser.add_argument("--exercise-engine", metavar="ENGINE_SHA256")
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix="QuarkFS-archive-") as work:
    folder = Path(work)
    with args.archive.open("rb") as stream:
        check_digest(stream, args.sha256)
        stream.seek(0)
        extract(stream, folder)
    app = folder / "QuarkFS.app"
    engine = app / "Contents/Resources/Engine/rclone"
    check_binary(app / "Contents/MacOS/QuarkFS")
    check_binary(engine)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", engine], check=True)
    subprocess.run([sys.executable, "-I", "-B", TESTS / "ReleaseContractChecks.py", app], check=True)
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        require((REPO / name).read_bytes() == (app / "Contents/Resources/Documentation" / name).read_bytes(),
                "license or notice mismatch: " + name)
    print("PASS: extracted ZIP, digest, signatures, arm64, deployment and notices (not notarization)", flush=True)
    if args.exercise_engine is not None:
        with engine.open("rb") as stream:
            check_digest(stream, args.exercise_engine)
        subprocess.run([sys.executable, "-I", "-B", TESTS / "EngineIntegration.py", engine],
                       check=True, cwd=work, env={"HOME": work, "TMPDIR": work, "PATH": "/usr/bin:/bin"})
