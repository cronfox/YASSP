#!/usr/bin/env python3
"""An independent stdio engine and interoperability test for both transports."""

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


REQUEST = "GET SHIORI/3.0\r\nCharset: UTF-8\r\nID: OnTest\r\nReference0: 雪\r\n\r\n".encode()
REPLY = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0雪\\e\r\n\r\n".encode()
LEGACY_REQUEST = (
    "Get Sentence SHIORI/2.2\r\nSender: Nobody\r\nEvent: OnLegacy\r\n"
    "Reference0: 雪\r\nCharset: Shift_JIS\r\n\r\n"
).encode("cp932")
LEGACY_REPLY = (
    "SHIORI/2.2 200 OK\r\nSender: First\r\nCharset: Shift_JIS\r\n"
    "BalloonOffset: 0,0\x010,0\r\nSentence: \\0雪\\e\r\n\r\n"
).encode("cp932")


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def engine():
    source, out = sys.stdin.buffer, sys.stdout.buffer
    load = source.readline()
    link = load.startswith(b"*L:")
    directory = str(Path.cwd()).encode()

    def read_frame(header, verb):
        match = re.fullmatch(verb + rb":([0-9]+)\r\n", header)
        require(match, header)
        n = int(match[1])
        body = source.read(n)
        require(len(body) == n, body)
        return body

    def send(verb, body):
        if not link:
            out.write(verb + b":" + str(len(body)).encode() + b"\r\n")
        out.write(body)
        out.flush()

    if link:
        require(load == b"*L:" + directory + b"\r\n", load)
    else:
        require(read_frame(load, b"load") == directory + b"/\r\n\r\n", load)
        send(b"load", b"1\r\n\r\n")

    events = []
    while True:
        header = source.readline()
        if link:
            if header == b"*U:\r\n":
                break
            require(re.fullmatch(rb"\*S:[0-9A-Fa-f-]{36}\r\n", header), header)
            out.write(header)
            out.flush()
            lines = []
            while True:
                line = source.readline()
                require(line.endswith(b"\r\n"), line)
                lines.append(line)
                if line == b"\r\n":
                    break
            body = b"".join(lines)
        elif header.startswith(b"unload:"):
            require(read_frame(header, b"unload") == b"\r\n", header)
            send(b"unload", b"1\r\n\r\n")
            break
        else:
            body = read_frame(header, b"request")
        require(body.endswith(b"\r\n\r\n"), body)
        if body == LEGACY_REQUEST:
            events.append(b"OnLegacy")
            send(b"request", LEGACY_REPLY)
            continue
        require(body.startswith((b"GET SHIORI/3.0\r\n", b"NOTIFY SHIORI/3.0\r\n")), body)
        event = next(s[4:] for s in body.split(b"\r\n") if s.startswith(b"ID: "))
        events.append(event)
        if event == b"OnTest":
            require(body == REQUEST, body)
            send(b"request", REPLY)
        else:
            send(b"request", b"SHIORI/3.0 204 No Content\r\n\r\n")
    Path("events").write_bytes(b",".join(events))


def exercise(exe, mode):
    # The independent peer is copied to a temporary package without the test helpers.
    from fetch_examples import example
    with tempfile.TemporaryDirectory(prefix="YASSP stdio 雪 ") as directory:
        root = Path(directory)
        master = root / "ghost/master"
        master.mkdir(parents=True)
        peer = master / "test-engine"
        shutil.copyfile(__file__, peer)
        peer.chmod(0o700)
        (master / "descript.txt").write_text(
            f"charset,UTF-8\nname,STDIO\nshiori,test-engine\nshiori.transport,{mode}\n", encoding="utf-8")
        shutil.copytree(example("kitsune") / "shell", root / "shell")
        for request, expected, event in ((REQUEST, REPLY, b"OnTest"),
                                         (LEGACY_REQUEST, LEGACY_REPLY, b"OnLegacy")):
            for args, sequence in ((["stdio", mode, "-", peer], event),
                                   (["request", root, "-"], b"OnBoot," + event + b",OnClose")):
                reply = subprocess.check_output([exe, *args], input=request, timeout=20)
                require(reply == expected, reply)
                require((master / "events").read_bytes() == sequence, sequence)
                (master / "events").unlink()
        print(f"{mode}: direct load, SHIORI/3.0 UTF-8 and SHIORI/2.2 Shift_JIS, lifecycle and unload passed")


if __name__ == "__main__":
    if Path(__file__).name == "test-engine":
        engine()
    else:
        for protocol in ("shiolink", "shiori-exe"):
            exercise(Path(sys.argv[1]).resolve(strict=True), protocol)
