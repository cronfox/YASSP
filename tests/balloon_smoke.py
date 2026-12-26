"""Exercise the headless Balloon CLI with pinned CC0 artwork, not font goldens."""

import argparse
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

from fetch_examples import example


def exercise(exe, root):
    water = example("watersurface")
    staysee = example("staysee")
    tooth = example("tooth")
    rain = example("rain")
    shell = example("kitsune") / "shell/master"

    def render(*flags, pack=water, number=0, data=b"", status=0, expect=()):
        cmd = [exe, "balloon", pack, str(number), *flags]
        result = subprocess.run(cmd, input=data, capture_output=True, timeout=30)
        out = result.stdout.decode("utf-8")
        if result.returncode != status or not set(expect).issubset(out.split()):
            raise AssertionError(f"{cmd}: expected exit {status} and {expect}, got {result}")
        return out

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

    # One-pixel viewport at Watersurface's explicit (17,19) origin. A selected
    # square fills it regardless of glyph metrics; neither ink nor pen may leak.
    clip = root / "clip"
    clip.mkdir()
    for name in ("descript.txt", "balloons0.png"):
        shutil.copyfile(water / name, clip / name)
    (clip / "balloons0s.txt").write_text("validrect.right,18\nvalidrect.bottom,20\n", encoding="ascii")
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
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="yassp-balloon-") as directory:
        exercise(args.yassp.resolve(strict=True), Path(directory))
    print("Balloon CLI: CC0 artwork, text, controls, scrolling and Shell composition passed")
