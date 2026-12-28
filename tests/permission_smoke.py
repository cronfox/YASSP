"""Exercise both policy modes through real supervisor, interpreter and HTTP workers."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time

from host_smoke import TIMEOUT, expect, listener_port, process, response
from loop_smoke import check, install, read_events


class Server(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.paths.append(self.path)
        self.send_response(200)
        self.send_header("Content-Length", "6")
        self.end_headers()
        self.wfile.write(b"answer")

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


def exercise(exe, server, base, profile, personal, local):
    root = base / "profile"
    server.paths.clear()
    url = f"http://127.0.0.1:{server.server_port}/fixture"
    master = install(root, {
        "OnFirstBoot": r"\![raise,OnNested]",
        "OnNested": (rf"\![execute,http-get,{url},--nofile,--sync=OnProbe]"
                     r"\![execute,dumpsurface,pics,0,0]\![notify,OnReady]\e"),
        "OnCloseAll": r"\-",
    })
    if profile:
        (root / ".yassp-settings.json").write_text(json.dumps({"permission_mode": profile}))
    if personal:
        (root / ".yassp-ghosts.json").write_text(json.dumps([
            {"root": str(master.parent.parent), "choices": {"permission_mode": personal}},
        ]))
    env = dict(os.environ, HOME=str(base), XDG_DATA_HOME=str(base / "xdg"), YASSP_HOME=str(root))
    with process(exe, "--headless", "--ghost", "loop", "--sstp-listen", "0", "--limit", "4", env=env) as proc:
        port = listener_port(proc)
        events = wait_for(proc, master, "OnReady")
        if local:
            check(events, "OnProbe", Reference3="answer", Reference4="200", SecurityLevel="external")
        else:
            check(events, "OnProbeFailure", SecurityLevel="external")
        expect("HTTP deliveries", server.paths, ["/fixture"] if local else [])
        expect("surface export", (master / "pics/surface0.png").is_file(), local)
        send(port, "OnLocal")
        send(port, "OnWeb", "http://localhost:12345")
        send(port, "OnRemote", "https://example.org")
        send(port, "OnLower", level="external")
        expect("exit", proc.wait(timeout=TIMEOUT), 0)
    events = read_events(master)
    for event in ("OnLocal", "OnWeb", "OnRemote", "OnLower"):
        trusted = local and event in ("OnLocal", "OnWeb")
        check(events, event, SenderType="external,sstp", SecurityLevel="local" if trusted else "external")
    translated = [e for e in events if e["ID"] == "OnTranslate" and e.get("Reference0") == "from-web"]
    expect("fallback origin", [(e.get("Sender"), e.get("SecurityOrigin"), e.get("SecurityLevel")) for e in translated],
           [("Sample", "http://localhost:12345", "local" if local else "external")])
    print(f"policy profile={profile}, Ghost={personal}: passed")


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Server) as server:
        server.paths = []
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            for case in [(None, None, True), ("restricted", None, False),
                         ("ssp", "restricted", False), ("restricted", "ssp", True)]:
                with tempfile.TemporaryDirectory(prefix="yassp-permission-") as directory:
                    exercise(Path(sys.argv[1]).resolve(strict=True), server, Path(directory), *case)
        finally:
            server.shutdown()
            thread.join()
