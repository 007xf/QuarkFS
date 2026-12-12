"""Offline source/bundle release contract; optional positional path to an extracted app."""
import plistlib
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


with (REPO / "Resources/Info.plist").open("rb") as f:
    expected = plistlib.load(f)
version = expected["CFBundleShortVersionString"]
build = expected["CFBundleVersion"]
require(re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version), "invalid release version")
require(re.fullmatch(r"[1-9][0-9]*", build), "invalid build number")
require(expected.get("CFBundleIdentifier") == "com.holmes.QuarkFS" and expected.get("CFBundleExecutable") == "QuarkFS"
        and expected.get("LSMinimumSystemVersion") == "14.0" and expected.get("LSArchitecturePriority") == ["arm64"],
        "unexpected app identity or deployment target")
for f, header in [
    ("README.md", f"## What's new in {version} (build {build})"),
    ("README.zh-CN.md", f"## {version}（构建 {build}）的新内容"),
    ("05 更新记录.md", f"# QuarkFS {version}（构建 {build}）")
]:
    require(header in (REPO / f).read_text(encoding="utf-8").splitlines(), f"release notes/plist mismatch: {f}")
if len(sys.argv) > 1:
    require(len(sys.argv) == 2, "expected at most one app path")
    app = Path(sys.argv[1])
    with (app / "Contents/Info.plist").open("rb") as f:
        require(plistlib.load(f) == expected, "packaged plist differs from release source")
    for f in ["MacOS/QuarkFS", "Resources/Engine/rclone", "Resources/Documentation/rclone-COPYING"]:
        require((app / "Contents" / f).is_file(), f"missing component: {f}")
    for src, packaged in [("README.md", "README.md"), ("README.zh-CN.md", "README.zh-CN.md"),
                          ("05 更新记录.md", "CHANGELOG.md"), ("Resources/ThirdParty/rclone-COPYING", "rclone-COPYING")]:
        require((REPO / src).read_bytes() == (app / "Contents/Resources/Documentation" / packaged).read_bytes(),
                f"packaged documentation mismatch: {packaged}")
print(f"PASS: QuarkFS {version} build {build}, identity/architecture and release notes agree" +
      (" (extracted bundle verified)" if len(sys.argv) == 2 else ""))
