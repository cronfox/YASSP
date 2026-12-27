"""Linux DirectSSTP smoke: python3 tests/unix_direct_smoke.py EXE FIXTURE_SO

Run only in a disposable mount namespace with private /dev/shm and YASSP_TEST_SHM=1.
"""

import argparse
from contextlib import ExitStack
import ctypes
from hashlib import sha256
import mmap
import os
from pathlib import Path
import signal
import socket
import struct
import sys
import tempfile
import time
from uuid import UUID

from fetch_examples import EXAMPLES, SHELLS
from host_smoke import SCRIPT, SSTP, TIMEOUT, expect, ghost, notify, process, response


SHM = Path("/dev/shm/ninix")
# On Linux LP64 glibc aligns sem_t like long, musl like int. Both occupy
# 32 bytes, but the enclosing structs are 4136 and 4132 bytes respectively.
Semaphore = ctypes.c_long * 4 if hasattr(ctypes.CDLL(None), "gnu_get_libc_version") else ctypes.c_int * 8
PathBuffer = ctypes.c_char * 4096


class Kagari(ctypes.Structure):
    _fields_ = [("size", ctypes.c_uint32), ("sem", Semaphore), ("path", PathBuffer)]


class Ninixw(ctypes.Structure):
    _fields_ = [("sem", Semaphore), ("size", ctypes.c_uint32), ("path", PathBuffer)]


def read_path(libc, region, layout):
    start = layout.path.offset
    size, = struct.unpack_from("=I", region, layout.size.offset)
    if not 1 < size <= ctypes.sizeof(PathBuffer) or region[start] != ord("/"):
        raise AssertionError(f"incomplete {layout.__name__} publication")
    sem = ctypes.c_void_p(ctypes.addressof(ctypes.c_char.from_buffer(region, layout.sem.offset)))
    expect("locator semaphore ready at publication", libc.sem_trywait(sem), 0)
    try:
        length, = struct.unpack_from("=I", region, layout.size.offset)
        if not 0 < length <= ctypes.sizeof(PathBuffer):
            raise AssertionError(f"invalid locator length: {length}")
        raw = region[start:start + length].decode("utf-8")
    finally:
        expect("sem_post", libc.sem_post(sem), 0)
    suffix = "/" if layout is Kagari else "/ninix"
    if not raw.endswith(suffix) or "\0" in raw or not raw.startswith("/"):
        raise AssertionError(f"invalid {layout.__name__} locator: {raw!r}")
    return Path(raw.removesuffix(suffix))


def locator(server, layout):
    libc = ctypes.CDLL(None, use_errno=True)
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        if server.poll() is not None:
            raise RuntimeError(f"controller exited before publication: {server.returncode}")
        # A native reader can map and lock the very first object it opens.
        # Only a missing name is retryable, never a partial publication.
        try:
            file = SHM.open("r+b")
        except FileNotFoundError:
            time.sleep(0.01)
            continue
        with file:
            info = os.fstat(file.fileno())
            expect("locator permissions", info.st_mode & 0o777, 0o600)
            expect("native locator size", info.st_size, ctypes.sizeof(layout))
            with mmap.mmap(file.fileno(), info.st_size) as region:
                return read_path(libc, region, layout), info.st_ino
    raise TimeoutError(f"no usable {layout.__name__} locator")


def frame(sock, stream):
    sock.sendall(b"GetFMO\r\n")
    length, = struct.unpack("<I", stream.read(4))
    if not 0 < length <= 1024 * 1024:
        raise AssertionError(f"invalid GetFMO length: {length}")
    body = stream.read(length)
    expect("GetFMO byte length", len(body), length)
    expect("last FMO record", body[-2:], b"\r\n")
    expect("NUL in FMO records", b"\0" in body, False)
    return body


def discover(directory, layout):
    with socket.socket(socket.AF_UNIX) as sock, sock.makefile("rb") as stream:
        sock.settimeout(TIMEOUT)
        sock.connect(str(directory / "ninix"))
        body = frame(sock, stream)
        if layout is Kagari:
            expect("Kagari terminator", stream.read(1), b"\0")
            expect("Kagari EOF", stream.read(1), b"")
        else:
            # A stray NUL would shift the next length prefix by one byte.
            expect("ninixw repeated GetFMO", frame(sock, stream), body)

    records = {}
    for line in body[:-2].decode("utf-8").split("\r\n"):
        field, value = line.split("\x01")
        ident, key = field.split(".", 1)
        expect("canonical UUID", str(UUID(ident)), ident.lower())
        expect("Unix FMO HWND", "hwnd" in key.lower(), False)
        fields = records.setdefault(ident, {})
        expect(f"duplicate {field}", key in fields, False)
        fields[key] = value
    expect("published ghosts", len(records), 2)
    ids = {fields["name"]: ident for ident, fields in records.items()}
    expect("FMO names", set(ids), {"Alice", "Bob"})
    for name, ident in ids.items():
        expect("FMO fullname", records[ident]["fullname"], f"House {name}")
        expect("FMO keroname", records[ident]["keroname"], "Partner")
    return ids


QUERY = (b"EXECUTE SSTP/1.4\r\nSender: smoke\r\nReceiverGhostName: Alice\r\n"
         b"Command: GetGhostName\r\n")
CLOSE = SSTP + b"Connection: close\r\n" + SCRIPT


def native(endpoint):
    # Finish the deliberately fragmented request only after two other requests
    # on the same endpoint. A serial server cannot pass by timing out the reader.
    packet = notify("Alice", "OnFixture", "close")
    with socket.socket(socket.AF_UNIX) as partial:
        partial.settimeout(TIMEOUT)
        partial.connect(str(endpoint))
        partial.sendall(packet[:-1])
        with socket.socket(socket.AF_UNIX) as sock, sock.makefile("rb") as stream:
            sock.settimeout(TIMEOUT)
            sock.connect(str(endpoint))
            sock.sendall(QUERY + b"Connection: keep-alive\r\n\r\n")
            reply = (SSTP + b"Connection: keep-alive\r\nKeep-Alive: timeout=5\r\n"
                     b"Content-Length: 9\r\n\r\nHouse Bob")
            expect("endpoint overrides ReceiverGhostName", response(stream.read(len(reply))), response(reply))
            sock.sendall(packet)
            expect("second request and EOF", response(stream.read()), response(CLOSE))
        partial.sendall(packet[-1:])
        with partial.makefile("rb") as stream:
            expect("fragmented request and EOF", response(stream.read()), response(CLOSE))


def finish_at_limit(server, directory, ids):
    # Establish four accepted keep-alive sessions. Three will compete for
    # the last two dispatches; the fourth remains idle throughout shutdown.
    packet = notify("Alice", "OnFixture", "keep-alive")
    reply = SSTP + b"Connection: keep-alive\r\nKeep-Alive: timeout=5\r\n" + SCRIPT
    with ExitStack() as stack:
        clients = []
        for name in ("Alice", "Bob", "Alice", "Bob"):
            sock = stack.enter_context(socket.socket(socket.AF_UNIX))
            sock.settimeout(TIMEOUT)
            sock.connect(str(directory / ids[name]))
            sock.sendall(packet)
            with sock.makefile("rb") as stream:
                expect("establish persistent session", response(stream.read(len(reply))), response(reply))
            clients.append(sock)

        # Queue all contenders before the controller can consume any of them.
        # Stop only our own child, not the Ghost workers or the whole session.
        server.send_signal(signal.SIGSTOP)
        try:
            state = os.waitid(os.P_PID, server.pid, os.WSTOPPED | os.WEXITED | os.WNOWAIT)
            expect("controller paused", state.si_code, os.CLD_STOPPED)
            for sock in clients[:3]:
                sock.sendall(packet)
        finally:
            server.send_signal(signal.SIGCONT)

        # All sockets are still open. Exit must precede the five-second frame
        # timeout, without abandoning either admitted reply or sending a third.
        expect("exit at cap with idle readers", server.wait(timeout=3), 0)
        accepted = 0
        for sock in clients[:3]:
            try:
                data = sock.recv(4096)
            except ConnectionResetError:
                # A loser can be closed with unread request bytes.
                continue
            if data:
                with sock.makefile("rb") as stream:
                    expect("final keep-alive reply and EOF", response(data + stream.read()), response(reply))
                accepted += 1
        expect("remaining dispatches", accepted, 2)
        expect("idle reader closed", clients[-1].recv(1), b"")


def exercise(exe, packages, root, layout, flag):
    expect("unused private locator", os.path.lexists(SHM), False)
    profile = root / layout.__name__
    env = dict(HOME=str(root), XDG_RUNTIME_DIR=str(root), YASSP_HOME=str(profile), PATH=os.defpath)
    # Three native requests, three CLI requests, four warm-ups and two final
    # admissions. Discovery, duplicate publication and partial frames are free.
    args = (exe, "--headless", flag, "--limit", "12", "--ghost", *packages)
    with process(*args, env=env) as server:
        directory, inode = locator(server, layout)
        ids = discover(directory, layout)
        with process(*args, env=dict(env, YASSP_HOME=str(profile / "other"))) as other:
            if other.wait(timeout=TIMEOUT) <= 0:
                raise AssertionError(f"duplicate publisher exited with {other.returncode}")
        expect("owner after duplicate publication", locator(server, layout), (directory, inode))
        expect("live registrations", discover(directory, layout), ids)
        native(directory / ids["Bob"])
        for target, request, expected in (
            (ids["Bob"], QUERY.replace(b"EXECUTE", b"execute") + b"\r\n", SSTP + b"\r\nHouse Bob\r\n\r\n"),
            ("Alice", QUERY.replace(b"Alice", b"Bob") + b"\r\n", SSTP + b"\r\nHouse Alice\r\n\r\n"),
            ("Alice", notify("Bob", "OnFixture", "close"), CLOSE),
        ):
            with process(exe, "direct", target, "-", env=env) as client:
                output, _ = client.communicate(request, timeout=TIMEOUT)
                expect(f"direct {target} exit", client.returncode, 0)
                expect(f"direct {target} reply", response(output), response(expected))
        finish_at_limit(server, directory, ids)
    for path in (SHM, directory / "ninix", *(directory / ident for ident in ids.values())):
        expect(f"removed {path}", os.path.lexists(path), False)


def persistent_peer(exe, root):
    # Independent ninixw-shaped publisher. Neither GetFMO nor the terminal
    # status depends on EOF, even when the peer advertises Connection: close.
    libc = ctypes.CDLL(None, use_errno=True)
    directory = root / "外部"
    directory.mkdir(mode=0o700)
    ident = "a361080e-ea11-4cab-8123-efa47ba63014"
    control_path = str(directory / "ninix")
    records = f"{ident}.name\x01雪\r\n".encode()
    with socket.socket(socket.AF_UNIX) as control, socket.socket(socket.AF_UNIX) as target:
        for listener, path in ((control, control_path), (target, str(directory / ident))):
            listener.bind(path)
            listener.settimeout(TIMEOUT)
            listener.listen()
        fd = os.open(SHM, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.ftruncate(fd, ctypes.sizeof(Ninixw))
            with mmap.mmap(fd, ctypes.sizeof(Ninixw)) as region:
                sem = ctypes.c_void_p(ctypes.addressof(ctypes.c_char.from_buffer(region)))
                expect("initialize independent locator", libc.sem_init(sem, 1, 1), 0)
                address = os.fsencode(control_path)
                struct.pack_into("=I", region, Ninixw.size.offset, len(address))
                region[Ninixw.path.offset:Ninixw.path.offset + len(address)] = address
                for packet, reply in (
                    (notify("Alice", "OnFixture", "close"), CLOSE),
                    (QUERY + b"\r\n", b"SSTP/1.4 204 No Content\r\nConnection: close\r\n\r\n"),
                ):
                    with process(exe, "direct", "雪", "-") as client:
                        client.stdin.write(packet)
                        client.stdin.close()
                        with control.accept()[0] as discovery:
                            discovery.settimeout(TIMEOUT)
                            expect("discovery query", discovery.recv(8, socket.MSG_WAITALL), b"GetFMO\r\n")
                            discovery.sendall(struct.pack("<I", len(records)) + records)
                            with target.accept()[0] as peer:
                                peer.settimeout(TIMEOUT)
                                expect("unmodified request", peer.recv(len(packet), socket.MSG_WAITALL), packet)
                                peer.sendall(reply)
                                expect("client did not require peer EOF", client.wait(timeout=TIMEOUT), 0)
                                expect("raw direct reply", client.stdout.read(), reply)
                expect("destroy independent locator", libc.sem_destroy(sem), 0)
        finally:
            os.close(fd)
            SHM.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    if (sys.platform != "linux" or os.uname().machine not in ("x86_64", "aarch64") or
            ctypes.sizeof(ctypes.c_long) != 8 or os.environ.get("YASSP_TEST_SHM") != "1" or
            os.path.lexists(SHM)):
        parser.error("requires Linux LP64, YASSP_TEST_SHM=1 and a private /dev/shm with no ninix object")
    exe, fixture = args.exe.resolve(strict=True), args.fixture.resolve(strict=True)
    # host_smoke.ghost normally fetches missing or stale resources. Stay offline.
    for key, digest in SHELLS["kitsune"]["files"].items():
        path = EXAMPLES / "kitsune/shell/master" / key
        if not path.is_file() or sha256(path.read_bytes()).hexdigest() != digest:
            parser.error(f"requires cached kitsune resource: {path}")
    with tempfile.TemporaryDirectory(prefix="yassp-direct-") as tmp:
        root = Path(tmp)
        packages = [ghost(root, name, fixture) for name in ("Alice", "Bob")]
        exercise(exe, packages, root, Kagari, "--direct")
        exercise(exe, packages, root, Ninixw, "--direct=ninixw")
        persistent_peer(exe, root)
    print("Linux DirectSSTP smoke passed: Kagari and ninixw discovery, routing, framing and cleanup")


if __name__ == "__main__":
    main()
