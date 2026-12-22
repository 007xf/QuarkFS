#!/usr/bin/env python3
"""Real engine checks using disposable local files; never a cloud account."""
import base64
import http.client
import json
import os
import pathlib
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import xml.etree.ElementTree as ET

engine = str(pathlib.Path(sys.argv[1]).resolve())
# Mirrors RuntimeConfiguration.quarkClientUserAgent and the runtime config format.
QUARK_PC_USER_AGENT = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
                       "quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 "
                       "Safari/537.36 Channel/pckk_other_ch")
# Mirrors EngineLogOptions.arguments.
LOG_OPTIONS = ["--log-level", "NOTICE", "--log-file-max-size", "10M", "--log-file-max-backups", "1"]
USER, PASSWORD = "quarkfs", secrets.token_urlsafe(24)
AUTH = {"Authorization": "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()}
WRONG_AUTH = {"Authorization": "Basic " + base64.b64encode(f"{USER}:wrong-password".encode()).decode()}
# Never let a check reach a network service, even by mistake.
OFFLINE = dict(os.environ, HTTP_PROXY="http://127.0.0.1:9", HTTPS_PROXY="http://127.0.0.1:9", NO_PROXY="127.0.0.1")


def request(port, method, path="/", data=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        connection.request(method, path, body=data, headers=headers or {})
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=2)


BLOCK = 1024 * 1024
BLOCKS = 512
TREE = ("", "电影", "电影/时轨之门", "剧集")
LARGE = "电影/时轨之门/星环战记"
MARK1, MARK2 = "晴空物语", "雾港的回声"


def dav_path(name):
    return "/" + urllib.parse.quote(name, safe="/")


def listed(port, directory):
    path = dav_path(directory).rstrip("/") + "/"
    status, body = request(port, "PROPFIND", path=path, headers=dict(AUTH, Depth="1"))
    assert status == 207, ("PROPFIND", status)
    return {urllib.parse.unquote(urllib.parse.urlsplit(node.text).path).rstrip("/").rsplit("/", 1)[-1]
            for node in ET.fromstring(body).findall(".//{DAV:}href") if node.text}


def prepare_tree(source):
    for directory in TREE:
        (source / directory).mkdir(parents=True, exist_ok=True)
    # Only an eight-byte counter per MiB is materialized; holes read back as zero.
    with (source / LARGE).open("wb") as f:
        f.truncate(BLOCKS * BLOCK)
        for index in range(BLOCKS):
            f.seek(index * BLOCK)
            f.write(index.to_bytes(8, "big"))


def all_visible(port, marker, directories):
    end = time.monotonic() + 2
    while True:
        missing = [d for d in directories if marker not in listed(port, d)]
        if not missing:
            return
        assert time.monotonic() < end, ("did not refresh", missing)
        time.sleep(.02)


def verify_refresh(port, process, source):
    started = time.monotonic()
    for d in TREE:
        old = listed(port, d)
        assert MARK1 not in old and MARK2 not in old
    for d in TREE:
        (source / d / MARK1).touch()
    assert all(MARK1 not in listed(port, d) for d in TREE), "expected unrefreshed directory snapshots"
    process.send_signal(signal.SIGHUP)
    all_visible(port, MARK1, TREE)
    assert process.poll() is None, "ready engine died after first SIGHUP"

    zero_tail = bytes(BLOCK - 8)
    def check_block(response, index):
        data = response.read(BLOCK)
        assert len(data) == BLOCK and data[:8] == index.to_bytes(8, "big") and data.startswith(zero_tail, 8), (
            "sequential content mismatch", index)

    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        connection.request("GET", dav_path(LARGE), headers=AUTH)
        with connection.getresponse() as response:
            assert response.status == 200 and int(response.getheader("Content-Length")) == BLOCK * BLOCKS
            check_block(response, 0)
            # Holding the reader here leaves more outstanding than the maximum read-ahead.
            for d in TREE:
                (source / d / MARK2).touch()
            process.send_signal(signal.SIGHUP)
            all_visible(port, MARK2, ["剧集"])
            assert all(MARK2 not in listed(port, d) for d in TREE[:-1]), "open file did not retain ancestor snapshots"
            for index in range(1, BLOCKS):
                check_block(response, index)
            assert response.read(1) == b"", "unexpected extra data"
    finally:
        connection.close()

    time.sleep(.1)
    process.send_signal(signal.SIGHUP)
    all_visible(port, MARK2, TREE)
    assert process.poll() is None, "ready engine died after second SIGHUP"
    return time.monotonic() - started


with tempfile.TemporaryDirectory(prefix="QuarkFS-Engine-") as folder:
    root = pathlib.Path(folder)
    # The engine must read the runtime config, including the user agent with
    # its spaces, parentheses and semicolons, exactly as QuarkFS writes it.
    obscured = subprocess.run([engine, "obscure", "-"], input="test-only-cookie\n", text=True,
                              capture_output=True, check=True, env=OFFLINE).stdout.strip()
    config = root / "rclone.conf"
    config.write_text(f"[quark]\ntype = quark\ncookie = {obscured}\nuser_agent = {QUARK_PC_USER_AGENT}\n")
    dumped = json.loads(subprocess.run([engine, "config", "dump", "--config", str(config)], text=True,
                                       capture_output=True, check=True, env=OFFLINE).stdout)
    assert dumped["quark"]["type"] == "quark", "quark remote"
    assert dumped["quark"]["user_agent"] == QUARK_PC_USER_AGENT, "user agent parsed verbatim"
    print("PASS: real engine reads the runtime config and the Quark PC client user agent verbatim", flush=True)

    source = root / "Source"
    source.mkdir()
    content = bytes(range(256)) * 4096
    (source / "sample.bin").write_bytes(content)
    prepare_tree(source)
    refresh_time = 0.0
    # Check that the engine accepts the WebDAV flags for each profile with
    # auto-cleanup disabled. The Swift smoke tests check the actual plans.
    for profile, buf, ahead, streams, limit, max_age in [
        ("zeroResidual", "16M", "32M", "2", "2G", "60s"),
        ("balanced", "32M", "128M", "4", "5G", "24h"),
        ("performance", "32M", "256M", "4", "20G", "24h"),
    ]:
        for directory in TREE:
            for marker in (MARK1, MARK2):
                (source / directory / marker).unlink(missing_ok=True)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
            assert port != 8686, "reserved real-service port"
        log_file = root / f"WebDAV-{profile}.log"
        args = [engine, "serve", "webdav", str(source), "--config", "/dev/null",
                "--addr", f"127.0.0.1:{port}", "--read-only", "--vfs-cache-mode", "full",
                "--buffer-size", buf, "--vfs-read-ahead", ahead,
                "--vfs-read-chunk-size", "16M", "--vfs-read-chunk-size-limit", "64M",
                "--vfs-read-chunk-streams", streams, "--dir-cache-time", "30m",
                "--vfs-cache-max-size", limit, "--vfs-cache-poll-interval", "15s", "--vfs-cache-max-age", max_age,
                "--cache-dir", str(root / f"Cache-{profile}"), "--log-file", str(log_file)] + LOG_OPTIONS
        # Credentials travel in the environment, as QuarkFS passes them.
        environment = dict(OFFLINE, RCLONE_USER=USER, RCLONE_PASS=PASSWORD)
        process = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=environment)
        try:
            for _ in range(40):
                try:
                    status, listing = request(port, "PROPFIND", headers=dict(AUTH, Depth="1"))
                    if status == 207:
                        break
                except OSError:
                    pass
                time.sleep(0.1)
            else:
                raise AssertionError("WebDAV did not become ready")
            assert b"sample.bin" in listing
            assert PASSWORD not in " ".join(args), "the password must not appear in the engine arguments"
            assert request(port, "PROPFIND", headers={"Depth": "1"})[0] == 401, "anonymous listing must be rejected"
            assert request(port, "GET", "/sample.bin")[0] == 401, "anonymous download must be rejected"
            assert request(port, "PROPFIND", headers=dict(WRONG_AUTH, Depth="1"))[0] == 401, "wrong password"
            alternate_host = {"Host": f"test-client.invalid:{port}", "Depth": "1"}
            assert request(port, "PROPFIND", headers=alternate_host)[0] == 401, "an alternate Host does not authenticate a local request"
            status, data = request(port, "GET", "/sample.bin", headers=dict(AUTH, Range="bytes=1024-4095"))
            assert status == 206 and data == content[1024:4096], "range read"
            assert request(port, "PUT", "/new.bin", b"test", headers=AUTH)[0] >= 400, "PUT must be rejected"
            assert request(port, "DELETE", "/sample.bin", headers=AUTH)[0] >= 400, "DELETE must be rejected"
            assert (source / "sample.bin").read_bytes() == content
            assert not (source / "new.bin").exists()
            refresh_time += verify_refresh(port, process, source)
            print(f"PASS: three authenticated SIGHUP/cache checks ({profile})", flush=True)
            print(f"PASS: real WebDAV authentication, listing, byte range, read-only protection and log options ({profile})", flush=True)
        finally:
            stop(process)

    print(f"INFO: added refresh checks {refresh_time:.3f}s over all three profiles", flush=True)

    if "--mount" in sys.argv:
        mount = root / "Mount"
        mount.mkdir()
        process = subprocess.Popen([engine, "cmount", str(source), str(mount), "--config", "/dev/null", "--read-only",
                                    "--log-file", str(root / "Mount.log")] + LOG_OPTIONS,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=OFFLINE)
        try:
            for _ in range(100):
                mounts = subprocess.check_output(["/sbin/mount"], text=True)
                if f" on {mount} (" in mounts or f" on {mount.resolve()} (" in mounts:
                    break
                if process.poll() is not None:
                    raise AssertionError("macFUSE is not ready for a real mount")
                time.sleep(0.1)
            else:
                raise AssertionError("mount timed out")
            assert (mount / "sample.bin").read_bytes() == content
            try:
                (mount / "new.bin").write_bytes(b"test")
            except OSError:
                pass
            else:
                raise AssertionError("mount allowed a write")
            subprocess.run(["/sbin/umount", str(mount)], check=True, timeout=10)
            print("PASS: real macFUSE mount, read, write rejection and unmount", flush=True)
        finally:
            stop(process)
