"""Offline: xvfb-run -a env YASSP_TEST_DISPLAY=1 python3 tests/saori_cpuid_smoke.py PREFIX ZIP

Build `saori-proof -Dsaori-proof=true -p zig-out/cpuid-proof` and
`host wine-wrapper -p zig-out/cpuid-control` first. This runs third-party
code. The private Wine prefix is NOT a permissions sandbox.
"""

import argparse
from contextlib import contextmanager, ExitStack
import hashlib
import io
import os
from pathlib import Path
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from zipfile import ZipFile

from fetch_examples import EXAMPLES
from host_smoke import GET, TIMEOUT, expect, response, stop_session
from windows_smoke import TIMEOUT as STARTUP, check_machine


ZIP_HASH = "2a70c205df225b5c07b624812362788805710977b164a1d15d6f48bceb71a137"
DLL_HASH = "6087961fce0a79509d228ddde3907fed0540147855f519c8536728894417bbeb"
SAMPLE = "saori_cpuid.dll"
PROBE = "probe-shiori.dll"
ROOT = "YASSP_CPUID_PROOF_ROOT"
KEYS = ["cpu.num", "cpu.vender", "cpu.name", "os.name", "platform"]
EARLY = ["version", "cpu.num"] + KEYS
EVENT = GET + b"OnProbe\r\n\r\n"
HEADER = struct.Struct("<4sBI")


def original(path):
    data = path.read_bytes()
    expect("v2.1.0 ZIP SHA-256", hashlib.sha256(data).hexdigest(), ZIP_HASH)
    with ZipFile(io.BytesIO(data)) as archive:
        expect("unique root DLL", archive.namelist().count(SAMPLE), 1)
        expect("original DLL size", archive.getinfo(SAMPLE).file_size, 225280)
        dll = archive.read(SAMPLE)
    expect("original DLL SHA-256", hashlib.sha256(dll).hexdigest(), DLL_HASH)
    return dll


def package(root, name, probe, dll, late):
    base = root / name
    master = base / "ghost/master"
    modules = master / "modules"
    modules.mkdir(parents=True)
    (master / "descript.txt").write_text(
        "charset,UTF-8\ntype,ghost\nname,YASSP CPUID Proof\n"
        f"sakura.name,{name}\nkero.name,Partner\nshiori,{PROBE}\n", encoding="utf-8")
    (master / PROBE).write_bytes(probe)
    (modules / SAMPLE).write_bytes(dll)
    check_machine(modules / SAMPLE, 0x14C)
    if late:
        (master / "late.flag").touch()
    shutil.copytree(EXAMPLES / "kitsune/shell", base / "shell")
    return base


def unchanged(packages, probe, dll):
    for base in packages:
        master = base / "ghost/master"
        expect(f"{base.name} probe unchanged", (master / PROBE).read_bytes() == probe, True)
        expect(f"{base.name} sample unchanged", (master / "modules" / SAMPLE).read_bytes() == dll, True)
    expect("stale Wine view", list(packages[0].parent.glob(".yassp-wine-*")), [])


@contextmanager
def launch(args, env, root):
    # A separate file avoids pipe backpressure and lets us inspect each phase
    # without changing the child's file offset or waiting for stderr EOF.
    with tempfile.TemporaryFile(dir=root) as log, subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
            start_new_session=True, env=env, bufsize=0) as proc:
        def diagnostics():
            return os.pread(log.fileno(), os.fstat(log.fileno()).st_size, 0)

        try:
            yield proc, diagnostics
        except BaseException:
            stop_session(proc)
            print(f"{args}: {diagnostics()!r}", file=sys.stderr)
            raise


def command(args, env, root, data=None, timeout=STARTUP):
    with launch(args, env, root) as (proc, log):
        output, _ = proc.communicate(data, timeout=timeout)
        expect(f"{args}: exit", proc.returncode, 0)
        return output, log()


@contextmanager
def wine(root):
    prefix = root / "wine"
    env = dict(os.environ, YASSP_HOME=str(root / "profile"), WINEPREFIX=str(prefix), WINEDEBUG="-all")
    for key in (ROOT, "WAYLAND_DISPLAY", "WINEARCH", "YASSP_KARIKEIYAKU_FILE", "YASSP_DISABLE_KARIKEIYAKU"):
        env.pop(key, None)
    try:
        command(["wineboot", "-u"], env, root)
        command(["wineserver", "-w"], env, root)
        expect("Wine Z: mapping", (prefix / "dosdevices/z:").resolve(strict=True), Path("/"))
        yield env
    finally:
        if prefix.is_dir():
            try:
                command(["wineserver", "-w"], env, root, timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                command(["wineserver", "-k"], env, root, timeout=TIMEOUT)
                command(["wineserver", "-w"], env, root, timeout=TIMEOUT)


def machine():
    name = "Linux " + os.uname().release
    for path in (Path("/etc/os-release"), Path("/usr/lib/os-release")):
        if path.is_file():
            fields = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
            if fields.get("PRETTY_NAME"):
                name = fields["PRETTY_NAME"].strip("\"'")
                break
    try:
        with open("/proc/cpuinfo", encoding="utf-8") as stream:
            first = stream.read(8192).partition("\n\n")[0]
    except (FileNotFoundError, PermissionError):
        first = ""
    cpu = {k.strip(): v.strip() for k, v in (line.split(":", 1) for line in first.splitlines() if ":" in line)}
    return {
        "cpu.num": str(os.sysconf("SC_NPROCESSORS_ONLN")),
        "cpu.vender": cpu.get("vendor_id") or cpu.get("CPU implementer"),
        "cpu.name": cpu.get("model name") or cpu.get("Processor") or cpu.get("uarch"),
        "os.name": name,
        "platform": "yassp",
    }


def results(raw, expected=None):
    status, fields, body = response(raw)
    expect("probe status", status, b"SHIORI/3.0 200 OK")
    expect("probe body", body, b"")
    expect("probe Value", fields[b"value"], b"probe")
    values = {}
    for key in KEYS:
        prefix = b"x-probe-" + key.encode() + b"-"
        code = int(fields[prefix + b"status"])
        encoding = fields[prefix + b"charset"].decode("ascii") or "cp932"
        value = bytes.fromhex(fields[prefix + b"hex"].decode("ascii"))
        text = value.decode(encoding)
        values[key] = code, text
        if expected is not None:
            want = expected[key]
            expect(key, (code, text), (200, want) if want else (204, ""))
    if expected is None:
        code, count = values["cpu.num"]
        if code != 200 or not count.isdecimal() or int(count) <= 0:
            raise AssertionError(f"original cpu.num: {raw!r}")
        if not any(values[k][0] == 200 and values[k][1].strip() for k in KEYS[1:4]):
            raise AssertionError(f"original processor/OS text: {raw!r}")
    return values


def trace(log, pid, keys, closed=False):
    lines = [line for line in log.splitlines() if b"cpuid-proof" in line]
    expected = [f"cpuid-proof pid={pid} seq={i} key={key}".encode() for i, key in enumerate(keys, 1)]
    if closed:
        expected.append(f"cpuid-proof pid={pid} closed".encode())
    expect(f"Ghost {pid} trace", lines, expected)
    expect("clean unload", b"SHIORI shutdown:" in log, False)


def cli(exe, base, env, boot, expected):
    args = [exe, "boot", base] if boot else [exe, "request", base, "-"]
    raw, log = command(args, env, base.parent, None if boot else EVENT)
    if expected is None:
        trace(log, None, [])
    else:
        match = re.search(rb"cpuid-proof pid=(\d+)", log)
        if not match:
            raise AssertionError(f"no Ghost callback: {log!r}")
        trace(log, int(match[1]), EARLY + ([] if boot else KEYS) + ["platform"], closed=True)
    return results(raw, expected)


def remaining(deadline):
    left = deadline - time.monotonic()
    if left <= 0:
        raise TimeoutError("YSP1 deadline expired")
    return left


def read_exact(stream, n, deadline):
    data = bytearray()
    while len(data) < n:
        if not select.select([stream], [], [], remaining(deadline))[0]:
            raise TimeoutError(f"YSP1 read: {len(data)}/{n} bytes")
        chunk = os.read(stream.fileno(), n - len(data))
        if not chunk:
            raise EOFError(f"YSP1 read: {len(data)}/{n} bytes")
        data.extend(chunk)
    return bytes(data)


def receive(proc, expected, deadline):
    magic, kind, size = HEADER.unpack(read_exact(proc.stdout, HEADER.size, deadline))
    expect("YSP1 magic", magic, b"YSP1")
    if kind in (21, 22) or size > 16 * 1024 * 1024:
        raise AssertionError(f"invalid outer frame: kind={kind}, size={size}")
    data = read_exact(proc.stdout, size, deadline)
    if kind != expected:
        raise AssertionError(f"expected {expected}, received {kind}: {data!r}")
    return data


def send(proc, kind, body=b""):
    deadline = time.monotonic() + TIMEOUT
    frame = HEADER.pack(b"YSP1", kind, len(body)) + body
    if not select.select([], [proc.stdin], [], remaining(deadline))[1]:
        raise TimeoutError("YSP1 write")
    # The two commands are shorter than PIPE_BUF and there is a single writer.
    expect("YSP1 write", os.write(proc.stdin.fileno(), frame), len(frame))
    return deadline


def parallel(exe, packages, env, expected):
    with ExitStack() as stack:
        peers, deadlines = [], []
        for base in packages:
            deadlines.append(time.monotonic() + STARTUP)
            peers.append(stack.enter_context(launch([exe, "__ghost", base], env, base.parent)))
        early, late = peers
        results(receive(early[0], 1, deadlines[0]), expected)
        expect("late ready", receive(late[0], 1, deadlines[1]),
               b"SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: deferred\r\n\r\n")
        keys = [EARLY.copy(), []]
        for (proc, log), seen in zip(peers, keys):
            trace(log(), proc.pid, seen)
        for _ in range(2):
            deadlines = [send(proc, 2, EVENT) for proc, _log in peers]
            for (proc, log), seen, deadline in zip(peers, keys, deadlines):
                results(receive(proc, 3, deadline), expected)
                if not seen:
                    seen.append("version")
                seen.extend(KEYS)
                trace(log(), proc.pid, seen)
        for (proc, log), seen in zip(peers, keys):
            deadline = send(proc, 5)
            expect("Ghost exit", proc.wait(timeout=remaining(deadline)), 0)
            expect("no outer callbacks after shutdown", read_exact_or_eof(proc.stdout, deadline), b"")
            trace(log(), proc.pid, seen + ["platform"], closed=True)
            print(f"Ghost pid={proc.pid} callbacks={len(seen) + 1} closed")


def read_exact_or_eof(stream, deadline):
    if not select.select([stream], [], [], remaining(deadline))[0]:
        raise TimeoutError("Ghost stdout still open")
    return os.read(stream.fileno(), HEADER.size)


def exercise(prefix, dll, root):
    exe = (prefix / "bin/yassp").resolve(strict=True)
    control = (prefix.parent / "cpuid-control/bin/yassp").resolve(strict=True)
    fixtures = prefix / "fixtures"
    for file in (fixtures / PROBE, fixtures / "cpuid-bridge.dll", exe.with_name("yassp-wrapper-i386.exe"),
                 control.with_name("yassp-wrapper-i386.exe")):
        check_machine(file, 0x14C)
    probe = (fixtures / PROBE).read_bytes()
    packages = [package(root, name, probe, dll, late) for name, late in (("Early", False), ("Late", True))]
    expected = machine()
    with wine(root) as env:
        enabled = dict(env, **{ROOT: str(root)})
        for label, host, child, want in (("A", exe, env, None), ("B", exe, enabled, expected),
                                          ("control", control, enabled, None)):
            for boot in (True, False):
                values = cli(host, packages[0], child, boot, want)
                print(label, "boot" if boot else "request", values, flush=True)
                unchanged(packages, probe, dll)
        parallel(exe, packages, enabled, expected)
        unchanged(packages, probe, dll)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path)
    parser.add_argument("zip", type=Path)
    args = parser.parse_args()
    if sys.platform != "linux" or os.environ.get("YASSP_TEST_DISPLAY") != "1" or not os.environ.get("DISPLAY"):
        parser.error("require Linux, isolated Xvfb and YASSP_TEST_DISPLAY=1")
    for tool in ("wine", "wineboot", "wineserver"):
        if not shutil.which(tool):
            parser.error(f"missing {tool}")
    if not (EXAMPLES / "kitsune/shell/master").is_dir():
        parser.error(f"missing offline Shell cache: {EXAMPLES / 'kitsune/shell'}")
    dll = original(args.zip)
    with tempfile.TemporaryDirectory(prefix="yassp-cpuid-", dir="/tmp") as tmp:
        try:
            exercise(args.prefix.resolve(strict=True), dll, Path(tmp))
        except BaseException:
            for path in Path(tmp).glob("*/ghost/master/profile/probe-error.bin"):
                print(f"{path}: {path.read_bytes()!r}", file=sys.stderr)
            raise


if __name__ == "__main__":
    main()
