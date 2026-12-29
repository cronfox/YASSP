"""Measure visible E1M1 motion with a local SSP_DOOM 1.4 NAR, without audio.

Linux; requires bubblewrap, Xvfb and system Python 3 with numpy, psutil and
python-xlib. Windows DLLs require Wine. Ninix comparisons use xcompmgr and
pycairo for all participants. Writes one JSON object per trial. FPS describes
the median tile's visible changes, not SHIORI requests or game ticks. Exit 2
means a trial was rejected. No host display, profile or Wine prefix is used.
"""

import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import resource
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zipfile


MODES = ("tiles", "tiles256", "tiles320", "tiles320_256", "balloon", "balloon320")
PROFILE = Path("/case/profile")
GHOST = PROFILE / "ghost/ssp_doom"
TRACE = Path("/case/trace")
NINIX = {
    "ninix-kagari": ("bin/ninix", "lib/yaya/libaya5.so"),
    "ninixw": ("bin/ninixw", "lib/libaya5.so"),
}


def prepare(mode, reference):
    # All engines get independent writable profiles. Never install the NAR
    # or load bundled Ghosts, plugins, audio or a previous user's saved state.
    packages = [("/input.nar", {"ghost/master/": GHOST / "ghost/master",
                                "shell/": GHOST / "shell", "doomb/": PROFILE / "balloon/doomb"})]
    if reference:
        packages.append(("/ssp.zip", {"data/language/": PROFILE / "data/language",
                                      "data/ssp-pictures/": PROFILE / "data/ssp-pictures"}))
    remaining = 512 << 20
    for archive, roots in packages:
        with zipfile.ZipFile(archive) as z:
            for member in z.infolist():
                name = member.filename.replace("\\", "/")
                if member.is_dir() or name.lower().startswith("ghost/master/sound/"):
                    continue
                if ".." in name.split("/") or name.startswith("/"):
                    raise ValueError("unsafe archive member")
                if archive == "/ssp.zip" and name in ("ssp.exe", "data/SSPH.exe", "data/ssp_appicon.png",
                                                       "data/ssp_toast_error.png", "data/ssp_toast_info.png",
                                                       "data/ssp_toast_warning.png"):
                    target = PROFILE / name
                else:
                    target = next((root / name[len(prefix):] for prefix, root in roots.items()
                                   if name.startswith(prefix)), None)
                    if target is None or target.suffix.lower() not in (".txt", ".dic", ".dll", ".png"):
                        continue
                remaining -= member.file_size
                if remaining < 0 or member.file_size > 64 << 20 or not target.is_relative_to(PROFILE):
                    raise ValueError("invalid runtime archive")
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as out:
                    out.write(z.read(member))
    # The Ghost persists these variables itself when changing display modes.
    values = {"DL_MODE": mode, "DL_AUTOSTART": 1, "DL_STARTMAP": "E1M1", "DL_STARTSKILL": 2,
              "SND_BGM_VOL": 0, "SND_SE_VOL": 0}
    lines = ["//savefile_charset,UTF-8", *(f'{key},{json.dumps(value)},",",' for key, value in values.items())]
    (GHOST / "ghost/master/yaya_variable.cfg").write_bytes(("\r\n".join(lines) + "\r\n").encode())


def framebuffer():
    xvfb = subprocess.Popen(["/tools/Xvfb", "-displayfd", "1", "-screen", "0", "1280x1024x24",
                             "-dpi", "96", "-nolisten", "tcp", "-noreset", "-fbdir", "/tmp"],
                            stdout=subprocess.PIPE)
    os.environ["DISPLAY"] = f":{int(xvfb.stdout.readline())}"
    with open("/tmp/Xvfb_screen0", "rb") as f:
        fb = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    # XWD header (network byte order), then XColor entries, then native pixels.
    hdr = struct.unpack_from(">25I", fb)
    if hdr[11] != 32 or hdr[7] != 0 or hdr[14:17] != (0xff0000, 0xff00, 0xff):
        raise RuntimeError("expected little-endian Xvfb TrueColor")
    return np.ndarray((hdr[5], hdr[4]), dtype="<u4", buffer=fb, offset=hdr[0] + hdr[19] * 12,
                      strides=(hdr[12], 4))


def composite(display):
    from Xlib import Xatom
    # xcompmgr's default grey backdrop would count transparent holes as pixels.
    root = display.screen().root
    black = root.create_pixmap(1, 1, display.screen().root_depth)
    black.fill_rectangle(black.create_gc(foreground=0), 0, 0, 1, 1)
    root.change_property(display.intern_atom("_XROOTPMAP_ID"), Xatom.PIXMAP, 32, [black.id])
    owner = display.intern_atom("_NET_WM_CM_S0")
    display.sync()
    process = subprocess.Popen(["/tools/xcompmgr", "-n"], stdout=subprocess.DEVNULL)
    deadline = time.monotonic() + 5
    while not display.get_selection_owner(owner):
        if process.poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError("xcompmgr did not acquire the X11 compositor selection")
        time.sleep(.02)
    return process


def find_hud(screen, row):
    # The counters and face change, but not the textured top edge of surface 5.
    # Match the rendered pixels, not an engine's particular window hierarchy.
    width = len(row)
    ys, xs = np.nonzero((screen[:, :screen.shape[1] - width + 1] & 0xffffff) == row[0])
    for dx in (1, 2, width // 2):
        keep = (screen[ys, xs + dx] & 0xffffff) == row[dx]
        ys, xs = ys[keep], xs[keep]
    for y, x in zip(ys, xs):
        if ((screen[y, x:x + width] & 0xffffff) == row).mean() > .9:
            return int(x), int(y)
    return None


def wait_game(display, screen, mode, process, evidence, compositor):
    from Xlib import X, error
    w, h = (640, 336) if "320" in mode else (480, 252)
    bh = h * 4 // 21
    if compositor:
        import cairo
        shell = GHOST / "shell" / ("master320" if "320" in mode else "master")
        hud = cairo.ImageSurface.create_from_png(str(shell / "surface5.png"))
        if (hud.get_width(), hud.get_height()) != (w, bh):
            raise ValueError("unexpected SSP_DOOM HUD size")
        row = np.frombuffer(hud.get_data(), dtype="<u4", count=w) & 0xffffff
    deadline = time.monotonic() + 55
    warm = False
    while time.monotonic() < deadline:
        time.sleep(.1)
        if process.poll() is not None:
            raise RuntimeError(f"engine exited {process.returncode} before gameplay")
        windows = []
        for window in display.screen().root.query_tree().children:
            try:
                if window.get_attributes().map_state == X.IsViewable:
                    g = window.get_geometry()
                    windows.append((window, g.x, g.y, g.width, g.height))
            except (error.BadWindow, error.BadDrawable):  # loading window disappeared
                continue
        if compositor:
            if compositor.poll() is not None:
                raise RuntimeError("X11 compositor exited before gameplay")
            bar = find_hud(screen, row) if windows else None
        else:
            bar = next((v[1:3] for v in windows if v[3:] == (w, bh)), None)
        evidence.update(windows=len(windows), hud=bar is not None)
        if bar is None:
            continue
        x, top = bar
        y = top - h
        panels = [v for v in windows if v[3:] == (w, h)]
        offsets = [(v[1] - x, v[2] - y) for v in panels]
        evidence.update(region=[x, y, w, h], panel_offsets=offsets)
        if x < 0 or y < 0 or x + w > screen.shape[1] or top + bh > screen.shape[0]:
            continue
        if mode.startswith("tiles"):
            tiles = {(v[1], v[2]) for v in windows if v[3:] == (w // 8, h // 7)}
            expected = {(x + i * w // 8, y + j * h // 7) for i in range(8) for j in range(7)}
            evidence.update(tiles=len(tiles), misplaced=sorted(tiles - expected)[:4])
            if not compositor and (offsets != [(0, 0)] or tiles != expected):
                continue
        elif not compositor and offsets != [(0, 0), (0, 0)]:
            continue
        # Preserve the strict window-layout regression test on bare Xvfb.
        # Composited desktops can also present one flattened playfield.
        focus = next((v[0] for v in windows if v[1] <= x and v[2] <= y
                      and v[1] + v[3] >= x + w and v[2] + v[4] >= top), None)
        evidence["playfield"] = focus is not None
        if focus is None and mode.startswith("tiles") and tiles == expected:
            focus = next(v[0] for v in windows if v[1:3] == (x, y))
            evidence["playfield"] = True
        if focus is None:
            continue
        # The title has an empty ammo counter. Wait for the red digits on the HUD.
        ammo = screen[top:top + bh, x:x + w // 7]
        evidence["ammo_red"] = round(float(((ammo & 0xff0000) > 0x950000).mean()), 3)
        if evidence["ammo_red"] > .05:
            if not warm:
                warm = True
                time.sleep(.6)
                continue  # Recheck window geometry after startup animations.
            focus.set_input_focus(X.RevertToParent, X.CurrentTime)
            display.sync()
            return screen[y:top + bh, x:x + w], h
    if not evidence.get("hud"):
        raise RuntimeError("no visible HUD before startup deadline")
    if not evidence.get("playfield"):
        raise RuntimeError("HUD visible but no aligned playfield above it")
    raise RuntimeError("no active gameplay layout with ammo HUD")


def totals(excluded):
    # Count all post-launch processes in this private namespace. RSS is
    # summed (shared pages can appear more than once), not a peak or PSS.
    import psutil
    rss, cpu = {}, {}
    for process in psutil.process_iter(["name", "create_time", "memory_info", "cpu_times"]):
        info = process.info
        identity = (process.pid, info["create_time"])
        if identity not in excluded and info["memory_info"] and info["cpu_times"]:
            name = info["name"]
            rss[name] = rss.get(name, 0) + info["memory_info"].rss
            cpu[identity] = info["cpu_times"].user + info["cpu_times"].system
    return {key: round(size / 2**20, 2) for key, size in rss.items()}, cpu


def capture(view, seconds, key=None):
    # Keep the hot loop to one strided copy. Classify after releasing the key.
    samples = view[2::4, 2::4]
    data = np.empty((int(seconds * 500) + 2, *samples.shape), np.uint32)
    data[0] = samples
    times = [0.0]
    if key:
        key("d", True)
    start = time.monotonic()
    try:
        while times[-1] < seconds:
            target = start + len(times) * .002
            delay = target - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            data[len(times)] = samples
            times.append(time.monotonic() - start)
    finally:
        if key:
            key("d", False)
    return np.array(times), data[:len(times)]


def changes(times, frames, result=None):
    _, h, w = frames.shape

    def tiles(mask):
        return mask.reshape(len(mask), 7, h // 7, 8, w // 8).mean(axis=(2, 4)).reshape(-1, 56)

    frames &= 0xffffff
    if result is not None:
        active = tiles(frames != 0)
        result.update(black_fraction=round(float((active.mean(axis=1) < .05).mean()), 4),
                      coverage=round(float(active.mean()), 4),
                      tile_coverage=[round(float(x), 3) for x in active.mean(axis=0)],
                      sample_p99_ms=round(float(np.percentile(np.diff(times), 99) * 1000), 2))
    # Carry the last visible color across a clear. Erasing and redisplaying
    # the same image must never score as movement, even on one tile.
    for prev, frame in zip(frames, frames[1:]):
        np.copyto(frame, prev, where=frame == 0)
    changed = tiles((frames[1:] != frames[:-1]) & (frames[:-1] != 0))
    # Debounce each tile independently. Two halves of a single tiled paint
    # cannot score twice, regardless of how far apart they reach Xvfb.
    histories = []
    for tile in changed.T:
        seen = []
        for t in times[1:][tile >= .05]:
            if not seen or t - seen[-1] >= .012:
                seen.append(t)
        histories.append(np.array(seen))
    return histories


def analyze(times, frames, idle, result):
    histories = changes(times, frames, result)
    # Use the lower median: a minority of very busy tiles does not define
    # the rate. Compare both halves of the turn against the initial idle view.
    counts = sorted(map(len, histories))
    views = counts[27]
    duration = times[-1]
    idle_fps = sorted(map(len, changes(*idle)))[27] / idle[0][-1]
    first_half = [np.count_nonzero(seq < duration / 2) for seq in histories]
    last_half = [len(seq) - n for seq, n in zip(histories, first_half)]
    result.update(views=views, seconds=round(duration, 4), idle_fps=round(idle_fps, 2),
                  fps=round(views / duration, 2))
    if views < 2 or views / duration <= idle_fps or min(sorted(first_half)[27], sorted(last_half)[27]) == 0:
        raise RuntimeError("no sustained response to D beyond idle motion")
    if result["black_fraction"] > .5 or result["coverage"] < .35:
        raise RuntimeError("insufficient visible coverage")
    median, p95 = np.percentile(np.concatenate([np.diff(seq) for seq in histories]) * 1000, [50, 95])
    first = np.median([seq[0] for seq in histories if len(seq)])
    result.update(median_ms=round(median, 1), p95_ms=round(p95, 1), first_ms=round(first * 1000, 1))


def launch(engine):
    if engine == "ssp":
        return ["wine", "ssp.exe"]
    if engine == "yassp":
        return ["/app/yassp", "--profile", PROFILE, "--sstp-listen", "none", "--ghost", GHOST,
                "--balloon", PROFILE / "balloon/doomb"]
    binary = Path("/opt") / engine / NINIX[engine][0]
    os.environ["PATH"] = f"{binary.parent}:{os.environ['PATH']}"
    command = [binary, "--ghost", GHOST.name]
    if engine == "ninix-kagari":
        (Path.home() / ".ninix").symlink_to(PROFILE)
        command.append("--exit-if-not-found")
    else:
        os.environ["NINIXW_HOME_PATH"] = str(PROFILE)
    return command


def proof(stage, image):
    if not Path("/proof").exists():
        return
    with open(f"/proof/{stage}.ppm", "wb") as f:
        f.write(f"P6\n{image.shape[1]} {image.shape[0]}\n255\n".encode())
        f.write(image.view(np.uint8).reshape(*image.shape, 4)[:, :, 2::-1].tobytes())


def native_loaded(library):
    # A launcher's search path can select another copy despite our bind mount.
    # Check once outside the sampling interval, in the private PID namespace.
    # The bind target is immutable. On btrfs /proc reports the superblock
    # device, not the subvolume device returned by stat().
    target = b" " + os.fsencode(library) + b"\n"
    for maps in Path("/proc").glob("[0-9]*/maps"):
        try:
            with maps.open("rb") as lines:
                for line in lines:
                    if line.endswith(target) and b"x" in line.split(None, 2)[1]:
                        return True
        except (ProcessLookupError, FileNotFoundError, PermissionError):  # exited or non-dumpable helper
            continue
    return False


def measure(mode, seconds, engine, result):
    from Xlib import XK, X, display
    from Xlib.ext import xtest
    screen = framebuffer()
    d = display.Display()

    def key(name, down):
        code = d.keysym_to_keycode(XK.string_to_keysym(name))
        xtest.fake_input(d, X.KeyPress if down else X.KeyRelease, code)
        d.sync()

    compositor = composite(d) if Path("/tools/xcompmgr").exists() else None
    command = launch(engine)
    native = os.environ.get("BENCH_NATIVE_YAYA")
    _, excluded = totals({})
    started = time.monotonic()
    with TRACE.open("wb") as log:
        process = subprocess.Popen(command, cwd=PROFILE if engine == "ssp" else "/case", stdout=log, stderr=log)
    try:
        area, h = wait_game(d, screen, mode, process, result, compositor)
        if native and not native_loaded(native):
            raise RuntimeError("the requested native YAYA library is not loaded")
    except RuntimeError:
        result["wait_seconds"] = round(time.monotonic() - started, 3)
        proof("failed", screen)
        raise
    result["ready_seconds"] = round(time.monotonic() - started, 3)
    idle = capture(area[:h], .35)
    start_image = area.copy()
    _, cpu = totals(excluded)
    start = time.monotonic()
    times, frames = capture(area[:h], seconds, key)
    elapsed = time.monotonic() - start
    rss, end_cpu = totals(excluded)
    motion = area.copy()
    shared = cpu.keys() & end_cpu.keys()
    result.update(cpu_cores=round(sum(end_cpu[k] - cpu[k] for k in shared) / elapsed, 2),
                  process_churn=len(cpu.keys() ^ end_cpu.keys()), endpoint_rss_mib=round(sum(rss.values()), 2),
                  processes=rss)
    key("Escape", True)
    key("Escape", False)
    # A slow renderer may still have a gameplay frame queued when Escape
    # arrives. Wait for the pale pause panel, not merely any screen change.
    deadline = time.monotonic() + 4
    while True:
        pause = area.copy()
        result["paused"] = bool(((pause[:h] & 0xff00) > 0xa000).mean() > .5 and
                                (pause[:h] != motion[:h]).mean() > .5)
        if result["paused"] or time.monotonic() >= deadline:
            break
        time.sleep(.05)
    for stage, image in (("start", start_image), ("motion", motion), ("pause", pause)):
        proof(stage, image)
    if compositor and compositor.poll() is not None:
        raise RuntimeError("X11 compositor exited during measurement")
    analyze(times, frames, idle, result)
    if not result["paused"]:
        raise RuntimeError("Escape did not display the pause panel")


def worker():
    # Only entered by the isolated interpreter below; namespace teardown kills
    # the whole Wine/process tree, even on timeout or an unsuccessful trial.
    global np
    import numpy as np
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_FSIZE, (512 << 20, 512 << 20))
    resource.setrlimit(resource.RLIMIT_CPU, (90, 90))
    for folder in ("home", "runtime"):
        Path(folder).mkdir(mode=0o700)
    Path("/tmp/.X11-unix").mkdir(mode=0o700, exist_ok=True)
    engine, mode, seconds = sys.argv[1:]
    result = {}
    try:
        prepare(mode, engine == "ssp")
        measure(mode, float(seconds), engine, result)
    except (RuntimeError, ValueError, OSError, zipfile.BadZipFile) as exc:
        result.pop("fps", None)
        result["error"] = str(exc)
    print(json.dumps(result), flush=True)


def sandbox(args, mode, engine, folder):
    command = ["bwrap", "--unshare-all", "--new-session", "--die-with-parent", "--clearenv",
               "--hostname", "doom-bench", "--ro-bind", "/usr", "/usr", "--proc", "/proc", "--dev", "/dev",
               "--tmpfs", "/tmp", "--tmpfs", "/run", "--bind", folder, "/case", "--chdir", "/case",
               "--ro-bind", Path(__file__).resolve(), "/bench.py", "--ro-bind", args.nar, "/input.nar",
               "--ro-bind", shutil.which("Xvfb"), "/tools/Xvfb"]
    for path in ("/etc/ld.so.cache", "/etc/fonts", "/var/cache/fontconfig"):
        command += ["--ro-bind-try", path, path]
    for path in ("/bin", "/lib", "/lib64"):
        if Path(path).is_symlink():
            command += ["--symlink", Path(path).resolve(), path]
        elif Path(path).exists():
            command += ["--ro-bind", path, path]
    if args.ninix_kagari or args.ninixw:
        command += ["--ro-bind", shutil.which("xcompmgr"), "/tools/xcompmgr"]
    native = None
    if engine == "ssp":
        command += ["--ro-bind", args.ssp_zip, "/ssp.zip"]
    elif engine == "yassp":
        command += ["--ro-bind", args.yassp, "/app/yassp"]
        for name in ("libyassp-wx.so", "i18n"):
            command += ["--ro-bind", args.yassp.parent / name, f"/app/{name}"]
        if args.native_yaya:
            native = GHOST / "ghost/master/libaya5.so"
        else:
            wrapper = "yassp-wrapper-i386.exe"
            command += ["--ro-bind", args.yassp.parent / wrapper, f"/app/{wrapper}"]
    else:
        root = Path("/opt") / engine
        command += ["--ro-bind", args.ninix_kagari if engine == "ninix-kagari" else args.ninixw, root]
        native = root / NINIX[engine][1]
    if native:
        command += ["--ro-bind", args.native_yaya, native, "--setenv", "BENCH_NATIVE_YAYA", native]
    evidence = []
    if args.output:
        for name in ("start.ppm", "motion.ppm", "pause.ppm", "failed.ppm", "trace.log"):
            path = args.output / f"{engine}-{mode}-{name}"
            path.touch(mode=0o600, exist_ok=False)
            evidence.append(path)
            command += ["--bind", path, TRACE if name == "trace.log" else f"/proof/{name}"]
    # Local X tools may not be installed in /usr. Do not expose the caller's
    # PATH, library directories, desktop session or other environment variables.
    libs = {}
    for directory in os.environ.get("LD_LIBRARY_PATH", "").split(":"):
        if directory and not Path(directory).resolve().is_relative_to("/usr"):
            for lib in Path(directory).glob("lib*.so*"):
                if lib.is_file():
                    libs.setdefault(lib.name, lib.resolve())
    for name, lib in libs.items():
        command += ["--ro-bind", lib, f"/tools/lib/{name}"]
    disabled = ["mscoree", "mshtml", "winemenubuilder.exe", "winealsa.drv", "winepulse.drv",
                *(f"xaudio2_{i}" for i in range(10))]
    env = dict(HOME="/case/home", PATH="/tools:/usr/bin", LD_LIBRARY_PATH="/tools/lib", LANG="C.UTF-8",
               USER="tester", LOGNAME="tester", XDG_RUNTIME_DIR="/case/runtime", OPENBLAS_NUM_THREADS="1",
               WINEPREFIX="/case/private", WINEDEBUG="-all", WINEDLLOVERRIDES=",".join(disabled) + "=",
               XDG_SESSION_TYPE="x11", GDK_BACKEND="x11", GDK_SCALE="1", NO_AT_BRIDGE="1", GTK_USE_PORTAL="0", GTK_A11Y="none",
               LIBGL_ALWAYS_SOFTWARE="1", SDL_AUDIODRIVER="dummy", SDL_AUDIO_DRIVER="dummy")
    for key, value in env.items():
        command += ["--setenv", key, value]
    command += ["/usr/bin/python3", "-I", "-c", 'import runpy; runpy.run_path("/bench.py")["worker"]()',
                engine, mode, str(args.seconds)]
    try:
        proc = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, timeout=90 + args.seconds)
    except subprocess.TimeoutExpired:
        return {"error": "sandbox timeout"}
    finally:
        for path in evidence:
            if not path.stat().st_size:
                path.unlink()
    if proc.returncode:
        return {"error": f"sandbox exited {proc.returncode}"}
    return json.loads(proc.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("yassp", type=Path, help="Linux desktop executable; include Wine helper unless using --native-yaya")
    parser.add_argument("nar", type=Path, help="local SSP_DOOM 1.4 NAR")
    parser.add_argument("--ssp-zip", type=Path, help="also measure original SSP, e.g. ssp_2_9_53d.zip")
    parser.add_argument("--native-yaya", type=Path, help="use one Linux libaya5.so for YASSP and both Ninix hosts")
    parser.add_argument("--ninix-kagari", type=Path, help="also measure a Kagari prefix containing bin/ninix")
    parser.add_argument("--ninixw", type=Path, help="also measure a ninixw prefix containing bin/ninixw")
    parser.add_argument("--mode", choices=MODES, help="default: all six modes")
    parser.add_argument("--seconds", type=float, default=3, help="hold D for 0.5–10 seconds (default: 3)")
    parser.add_argument("--output", type=Path, help="save results.jsonl and cropped PPM evidence in a new directory")
    args = parser.parse_args()
    if not .5 <= args.seconds <= 10:
        parser.error("--seconds must be between 0.5 and 10")
    engines = ["yassp"]
    for engine, prefix in (("ninix-kagari", args.ninix_kagari), ("ninixw", args.ninixw)):
        if prefix:
            if not args.native_yaya:
                parser.error(f"--{engine} requires --native-yaya /path/to/libaya5.so")
            binary, library = NINIX[engine]
            if not os.access(prefix / binary, os.X_OK) or not (prefix / library).is_file():
                parser.error(f"--{engine} needs an installation containing {binary} and {library}")
            if engine == "ninixw" and (prefix / "lib/yaya.dll").resolve() != (prefix / library).resolve():
                parser.error("--ninixw needs lib/yaya.dll linked to lib/libaya5.so")
            engines.append(engine)
    composited = len(engines) > 1
    tools = ["bwrap", "Xvfb"]
    if composited:
        tools.append("xcompmgr")
        if subprocess.run(["/usr/bin/python3", "-I", "-c", "import cairo"], capture_output=True).returncode:
            parser.error("Ninix comparisons require pycairo for /usr/bin/python3")
    for tool in tools:
        if not shutil.which(tool):
            parser.error(f"missing {tool} on PATH")
    args.yassp = args.yassp.resolve(strict=True)
    args.nar = args.nar.resolve(strict=True)
    if args.native_yaya:
        args.native_yaya = args.native_yaya.resolve(strict=True)
        if not args.native_yaya.is_file():
            parser.error("--native-yaya must be a Linux shared library")
        with args.native_yaya.open("rb") as lib:
            if lib.read(4) != b"\x7fELF":
                parser.error("--native-yaya must be a Linux shared library")
            lib.seek(0)
            with mmap.mmap(lib.fileno(), 0, access=mmap.ACCESS_READ) as data:
                native_hash = hashlib.sha256(data).hexdigest()
    if args.ssp_zip:
        args.ssp_zip = args.ssp_zip.resolve(strict=True)
        engines.append("ssp")
    if args.output:
        args.output.mkdir(mode=0o700, parents=True)
    failed = False
    for mode in (args.mode,) if args.mode else MODES:
        for engine in engines:
            with tempfile.TemporaryDirectory(prefix="yassp-doom-") as folder:
                trial = sandbox(args, mode, engine, folder)
            failed |= "error" in trial
            if args.native_yaya and engine != "ssp":
                trial.update(shiori="native", yaya_sha256=native_hash)
            else:
                trial["shiori"] = "wine"
            line = json.dumps(dict(engine=engine, mode=mode, composited=composited, **trial))
            print(line, flush=True)
            if args.output:
                with (args.output / "results.jsonl").open("a") as output:
                    print(line, file=output)
    return 2 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
