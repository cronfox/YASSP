"""Exercise the optional i386 SHIORI/1.x adapter against the original test DLL."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading

from windows_smoke import TIMEOUT, check_machine, windows_path


def expect(actual, expected, operation):
    if actual != expected:
        raise AssertionError(f"{operation}: expected {expected!r}, got {actual!r}")


def exchange(child, verb, body):
    child.stdin.write(verb + b":" + str(len(body)).encode() + b"\r\n" + body)
    child.stdin.flush()
    header = child.stdout.readline(32)
    match = re.fullmatch(verb + rb":([0-9]{1,8})\r\n", header)
    if not match or not 0 < (size := int(match[1])) <= 16 * 1024 * 1024:
        raise AssertionError(f"bad {verb!r} frame: {header!r}")
    reply = child.stdout.read(size)
    expect(len(reply), size, header)
    return reply


def value(reply):
    status, *headers = reply.decode("utf-8").split("\r\n")
    expect(headers[-2:], ["", ""], reply)
    fields = {}
    for line in headers[:-2]:
        key, sep, text = line.partition(": ")
        if not sep or key in fields or "\r" in line or "\n" in line:
            raise AssertionError(f"bad SHIORI header: {line!r}")
        fields[key] = text
    if status == "SHIORI/3.0 204 No Content":
        expect(fields.get("Value"), None, reply)
        return None
    expect(status, "SHIORI/3.0 200 OK", reply)
    expect(fields.get("Charset"), "UTF-8", reply)
    return fields["Value"]


def request(child, event, *refs, method="GET"):
    body = (f"{method} SHIORI/3.0\r\nCharset: UTF-8\r\nSender: smoke\r\n"
            f"SecurityLevel: local\r\nID: {event}\r\n")
    for index, ref in enumerate(refs):
        body += f"Reference{index}: {ref}\r\n"
    return value(exchange(child, b"request", (body + "\r\n").encode()))


def conversation(child, hwnd):
    # The DLL checks the entire incoming Sentence, not just the visible script.
    sentence = ("\\0雪\\e\x01COMMUNICATE SHIORI/1.1\x01Sender: 花\x01Age: 3\x01"
                f"TargetHWnd: {hwnd}\x01")
    expect(request(child, "OnCommunicate", "花", sentence), r"\0朝\e", "incoming footer")
    script = request(child, "OnShiori1Target", f"footer:{hwnd}")
    match = re.fullmatch(r"\\0雪\\!\[notify,OnShiori1Deliver,([0-9a-f]{32})\]\\e", script or "")
    if not match:
        raise AssertionError(f"expected speech, then delivery, then script end: {script!r}")
    nonce = match[1]
    wrong = ("0" if nonce[0] != "0" else "1") + nonce[1:]
    # Only the third callback should reach the caller's private FMO peer.
    for method, token in (("GET", nonce), ("NOTIFY", wrong), ("NOTIFY", nonce), ("NOTIFY", nonce)):
        expect(request(child, "OnShiori1Deliver", token, method=method), None, "delivery callback")


def exercise(child, version, pointer, hwnd):
    expect(request(child, "version"), version, "version")
    expect(request(child, "OnBoot"), r"\0雪\e", "boot")
    if version == "SHIORI/1.0":
        return
    if pointer:
        expect(request(child, "OnShiori1Response", "雪"), r"\0花\e", "pointer response")
        expect(request(child, "OnCommunicate", "花", "雪"), r"\0花\e", "pointer communicate")
        if hwnd is not None:
            conversation(child, hwnd)
        return
    # Even a 1.1 engine exporting getresponse is ambiguous without an ini.
    for event, refs, expected in (
            ("OnTalk", (), r"\0雪\e"),
            ("OnMouseDoubleClick", (), r"\0雪\e"),
            ("OnShiori1Random", (), r"\0雪\e"),
            ("OnShiori1Target", ("雪",), r"\0風\e"),
            ("OnShiori1Target", ("footer:65535",), None),
            ("OnShiori1Dms", (), "雪に舞う花"),
            ("OnShiori1Word", (r"\ms",), "雪"),
            ("OnShiori1Match", ("花" * 8192 + "雪と風",), "雪\x01\\ms\\n風\x01\\mp\\n"),
            ("OnShiori1State", (), "2,3,5,7,11,13"),
            ("OnShiori1Response", ("雪",), None),
            ("OnCommunicate", ("花", "雪"), r"\0風\e"),
            ("OnShiori1Word", ("header",), None),
            ("OnSecondChange", (), None)):
        expect(request(child, event, *refs), expected, event)
    expect(request(child, "OnBoot", method="NOTIFY"), None, "NOTIFY")


def session(command, directory, version, pointer=False, hwnd=None):
    env = dict(os.environ, YASSP_SHIORI1_FIXTURE_VERSION=version)
    if pointer:
        (directory / "shiori1.ini").write_bytes(b"getresponse=pointer\r\n")
    rejected = version == "SHIORI/1.9"
    with tempfile.TemporaryFile() as log, subprocess.Popen(
            command, cwd=directory, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log) as child:
        # Keep reads synchronous: a callback needs the unpredictable nonce from the preceding frame.
        timer = threading.Timer(TIMEOUT, child.kill)
        timer.start()
        try:
            path = windows_path(directory) + "\\"
            ack = exchange(child, b"load", path.encode() + b"\r\n\r\n")
            expect(ack, b"0\r\n\r\n" if rejected else b"1\r\n\r\n", "load")
            if not rejected:
                exercise(child, version, pointer, hwnd)
                expect(exchange(child, b"unload", b"\r\n"), b"1\r\n\r\n", "unload")
            child.stdin.close()
            expect(child.wait(timeout=TIMEOUT), 0, "adapter exit")
            expect(child.stdout.read(1), b"", "trailing protocol data")
        finally:
            timer.cancel()
            if child.poll() is None:
                child.kill()
                child.wait(timeout=TIMEOUT)
        log.seek(0)
        diagnostics = log.read()
    # Writes to the DLL's stdout must go to stderr, not the framing pipe.
    calls = re.findall(rb"legacy-fixture:([a-z]+)", diagnostics)
    expected = [b"getversion"]
    if not rejected:
        if (directory.name + "\\").encode("cp932") not in diagnostics:
            raise AssertionError(f"missing CP932 DLL directory: {diagnostics!r}")
        expected.append(b"load")
        if pointer:
            expected.extend([b"response"] * (2 if hwnd is None else 3))
        expected.append(b"unload")
    expect(calls, expected, "DLL lifecycle and getresponse dispatch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("--target-hwnd", type=int, help="registered private Direct SSTP test peer (decimal)")
    args = parser.parse_args()
    if args.target_hwnd is not None and (not 0 < args.target_hwnd < 0xffffffff or args.target_hwnd == 65535):
        parser.error("--target-hwnd must be a non-broadcast Win32 handle")
    command = []
    if os.name != "nt":
        prefix = Path(os.environ.get("WINEPREFIX", ""))
        if (sys.platform != "linux" or not prefix.is_absolute() or
                prefix.resolve() == (Path.home() / ".wine").resolve()):
            parser.error("Wine requires an explicit, absolute private WINEPREFIX")
        command.append("wine")
    check_machine(args.exe, 0x14C)
    check_machine(args.fixture, 0x14C)
    with tempfile.TemporaryDirectory(prefix="yassp-shiori1-") as tmp:
        # ソ ends in byte 0x5c in CP932; the following separator must survive too.
        directory = Path(tmp).resolve() / "雪 ソ"
        directory.mkdir()
        exe = directory / args.exe.name
        shutil.copyfile(args.exe, exe)
        shutil.copyfile(args.fixture, directory / "shiori.dll")
        command.append(windows_path(exe))
        for version in ("SHIORI/1.9", "SHIORI/1.0", "SHIORI/1.1"):
            session(command, directory, version)
        session(command, directory, "SHIORI/1.1", pointer=True, hwnd=args.target_hwnd)
    print("SHIORI/1.x i386: version gate, lifecycle, CP932, framing and response selection passed")


if __name__ == "__main__":
    main()
