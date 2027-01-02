"""Exercise script SecurityLevel through the headless host, HTTP callbacks and SSTP."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

from host_smoke import TIMEOUT, expect, listener_port, response, stop_session
from loop_smoke import check, install, read_events


class Server(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.paths.append(self.path)
        if self.path == "/refresh":
            # The preceding synchronous download must already be visible.
            path = self.server.master / "var/latest.txt"
            self.server.before_refresh = path.read_bytes() if path.is_file() else None
        if self.path == "/fixture":
            body = b"private-download-marker"
        elif self.path in ("/refresh", "/second/cache.txt"):
            body = b"refreshed"
        else:
            body = b"answer"
        self.send_response(404 if self.path == "/missing" else 200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def wait_for(proc, master, name):
    deadline = time.monotonic() + TIMEOUT
    while True:
        events = read_events(master)
        if any(e["ID"] == name for e in events):
            return events
        if proc.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError((name, proc.poll(), [e["ID"] for e in events[-20:]]))
        time.sleep(0.01)


def send(port, event, origin=None, level="local"):
    fallback = "Script: from-web\r\n" if event == "OnWeb" else ""
    payload = (f"SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: Sample\r\nEvent: {event}\r\n{fallback}"
               f"SecurityLevel: {level}\r\nConnection: close\r\n\r\n").encode()
    if origin is not None:
        payload = (f"POST /api/sstp/v1 HTTP/1.1\r\nHost: localhost:{port}\r\nOrigin: {origin}\r\n"
                   f"Content-Type: text/plain\r\nContent-Length: {len(payload)}\r\nConnection: close\r\n\r\n").encode() + payload
    with socket.create_connection(("127.0.0.1", port), TIMEOUT) as sock, sock.makefile("rb") as stream:
        sock.sendall(payload)
        data = stream.read()
        if origin is not None:
            data = data.split(b"\r\n\r\n", 1)[1]
        expect(event, response(data)[0], b"SSTP/1.4 200 OK")


def exercise(exe, server, base, legacy):
    root = base / "profile"
    server.paths.clear()
    server.before_refresh = None
    origin = f"http://127.0.0.1:{server.server_port}"
    followup = rf"\![execute,http-get,{origin}/followup,--nofile,--sync=OnFollow]"
    blocked = rf"\![execute,http-get,{origin}/blocked,--nofile,--sync=OnBlocked]"
    master = install(root, {
        "OnFirstBoot": r"\![raise,OnNested]",
        "OnNested": (rf"\![execute,http-get,{origin}/fixture,--nofile,--sync=OnProbe]"
                     rf"\![execute,http-get,{origin}/missing,--nofile,--sync=OnMissing]"
                     rf"\![execute,http-get,{origin}/initial,--file=latest.txt,--sync=OnSave]"
                     rf"\![execute,http-get,{origin}/refresh,--file=latest.txt,--sync=OnRefresh]"
                     rf"\![execute,http-get,{origin}/missing,--file=latest.txt,--sync=OnFileError]"
                     rf"\![execute,http-get,{origin}/first/cache.txt,--sync=OnDerived]"
                     rf"\![execute,http-get,{origin}/second/cache.txt,--sync=OnCollision]"
                     r"\![execute,dumpsurface,pics,0,0]\![notify,OnReady]\e"),
        "OnProbe": followup + r"\![notify,OnPlayed,private-reply-marker]\e",
        "OnFileErrorFailure": followup + r"\![notify,OnFailurePlayed]\e",
        "OnMissingFailure": {"SecurityLevel": "external", "Value": blocked + r"\![notify,OnDowngraded]\e"},
        "OnLocal": rf"\![execute,http-get,{origin}/local,--nofile,--sync=OnLocalDone]\![notify,OnLocalPlayed]\e",
        "OnRemote": {"SecurityLevel": "local", "Value": r"\![embed,OnRemoteChild]\e"},
        "OnRemoteChild": blocked + r"\![notify,OnRemotePlayed]\e",
        "OnLower": blocked + r"\e",
        "OnCloseAll": r"\-",
    })
    server.master = master
    if legacy:
        (root / ".yassp-settings.json").write_text(json.dumps({
            "permission_mode": "restricted", "program_mode": "restricted",
        }))
        (root / ".yassp-ghosts.json").write_text(json.dumps([
            {"root": str(master.parent.parent), "choices": {"permission_mode": "restricted"}},
        ]))
    env = dict(os.environ, HOME=str(base), XDG_DATA_HOME=str(base / "xdg"), YASSP_HOME=str(root))
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(name, None)
    cmd = [exe, "--headless", "--verbose", "--ghost", "loop", "--sstp-listen", "0", "--limit", "4"]
    with tempfile.TemporaryFile() as trace, subprocess.Popen(
            cmd, env=env, start_new_session=True, stderr=trace) as proc:
        try:
            port = listener_port(proc)
            wait_for(proc, master, "OnReady")
            send(port, "OnLocal")
            wait_for(proc, master, "OnLocalPlayed")
            send(port, "OnWeb", "http://localhost:12345")
            send(port, "OnRemote", "https://192.0.2.1")
            wait_for(proc, master, "OnRemotePlayed")
            send(port, "OnLower", level="external")
            expect("exit", proc.wait(timeout=TIMEOUT), 0)
        except BaseException:
            stop_session(proc)
            raise
        trace.seek(0)
        output = trace.read()
    rows = [json.loads(line) for line in output.splitlines() if line.startswith(b"{")]
    if not rows:
        raise AssertionError("no verbose trace to check for prompts or private data")
    if b"private-download-marker" in output or b"private-reply-marker" in output:
        raise AssertionError("HTTP data or callback reply leaked to the console")
    events = read_events(master)
    expect("surface export", (master / "pics/surface0.png").is_file(), True)
    latest = master / "var/latest.txt"
    derived = master / "var/cache.txt"
    expect("HTTP deliveries", server.paths, ["/fixture", "/followup", "/missing", "/initial", "/refresh",
                                             "/missing", "/followup", "/first/cache.txt", "/second/cache.txt", "/local"])
    callback = {"SecurityLevel": "local", "SenderType": "internal"}
    check(events, "OnProbe", Reference3="private-download-marker", Reference4="200", **callback)
    check(events, "OnTranslate", source="OnProbe", **callback)
    check(events, "OnMissingFailure", Reference4="404", **callback)
    check(events, "OnDowngraded", "NOTIFY", SecurityLevel="external")
    check(events, "OnPlayed", "NOTIFY", Reference0="private-reply-marker", SecurityLevel="local")
    check(events, "OnSave", Reference3=str(latest), Reference4="200", **callback)
    check(events, "OnRefresh", Reference3=str(latest), Reference4="200", **callback)
    check(events, "OnFileErrorFailure", Reference4="404", **callback)
    check(events, "OnFailurePlayed", "NOTIFY", SecurityLevel="local")
    expect("initial explicit download", server.before_refresh, b"answer")
    expect("refresh survives failed request", latest.read_bytes(), b"refreshed")
    check(events, "OnDerived", Reference3=str(derived), Reference4="200")
    check(events, "OnCollisionFailure", Reference4="fileio")
    expect("derived filename never overwritten", derived.read_bytes(), b"answer")
    check(events, "OnLocalDone", Reference3="answer", **callback)
    check(events, "OnRemoteChild", SecurityLevel="external")
    check(events, "OnRemotePlayed", "NOTIFY", SecurityLevel="external")
    for event in ("OnLocal", "OnWeb", "OnRemote", "OnLower"):
        trusted = event in ("OnLocal", "OnWeb")
        check(events, event, SenderType="external,sstp", SecurityLevel="local" if trusted else "external")
    translated = [e for e in events if e["ID"] == "OnTranslate" and e.get("Reference0") == "from-web"]
    expect("fallback origin", [(e.get("Sender"), e.get("SecurityOrigin"), e.get("SecurityLevel")) for e in translated],
           [("Sample", "http://localhost:12345", "local")])
    print(f"SecurityLevel (legacy settings={legacy}): passed")


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Server) as server:
        server.paths = []
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            for legacy in (False, True):
                with tempfile.TemporaryDirectory(prefix="yassp-permission-") as directory:
                    exercise(Path(sys.argv[1]).resolve(strict=True), server, Path(directory), legacy)
        finally:
            server.shutdown()
            thread.join()
