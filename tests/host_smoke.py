"""Linux host smoke: python3 tests/host_smoke.py PATH_TO_EXE PATH_TO_LIBFIXTURE"""

import argparse
from contextlib import contextmanager, suppress
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import time

from fetch_examples import example


TIMEOUT = 10
SHIORI = b"SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\n"
GET = b"GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: smoke\r\nID: "
PASS_THRU = b"X-SSTP-PassThru-Fixture: ok\r\n\r\n"
SSTP = b"SSTP/1.4 200 OK\r\nCharset: UTF-8\r\n"
SCRIPT = b"Script: \\0Fixture event\\e\r\n" + PASS_THRU


def expect(label, actual, expected):
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def ghost(root, name, fixture):
    package = root / name
    master = package / "ghost/master"
    master.mkdir(parents=True)
    (master / "descript.txt").write_text(
        f"charset,UTF-8\ntype,ghost\nname,House {name}\nsakura.name,{name}\n"
        "kero.name,Partner\nshiori,test.so\n", encoding="utf-8")
    shutil.copyfile(fixture, master / "test.so")
    shutil.copytree(example("kitsune") / "shell", package / "shell")
    return package


def stop_session(proc):
    # Stop new spawns first. Each Ghost leads its own process group; its
    # wrappers share that group even if the Ghost or controller already died.
    proc.kill()
    proc.wait(timeout=TIMEOUT)
    for entry in os.listdir("/proc"):
        if entry.isdecimal():
            pid = int(entry)
            with suppress(ProcessLookupError):
                if os.getsid(pid) == proc.pid:
                    os.killpg(os.getpgid(pid), signal.SIGKILL)


@contextmanager
def process(*args, env=None):
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          start_new_session=True, env=env) as proc:
        try:
            yield proc
        except BaseException:
            stop_session(proc)
            raise


def cli(*args, data=None):
    with process(*args) as proc:
        output, _ = proc.communicate(data, timeout=TIMEOUT)
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, args, output)
        return output


def commands(exe, fixture, alice, bob, root):
    boot = SHIORI + b"Value: \\0Fixture boot\\e\r\n\r\n"
    expect("boot", cli(exe, "boot", alice, bob), boot + boot)
    expect("noisy SHIORI", cli(exe, "request", alice, "-", data=GET + b"OnFixtureNoise\r\n\r\n"),
           SHIORI + b"Value: \\0Fixture noise\\e\r\n\r\n")
    for kind, request, reply in (
        ("shiori", GET + b"OnFixture\r\n\r\n", SHIORI + b"Value: \\0Fixture event\\e\r\n" + PASS_THRU),
        ("saori", b"EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\nArgument0: smoke\r\n\r\n",
         b"SAORI/1.0 200 OK\r\nCharset: UTF-8\r\nResult: fixture\r\n\r\n"),
        ("plugin", b"GET PLUGIN/2.0\r\nCharset: UTF-8\r\nEvent: OnFixture\r\n\r\n",
         b"PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nEvent: OnFixture\r\nReference0: plugin\r\n\r\n"),
        ("headline", b"GET Version HEADLINE/2.0\r\n\r\n",
         b"HEADLINE/2.0 200 OK\r\nCharset: UTF-8\r\nValue: YASSPFixture execute 1.0\r\n\r\n"),
        ("headline", b"GET Headline HEADLINE/2.0\r\n\r\n",
         b"HEADLINE/2.0 200 OK\r\nCharset: UTF-8\r\nHeadline: Fixture first\r\nHeadline: Fixture second\r\n\r\n"),
    ):
        expect(kind, cli(exe, "module", kind, fixture, "-", data=request), reply)

    for package, surface, size in ((alice, "0", (187, 448)), (bob, "10", (153, 274))):
        image = root / f"snapshot-{surface}.png"
        cli(exe, "snapshot", package, surface, "-o", image)
        png = image.read_bytes()
        expect("PNG signature and IHDR", png[:16], b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR")
        expect(f"surface {surface} dimensions", struct.unpack_from(">II", png, 16), size)
        expect("complete PNG", png[-12:], b"\0\0\0\0IEND\xaeB`\x82")


def listener_port(proc):
    # Port 0 avoids a bind/release race. Match the listener to this controller's
    # own descriptors: a readiness connection would consume one --limit slot.
    base = Path(f"/proc/{proc.pid}")
    loopback = f"{socket.htonl(0x7f000001):08X}"
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"controller exited before listening: {proc.returncode}")
        sockets = set()
        for fd in (base / "fd").iterdir():
            with suppress(FileNotFoundError):  # descriptors can close during startup
                sockets.add(os.readlink(fd))
        with (base / "net/tcp").open() as table:
            next(table)
            for line in table:
                fields = line.split()
                if fields[3] == "0A" and f"socket:[{fields[9]}]" in sockets:
                    address, port = fields[1].split(":")
                    expect("listener address", address, loopback)
                    return int(port, 16)
        time.sleep(0.01)
    raise TimeoutError("controller did not listen on loopback")


def notify(target, event, connection):
    return (f"NOTIFY SSTP/1.4\r\nCharset: UTF-8\r\nSender: smoke\r\nReceiverGhostName: {target}\r\n"
            f"Event: {event}\r\nConnection: {connection}\r\n\r\n").encode("ascii")


def response(raw):
    # Transport headers are unordered. Keep script and pass-through values
    # byte-exact, and don't silently discard duplicate framing headers.
    head, separator, body = raw.partition(b"\r\n\r\n")
    expect("header terminator", separator, b"\r\n\r\n")
    status, *lines = head.split(b"\r\n")
    headers = {}
    for line in lines:
        name, value = line.split(b":", 1)
        name = name.lower()
        if name in headers:
            raise AssertionError(f"duplicate header: {name!r}")
        value = value.lstrip(b" \t")
        if name in (b"charset", b"content-type", b"connection", b"keep-alive", b"vary"):
            value = value.rstrip(b" \t").lower()
        headers[name] = value
    return status, headers, body


def http(exe, port, root):
    # Outer connection policy must win over the encapsulated SSTP header.
    body = notify("Alice", "OnFixture", "keep-alive")
    request = root / "post.http"
    request.write_bytes(
        f"POST /api/sstp/v1 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: text/plain\r\n"
        f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode("ascii") + body)
    status, headers, payload = response(cli(exe, "send", str(port), request))
    expect("HTTP status", status, b"HTTP/1.1 200 OK")
    expect("HTTP headers", headers, {
        b"content-type": b"text/plain", b"content-length": b"%d" % len(payload),
        b"connection": b"close", b"vary": b"origin",
    })
    expect("encapsulated SSTP", response(payload), response(SSTP + SCRIPT))


def isolation(port):
    keep = b"Connection: keep-alive\r\nKeep-Alive: timeout=5\r\n"
    unavailable = b"SSTP/1.4 503 Service Unavailable\r\nCharset: UTF-8\r\n" + keep + b"\r\n"
    exchanges = (
        (b"EXECUTE SSTP/1.4\r\nSender: smoke\r\nReceiverGhostName: Bob\r\nCommand: GetGhostName\r\n"
         b"Connection: keep-alive\r\n\r\n", SSTP + keep + b"Content-Length: 9\r\n\r\nHouse Bob"),
        (notify("Alice", "OnFixtureError", "keep-alive"),
         b"SSTP/1.4 500 Internal Server Error\r\nCharset: UTF-8\r\n" + keep + b"\r\n"),
        (notify("Alice", "OnFixtureExit", "keep-alive"), unavailable),
        (notify("Alice", "OnFixture", "keep-alive"), unavailable),
        (notify("Bob", "OnFixture", "close"), SSTP + b"Connection: close\r\n" + SCRIPT),
    )
    with socket.create_connection(("127.0.0.1", port), TIMEOUT) as sock, sock.makefile("rb") as stream:
        for request, reply in exchanges:
            sock.sendall(request)
            expect(request, response(stream.read(len(reply))), response(reply))
        expect("connection close", stream.read(1), b"")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    exe, fixture = args.exe.resolve(strict=True), args.fixture.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="yassp-host-") as tmp:
        root = Path(tmp)
        alice = ghost(root, "Alice", fixture)
        bob = ghost(root, "Bob", fixture)
        commands(exe, fixture, alice, bob, root)
        with process(exe, "--headless", "--sstp-listen", "0", "--limit", "2", "--ghost", alice, bob,
                     env=dict(os.environ, YASSP_HOME=str(root / "profile"))) as proc:
            port = listener_port(proc)
            http(exe, port, root)
            isolation(port)
            expect("controller exit", proc.wait(timeout=TIMEOUT), 0)
    print("Host smoke passed: boot, request, modules, snapshot, HTTP, SSTP and engine isolation")


if __name__ == "__main__":
    main()
