"""Run native SHIORI libraries or pinned DLLs against original dictionaries and a free Shell."""

import argparse
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile

from fetch_examples import example


HERE = Path(__file__).resolve().parent
ENGINES = ("yaya", "aosora", "satori", "kawari", "minato", "pasta")
POSIX = {"yaya": "libaya5.so", "satori": "libsatori.so", "kawari": "libshiori.so"}


def install_dll(name, master, cache):
    spec = json.loads((HERE / "engines" / name / "engine.json").read_text(encoding="utf-8"))
    asset = spec["url"].rsplit("/", 1)[1]
    if cache:
        data = (cache / name / asset).read_bytes()
    else:
        with urlopen(spec["url"], timeout=45) as stream:
            data = stream.read(32 * 1024 * 1024)
    if sha256(data).hexdigest() != spec["sha256"]:
        raise ValueError(f"{name}: checksum mismatch for {asset}")
    # Only the selected engine and optional official template are used.
    (member, dll), = spec["files"].items()
    if Path(dll).name != dll or not dll.endswith(".dll"):
        raise ValueError(f"Unexpected DLL path: {dll}")
    template = None
    if asset.endswith(".zip"):
        with ZipFile(BytesIO(data)) as archive:
            contents = archive.read(member)
            if "template" in spec:
                template = archive.read(spec["template"])
    elif member == asset and asset.endswith(".dll"):
        contents = data
    else:
        raise ValueError(f"Unexpected asset: {asset}")
    (master / dll).write_bytes(contents)
    return dll, template


def install(name, root, cache, native=None):
    master = root / "ghost/master"
    shutil.copytree(HERE / "engines" / name / "master", master)
    shutil.copytree(example("kitsune") / "shell", root / "shell")
    if native is None:
        return install_dll(name, master, cache)

    # No explicit SHIORI: exercise the upstream Linux library name.
    library = POSIX[name]
    shutil.copyfile(native, master / library)
    desc = master / "descript.txt"
    lines = desc.read_bytes().splitlines(keepends=True)
    desc.write_bytes(b"".join(line for line in lines if not line.startswith(b"shiori,")))
    return library, None


def events(exe, package, name, label, env, cases):
    for event, arg, marker in cases:
        cmd = [exe, "boot", package]
        request = b""
        if event != "OnBoot":
            cmd = [exe, "request", package, "-"]
            request = ("GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: YASSP\r\nSecurityLevel: local\r\n"
                       f"ID: {event}\r\nReference0: {arg}\r\n\r\n").encode()
        reply = subprocess.check_output(cmd, input=request, timeout=60, env=env)
        fields = reply.split(b"\r\n")
        if (not fields[0].startswith(b"SHIORI/3.0 200 ") or fields[-2:] != [b"", b""] or
                not any(line.startswith(b"Value: ") and marker in line for line in fields)):
            raise AssertionError(f"{name} {event}: {reply[:1024]!r}")
    if name == "satori":
        # Satori adapts the old Event field and can return Sentence under
        # a SHIORI/3.0 status line. Do not rewrite it to Value in transit.
        wire = (b"GET Sentence SHIORI/2.2\r\nCharset: UTF-8\r\nSender: YASSP\r\n"
                b"SecurityLevel: local\r\nEvent: OnTest\r\nReference0: Older42\r\n\r\n")
        legacy = subprocess.check_output([exe, "request", package, "-"], input=wire, timeout=60, env=env)
        if not any(line.startswith(b"Sentence: ") and b"YASSP-Older42" in line for line in legacy.split(b"\r\n")):
            raise AssertionError(f"Satori SHIORI/2.2: {legacy[:1024]!r}")
        print(f"{name} ({label}): SHIORI/2.2 Event and Sentence passed", flush=True)
    print(f"{name} ({label}): {', '.join(row[0] for row in cases)} passed; host exited cleanly", flush=True)


def nested_raises(exe, package, name, env):
    # The second ID combines state set at boot with Reference2 after an empty slot.
    # A host that just parses the scripts, or drops a reply, never reaches \-.
    cmd = [exe, "--ghost", package, "--headless", "--sstp-listen", "none", "--trace"]
    with tempfile.TemporaryDirectory(prefix="yassp-home-") as home:
        result = subprocess.run(cmd, env=dict(os.environ if env is None else env, YASSP_HOME=home),
                                stderr=subprocess.PIPE, timeout=60)
    expected = [b"SHIORI GET OnBoot", b"SHIORI GET OnLoopStage", b"SHIORI GET OnLoopPing42"]
    seen = [line for line in result.stderr.splitlines() if line in expected]
    if result.returncode or seen != expected:
        raise AssertionError(f"{name} nested raises: exit={result.returncode}, events={seen!r}, "
                             f"stderr={result.stderr[-2048:]!r}")
    print(f"{name}: nested raises and script termination passed", flush=True)


def minato_template(exe, data):
    # Independent of our dictionary and Kitsune. Do not install the NAR or
    # use its paths as destinations outside the fresh temporary package.
    with tempfile.TemporaryDirectory(prefix="yassp-template-") as folder:
        root = Path(folder)
        with ZipFile(BytesIO(data)) as archive:
            for member in archive.infolist():
                if member.is_dir():
                    continue
                dest = (root / member.filename).resolve()
                if not dest.is_relative_to(root.resolve()):
                    raise ValueError(f"Unexpected template path: {member.filename}")
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(archive.read(member))
        events(exe, root, "minato", "upstream template", None, (
            ("OnBoot", "", "今日も開発".encode()),
            ("OnMenu", "", b",OnRandomTalk]"),
        ))
        snapshot = root / "snapshot.png"
        subprocess.run([exe, "snapshot", root, "0", "-o", snapshot], check=True, timeout=60)
        with snapshot.open("rb") as stream:
            header = stream.read(24)
        if header != b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + struct.pack(">II", 355, 500):
            raise AssertionError(f"unexpected template snapshot: {header!r}")
        print("minato (upstream template): 355x500 surface 0 passed", flush=True)


def exercise(exe, name, cache, native, with_dll):
    cases = (("OnBoot", "", b"YASSP-boot"), ("OnTest", "Ping42", b"YASSP-Ping42"))
    with tempfile.TemporaryDirectory(prefix="yassp-雪-" if native else "yassp-") as folder:
        package = Path(folder)
        library, template = install(name, package, cache, native)
        # A successful native run must not be the Windows DLL running in Wine.
        env = dict(os.environ, PATH=str(package / "no-wine")) if native else None
        events(exe, package, name, library, env, cases)
        if name in ("yaya", "minato"):
            nested_raises(exe, package, name, env)
        if with_dll:
            master = package / "ghost/master"
            dll, _ = install_dll(name, master, cache)
            # No filename hint: only the selected PE's version info identifies it.
            (master / dll).rename(master / "voice.dll")
            with (master / "descript.txt").open("ab") as desc:
                desc.write(b"\nshiori,voice.dll\n")
            events(exe, package, name, f"voice.dll -> {library}", env, cases)
    if template is not None:
        minato_template(exe, template)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--engine", choices=ENGINES, help="default: all engines")
    parser.add_argument("--cache", type=Path, help="read cached DLL releases under ENGINE/FILENAME instead of downloading")
    parser.add_argument("--native", type=Path, metavar="LIBRARY", help="use a locally compiled POSIX .so for --engine")
    parser.add_argument("--with-dll", action="store_true", help="also test native selection beside a renamed Windows DLL")
    options = parser.parse_args()
    if options.native and options.engine not in POSIX:
        parser.error("--native requires --engine yaya, satori or kawari")
    if options.with_dll and not options.native:
        parser.error("--with-dll requires --native")
    for engine in (options.engine,) if options.engine else ENGINES:
        exercise(options.exe.resolve(strict=True), engine, options.cache, options.native, options.with_dll)
