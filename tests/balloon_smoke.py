"""Exercise the headless Balloon CLI with generated fixtures and pinned CC0 artwork."""

import argparse
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import zlib


def _render(exe, pack, *flags, number=0, data=b"", status=0, expect=(), env=None):
    cmd = [exe, "balloon", pack, str(number), *flags]
    result = subprocess.run(cmd, input=data, capture_output=True, timeout=30, env=env)
    out = result.stdout.decode("utf-8")
    if result.returncode != status or not set(expect).issubset(out.split()):
        raise AssertionError(f"{cmd}: expected exit {status} and {expect}, got {result}")
    return out


def _png(path, width, height, fill, *rectangles):
    """Write unfiltered grayscale (PNA), RGB or RGBA pixels in the temporary pack."""
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    channels = len(fill)
    header = struct.pack(">IIBBBBB", width, height, 8, {1: 0, 3: 2, 4: 6}[channels], 0, 0, 0)
    stride = 1 + width * channels
    rows = bytearray((b"\0" + fill * width) * height)
    for x, y, w, h, color in rectangles:
        row = color * w
        for line in range(y, y + h):
            start = line * stride + 1 + x * channels
            rows[start:start + len(row)] = row
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
                     chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def unmarked_pack(exe, root):
    # Use a GB18030 four-byte character that automatic CP932 decoding cannot
    # read. Resolving the painted icon checks both the root file and sidecar.
    pack = root / "unmarked"
    pack.mkdir()
    (pack / ".yassp-settings.json").write_text('{"balloon_encoding":"GB18030"}', encoding="utf-8")
    (pack / "descript.txt").write_bytes("name,𐀀\nuse_self_alpha,full\nclickwaitmarker.x,4\n".encode("gb18030"))
    (pack / "balloons0s.txt").write_bytes("clickwaitmarker.filename,𐀀\nclickwaitmarker.y,6\n".encode("gb18030"))
    paper, ink = bytes.fromhex("e0e8f0ff"), bytes.fromhex("20e840ff")
    _png(pack / "balloons0.png", 64, 48, paper)
    _png(pack / "𐀀.png", 5, 4, ink)
    reference = root / "unmarked-reference.png"
    _png(reference, 64, 48, paper, (4, 6, 5, 4, ink))
    _render(exe, pack, "--wait", "--compare", reference, expect=("different=0",),
            env=dict(os.environ, YASSP_HOME=str(pack)))


def generated(exe, root):
    pack = root / "generated"
    pack.mkdir()
    desc = pack / "descript.txt"
    base = "charset,UTF-8\ntype,balloon\nname,Generated\nuse_self_alpha,full\n"
    paper = b"\xe0\xe8\xf0\xff"
    common, kero, third, local = (bytes.fromhex(c) for c in ("ff4040ff", "40ff40ff", "4040ffff", "ff40ffff"))
    old, frame0, down = (bytes.fromhex(c) for c in ("101010ff", "ffff00ff", "00ffffff"))
    reference = root / "expected.png"

    def check(asset, flags, *rectangles, scope=0, number=0):
        _png(reference, 80, 64, paper, *rectangles)
        _render(exe, pack, "--scope", str(scope), *flags, "--compare", reference,
                number=number, expect=(f"asset={asset}.png", "different=0"))

    for body in ("balloons0", "balloonk0", "balloonp2def0", "balloonk1", "balloons3"):
        _png(pack / f"{body}.png", 80, 64, paper)

    # All three naming layers exist at once. Keep the captions empty: --sender
    # still requests the icon but no glyph rasterization affects the comparison.
    positions = "clickwaitmarker.x,45\nsstpmarker.x,32\n"
    stems = ("arrow.filename,{0}scroll\nmarker.filename,{0}dot\nclickwaitmarker.filename,{0}pause\n"
             "onlinemarker.filename,{0}pulse\nsstpmarker.filename,{0}mail\n")
    desc.write_text(base + positions + stems.format("global"), encoding="ascii")
    (pack / "balloonk1s.txt").write_text(stems.format("local"), encoding="ascii")
    for color, arrow, marker, wait, online, sender in (
        (common, "globalscroll", "globaldot", "globalpause", "globalpulse", "globalmail"),
        (local, "localscroll", "localdot", "localpause", "localpulse", "localmail"),
        (kero, "arrowk", "markerk", "clickwaitk", "onlinek", "sstpk"),
        (third, "arrowp2def", "markerp2def", "clickwaitp2def", "onlinep2def", "sstpp2def"),
    ):
        for name in (arrow + "0", marker, wait, online + "1", sender + "_new"):
            _png(pack / f"{name}.png", 1, 1, color)
        _png(pack / f"{arrow}1.png", 1, 1, down)
        _png(pack / f"{online}0.png", 1, 1, frame0)
        _png(pack / f"{sender}.png", 1, 1, old)

    flags = ("--up", "--down", "--marker", "--wait", "--online", "1", "--sender", "")
    for scope, number, asset, color in (
        (1, 0, "balloonk0", kero),
        (2, 0, "balloonp2def0", third),
        (2, 1, "balloonk1", local),  # inherit the chosen body's sidecar
        (2, 3, "balloons3", third),  # but not its speaker's default parts
        (3, 0, "balloonk0", common),  # no p3def parts: never borrow kero's
    ):
        check(asset, flags, (60, 15, 1, 1, color), (60, 49, 1, 1, down), (14, 14, 1, 1, color),
              (45, 49, 1, 1, color), (20, 49, 1, 1, color), (32, 49, 1, 1, color),
              scope=scope, number=number)

    # Missing local parts go straight to the global stem, not p2def. A
    # local bare sender still outranks the global sender with the _new suffix.
    for name in ("localpause", "localpulse1", "localmail_new"):
        (pack / f"{name}.png").unlink()
    check("balloonk1", ("--wait", "--online", "1", "--sender", ""),
          (45, 49, 1, 1, common), (20, 49, 1, 1, common), (32, 49, 1, 1, old), scope=2, number=1)
    check("balloonk1", ("--online", "0"), (20, 49, 1, 1, frame0), scope=2, number=1)

    # Only the package chooses rotated defaults. A vertical-only sidecar
    # changes the marker's alignment at the origin but not the origin itself.
    for name, color in (("arrow0", common), ("arrow1", down), ("clickwait", kero),
                        ("online0", frame0), ("sstp_new", third), ("sstp", old)):
        _png(pack / f"{name}.png", 1, 1, color)
    desc.write_text(base + "vertical,1\n", encoding="ascii")
    arrows = ("--marker", "--up", "--down", "--online", "0")
    check("balloons0", arrows, (65, 14, 1, 1, old), (65, 44, 1, 1, common),
          (15, 44, 1, 1, down), (15, 20, 1, 1, frame0))
    check("balloons0", ("--wait", "--sender", ""), (15, 44, 1, 1, kero), (15, 20, 1, 1, third))
    desc.write_text(base, encoding="ascii")
    (pack / "balloons0s.txt").write_text("vertical,1\n", encoding="ascii")
    check("balloons0", arrows, (13, 14, 1, 1, old), (60, 15, 1, 1, common),
          (60, 49, 1, 1, down), (20, 49, 1, 1, frame0))

    # PNA cuts a hole and leaves a translucent pixel in otherwise solid RGB.
    # The sidecar cannot enable outside drawing or repaint the key color black.
    _png(pack / "balloons4.png", 80, 64, paper[:3])
    _png(pack / "balloons4.pna", 80, 64, b"\xff", (4, 4, 2, 1, b"\0"), (8, 4, 1, 1, b"\x80"))
    _png(pack / "online0.png", 3, 1, local)
    _png(pack / "arrow0.png", 4, 2, old, (2, 0, 2, 2, common))
    _png(pack / "arrow1.png", 2, 3, old, (0, 1, 2, 2, down))
    config = (base + "onlinemarker.x,4\nonlinemarker.y,4\n"
              "arrow0.x,--2\narrow0.y,-3\narrow1.x,-3\narrow1.y,--1\n")
    desc.write_text(config, encoding="ascii")
    (pack / "balloons4s.txt").write_text(
        "overlay_outside_balloon,1\npaint_transparent_region_black,1\nuse_self_alpha,0\n", encoding="ascii")
    translucent = (8, 4, 1, 1, paper[:3] + b"\x80")
    # A double minus clips the leading source pixels; a single minus counts
    # from the far edge, independently for each axis.
    check("balloons4", ("--up", "--down", "--online", "0"), translucent, (4, 4, 2, 1, bytes(4)),
          (6, 4, 1, 1, local), (0, 61, 2, 2, common), (77, 0, 2, 2, down), number=4)
    desc.write_text(config + "overlay_outside_balloon,1\n", encoding="ascii")
    check("balloons4", ("--online", "0"), translucent, (4, 4, 3, 1, local), number=4)

    # Textarea falls back to body 0 for the requested speaker, not c0. A
    # dedicated c5 uses 8px insets instead of the single-line box geometry.
    desc.write_text(base + "use_input_alpha,1\ncommunicatebox.x,20\ncommunicatebox.y,16\ncommunicatebox.width,32\n"
                    "communicatebox.height,20\ncommunicatebox.background.color.r,255\n"
                    "communicatebox.background.color.g,64\ncommunicatebox.background.color.b,64\n",
                    encoding="ascii")
    _png(pack / "balloonc0.png", 80, 64, paper)
    for scope, asset, width in ((2, "balloonp2def0", 96), (3, "balloonk0", 88)):
        _png(pack / f"{asset}.png", width, 64, paper)
        _render(exe, pack, "--scope", str(scope), "--input", "-o", root / "fallback.png",
                number=5, expect=(f"asset={asset}.png", f"size={width}x64"))
    _png(pack / "balloonc5.png", 80, 64, paper[:3])
    _png(pack / "balloonc5.pna", 80, 64, b"\xff", (8, 4, 1, 1, b"\x80"))
    check("balloonc5", ("--input",), translucent, (8, 8, 64, 48, common), scope=2, number=5)
    (pack / "balloonc5s.txt").write_text(
        "communicatebox.x,10\ncommunicatebox.width,50\nuse_input_alpha,0\n", encoding="ascii")
    check("balloonc5", ("--input",), translucent, (10, 8, 50, 48, common), scope=2, number=5)


def exercise(exe, root):
    from fetch_examples import example

    water = example("watersurface")
    staysee = example("staysee")
    tooth = example("tooth")
    rain = example("rain")
    shell = example("kitsune") / "shell/master"

    def render(*flags, pack=water, **options):
        return _render(exe, pack, *flags, **options)

    def changed(reference, *flags, **options):
        out = render(*flags, "--compare", reference, status=2, **options)
        # A size mismatch alone also exits 2. Require actual changed pixels.
        if not re.search(r"\bdifferent=[1-9]\d*\b", out):
            raise AssertionError(f"{flags}: expected a visible change from {reference}: {out}")
        return out

    # Preserve Staysee's real fractional alpha; key out Watersurface's green corners.
    render("--compare", staysee / "balloons0.png", pack=staysee, expect=("different=0",))
    empty = root / "empty.png"
    changed(water / "balloons0.png", "-o", empty,
            expect=("asset=balloons0.png", "first=0,0", "max_delta=255"))
    render("--scope", "2", "-o", root / "third.png", expect=("asset=balloonp2def0.png",))

    # Partner sidecar turns the green body font red. Compare identical artwork
    # without that file, then verify a missing third speaker inherits both.
    partner = root / "partner.png"
    body = ("--text", "\n\nPartner")
    render(*body, "--scope", "1", "-o", partner, pack=tooth, expect=("asset=balloonk0.png",))
    render(*body, "--scope", "2", "--compare", partner, pack=tooth,
           expect=("asset=balloonk0.png", "different=0"))
    plain = root / "plain"
    plain.mkdir()
    for name in ("descript.txt", "balloonk0.png"):
        shutil.copyfile(tooth / name, plain / name)
    changed(partner, *body, "--scope", "1", pack=plain)

    text = "雪とé"
    source = root / "message.txt"
    source.write_bytes(text.encode())
    ink = root / "ink.png"
    changed(empty, "--text", text, "-o", ink, expect=("lines=1", "visible=1"))
    render("--text-file", source, "--compare", ink, expect=("different=0",))
    render("--text-file", "-", "--compare", ink, data=text.encode(), expect=("different=0",))
    for flags in (("--disabled",), ("--marker",), ("--font-height", "24")):
        changed(ink, "--text", text, *flags)
    for flags in (("--up",), ("--down",), ("--wait",), ("--online", "1"),
                  ("--sender", "Alice"), ("--number", "42")):
        changed(empty, *flags)

    box = root / "input.png"
    render("--input", "-o", box, expect=("asset=balloonc0.png", "size=400x44"))
    typed = root / "typed.png"
    changed(box, "--input", "--text", text, "-o", typed)
    changed(typed, "--input", "--text", text, "--placeholder")

    labels = ("--choice", "Yes", "--anchor", "Help", "--visited", "FAQ", "--choice", "No")
    menu = root / "menu.png"
    render(*labels, "-o", menu, pack=rain, expect=("lines=4", "visible=4"))
    # Selection indexes include anchors and visited links, in argument order.
    tops = []
    for index in ("0", "1", "3"):
        diff = changed(menu, *labels, "--select", index, pack=rain)
        tops.append(int(re.search(r"\bfirst=\d+,(\d+)", diff).group(1)))
    if not tops[0] < tops[1] < tops[2]:
        raise AssertionError(f"Selection did not move down the menu: {tops}")

    # Leave one pixel after Watersurface's explicit (17,19) origin, without
    # triggering SSP's short-span margin rule. Neither ink nor pen may leak.
    clip = root / "clip"
    clip.mkdir()
    for name in ("descript.txt", "balloons0.png"):
        shutil.copyfile(water / name, clip / name)
    (clip / "balloons0s.txt").write_text(
        "validrect.left,0\nvalidrect.top,0\nvalidrect.right,18\nvalidrect.bottom,20\n", encoding="ascii")
    changed(empty, "--choice", "W", "--select", "0", pack=clip,
            expect=("different=1", "first=17,19"))

    page = root / "page.png"
    rows = ("--text", "\n".join(map(str, range(40))))
    render(*rows, "--scroll", "0", "-o", page, expect=("lines=40", "first=0"))
    changed(page, *rows, "--scroll", "1", expect=("lines=40", "first=1"))

    # Surface 1 changes Kitsune's expression, not the extent of the scene.
    scene = root / "scene.png"
    render("--shell", shell, "--surface", "0", "-o", scene)
    with scene.open("rb") as png:
        width, height = struct.unpack_from(">II", png.read(24), 16)
    if width <= 335 or height < 448:
        raise AssertionError(f"Combined Balloon and Shell cropped to {width}x{height}")
    changed(scene, "--shell", shell, "--surface", "1")
    changed(scene, "--shell", shell, "--surface", "0", "--text", text)
    render("--input", "--shell", shell, "-o", root / "textarea.png", number=5,
           expect=("asset=balloons0.png", "origin=-335,0"))

    # A caption is clipped to its visible edge, not shaped into a giant bitmap.
    changed(empty, "--sender", "W" * 8192)
    changed(empty, "--number", "8" * 8192)
    vertical = root / "vertical"
    vertical.mkdir()
    shutil.copyfile(water / "balloons0.png", vertical / "balloons0.png")
    config = "vertical,1\norigin.x,301\norigin.y,22\nvalidrect.bottom,-30\nfont.height,16\n"
    desc = vertical / "descript.txt"
    desc.write_text(config, encoding="ascii")
    column = root / "column.png"
    render("--text", "abc", "-o", column, pack=vertical, expect=("lines=1",))
    desc.write_text(config + "font.underline,1\n", encoding="ascii")
    changed(column, "--text", "abc", pack=vertical, expect=("first=300,22",))

    render(status=1)  # no output destination
    invalid = root / "invalid.png"
    for flags in (("--choice", "Only", "--select", "1"), ("--surface", "1"),
                  ("--pressed", "ok"), ("--placeholder",), ("--font-height", "0"),
                  ("--text", "one", "--text-file", source)):
        render(*flags, "-o", invalid, status=1)
    render("--input", "-o", invalid, number=6, status=1)
    render("--text-file", "-", "-o", invalid, data=b"\xff", status=1)
    render("--text-file", "-", "--choice", "x", "-o", invalid, data=b"a" * 65536, status=1)
    if invalid.exists():
        raise AssertionError("Invalid Balloon command wrote a PNG")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("yassp", type=Path)
    parser.add_argument("--generated-only", action="store_true", help="offline: skip pinned example downloads")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="yassp-balloon-") as directory:
        exe = args.yassp.resolve(strict=True)
        generated(exe, Path(directory))
        unmarked_pack(exe, Path(directory))
        print("Balloon CLI: generated artwork, scope fallbacks, geometry and alpha passed")
        if not args.generated_only:
            exercise(exe, Path(directory))
            print("Balloon CLI: CC0 artwork, text, controls, scrolling and Shell composition passed")
