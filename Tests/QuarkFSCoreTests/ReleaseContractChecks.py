"""Offline source/bundle release contract; optional positional path to an extracted app."""
import plistlib
import re
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit

REPO = Path(__file__).resolve().parents[2]


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


def check_readme_links(root, overview):
    # Check relative Markdown targets and the light/dark image paths offline.
    root = root.resolve()
    for name in ("README.md", "README.zh-CN.md", overview):
        text = (root / name).read_text(encoding="utf-8")
        for link, image in re.findall(r'\]\(([^)\s]+)\)|\bsrc(?:set)?="([^"]+)"', text):
            ref = urlsplit(link or image)
            if ref.scheme or ref.netloc or not ref.path:
                continue
            target = (root / unquote(ref.path)).resolve()
            require(root in target.parents and target.is_file(), f"broken local link: {name} -> {ref.path}")


check_readme_links(REPO, "01 项目说明.md")
core = REPO / "Sources/QuarkFSCore"
secretive = sorted([*core.glob("SaveShare*.swift"), *core.glob("Login*.swift"), core / "RcloneObscure.swift"])
require({"LoginRenewal.swift", "RcloneObscure.swift", "SaveShareEntry.swift"} <= {s.name for s in secretive}, "the files that handle the login are checked")
for source in secretive:
    # These files handle the cookie, passcodes and share tokens. What they may record goes through their callers.
    call = re.search(r"\b(?:print|debugPrint|dump|fputs|NSLog|os_log|Logger|OSLog)\s*\(|\bFileHandle\.standard(?:Error|Output)\b",
                     source.read_text(encoding="utf-8"))
    require(call is None, f"the save-share and login core must not log: {source.name}")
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
for f in ("README.md", "README.zh-CN.md", "02 安装与使用.md"):
    # The download and the checksum command next to it name the same file.
    named = set(re.findall(r"QuarkFS-([0-9.]+)-macOS-arm64\.zip", (REPO / f).read_text(encoding="utf-8")))
    require(named == {version}, f"another version's download: {f}: {sorted(named)}")
if len(sys.argv) > 1:
    require(len(sys.argv) == 2, "expected at most one app path")
    app = Path(sys.argv[1])
    with (app / "Contents/Info.plist").open("rb") as f:
        require(plistlib.load(f) == expected, "packaged plist differs from release source")
    for f in ["MacOS/QuarkFS", "Resources/Engine/rclone", "Resources/Documentation/rclone-COPYING"]:
        require((app / "Contents" / f).is_file(), f"missing component: {f}")
    docs = app / "Contents/Resources/Documentation"
    check_readme_links(docs, "PROJECT_OVERVIEW.md")
    for decision in (REPO / "docs/decisions").glob("*.md"):
        packaged = docs / "docs/decisions" / decision.name
        require(packaged.is_file() and packaged.read_bytes() == decision.read_bytes(),
                f"missing or stale architecture decision: {decision.name}")
    for src, packaged in [("README.md", "README.md"), ("README.zh-CN.md", "README.zh-CN.md"),
                          ("01 项目说明.md", "PROJECT_OVERVIEW.md"), ("04 免责声明.md", "DISCLAIMER.md"),
                          ("05 更新记录.md", "CHANGELOG.md"), ("Resources/ThirdParty/rclone-COPYING", "rclone-COPYING")]:
        content = (REPO / src).read_bytes()
        if packaged in ("README.md", "README.zh-CN.md", "PROJECT_OVERVIEW.md"):
            content = content.replace("(04%20免责声明.md)".encode(), b"(DISCLAIMER.md)")
            content = content.replace("(05%20更新记录.md)".encode(), b"(CHANGELOG.md)")
        require(content == (docs / packaged).read_bytes(),
                f"packaged documentation mismatch: {packaged}")
print(f"PASS: QuarkFS {version} build {build}, identity/architecture and release notes agree" +
      (" (extracted bundle verified)" if len(sys.argv) == 2 else ""))
