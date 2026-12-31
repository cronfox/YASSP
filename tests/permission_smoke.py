"""Exercise script and program permissions through the headless host and loopback HTTP."""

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
        expect(event, response(data)[0], b"SSTP/1.4 200 OK" if fallback else b"SSTP/1.4 204 No Content")


def exercise(exe, server, base, profile, personal, program, local, http):
    root = base / "profile"
    server.paths.clear()
    server.before_refresh = None
    origin = f"http://127.0.0.1:{server.server_port}"
    # A local SHIORI callback must not give its reply the caller's HTTP authority.
    followup = rf"\![execute,http-get,{origin}/blocked,--nofile,--sync=OnBlocked]"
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
        "OnCloseAll": r"\-",
    })
    server.master = master
    settings = {}
    if profile:
        settings["permission_mode"] = profile
    if program:
        settings["program_mode"] = program
    if settings:
        (root / ".yassp-settings.json").write_text(json.dumps(settings))
    if personal:
        (root / ".yassp-ghosts.json").write_text(json.dumps([
            {"root": str(master.parent.parent), "choices": {"permission_mode": personal}},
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
            send(port, "OnWeb", "http://localhost:12345")
            send(port, "OnRemote", "https://192.0.2.1")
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
    expect("headless permission prompts", [r for r in rows if r["event"] == "permission.pending"], [])
    if b"private-download-marker" in output or b"private-reply-marker" in output:
        raise AssertionError("HTTP data or callback reply leaked to the console")
    events = read_events(master)
    expect("surface export", (master / "pics/surface0.png").is_file(), local)
    latest = master / "var/latest.txt"
    derived = master / "var/cache.txt"
    if http:
        expect("HTTP deliveries", server.paths, ["/fixture", "/missing", "/initial", "/refresh", "/missing",
                                                 "/first/cache.txt", "/second/cache.txt"])
        callback = {"SecurityLevel": "local", "SenderType": "internal"}
        check(events, "OnProbe", Reference3="private-download-marker", Reference4="200", **callback)
        check(events, "OnTranslate", source="OnProbe", **callback)
        check(events, "OnMissingFailure", Reference4="404", **callback)
        check(events, "OnPlayed", "NOTIFY", Reference0="private-reply-marker", SecurityLevel="external")
        check(events, "OnSave", Reference3=str(latest), Reference4="200", **callback)
        check(events, "OnRefresh", Reference3=str(latest), Reference4="200", **callback)
        check(events, "OnFileErrorFailure", Reference4="404", **callback)
        check(events, "OnFailurePlayed", "NOTIFY", SecurityLevel="external")
        expect("initial explicit download", server.before_refresh, b"answer")
        expect("refresh survives failed request", latest.read_bytes(), b"refreshed")
        check(events, "OnDerived", Reference3=str(derived), Reference4="200")
        check(events, "OnCollisionFailure", Reference4="fileio")
        expect("derived filename never overwritten", derived.read_bytes(), b"answer")
    else:
        expect("HTTP deliveries", server.paths, [])
        check(events, "OnProbeFailure", SecurityLevel="local", SenderType="internal")
        check(events, "OnSaveFailure")
        expect("no downloaded files", (latest.exists(), derived.exists()), (False, False))
    for event in ("OnLocal", "OnWeb", "OnRemote", "OnLower"):
        trusted = local and event in ("OnLocal", "OnWeb")
        check(events, event, SenderType="external,sstp", SecurityLevel="local" if trusted else "external")
    translated = [e for e in events if e["ID"] == "OnTranslate" and e.get("Reference0") == "from-web"]
    expect("fallback origin", [(e.get("Sender"), e.get("SecurityOrigin"), e.get("SecurityLevel")) for e in translated],
           [("Sample", "http://localhost:12345", "local" if local else "external")])
    print(f"policy profile={profile}, Ghost={personal}, program={program}: passed")


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Server) as server:
        server.paths = []
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            # Profile, Ghost override, program mode, local script privileges, direct HTTP.
            for case in [(None, None, "ssp", True, True),
                         ("restricted", None, "ssp", False, False),
                         ("ssp", "restricted", "ssp", False, False),
                         ("restricted", "ssp", "ssp", True, True),
                         ("ssp", None, "restricted", True, False),
                         (None, None, None, True, False)]:
                with tempfile.TemporaryDirectory(prefix="yassp-permission-") as directory:
                    exercise(Path(sys.argv[1]).resolve(strict=True), server, Path(directory), *case)
        finally:
            server.shutdown()
            thread.join()
