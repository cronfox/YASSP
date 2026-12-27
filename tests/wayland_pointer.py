"""Absolute clicks and drags for the private, single-seat headless labwc tests."""

from contextlib import contextmanager
from itertools import count
import os
import socket
from struct import pack, unpack, unpack_from
import time


_MANAGER = b"zwlr_virtual_pointer_manager_v1\0"
_BUTTONS = {"left": 0x110, "right": 0x111}  # Linux input event codes


@contextmanager
def pointer():
    """Open before launching clients so the seat advertises a pointer throughout."""
    display = os.environ.get("WAYLAND_DISPLAY")
    if os.environ.get("YASSP_TEST_DISPLAY") != "1" or not display or "DISPLAY" in os.environ:
        raise RuntimeError("require YASSP_TEST_DISPLAY=1, WAYLAND_DISPLAY set and DISPLAY unset")
    if not os.path.isabs(display):
        display = os.path.join(os.environ["XDG_RUNTIME_DIR"], display)

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock, sock.makefile("rb") as events:
        sock.settimeout(5)
        sock.connect(display)
        ids = count(2)  # Object 1 is wl_display. Allocate fresh IDs even for sync callbacks.

        def request(target, opcode, payload=b""):
            # Wayland's native-endian header packs the size and opcode into one word.
            sock.sendall(pack("II", target, (8 + len(payload)) << 16 | opcode) + payload)

        def roundtrip():
            callback = next(ids)
            request(1, 0, pack("I", callback))  # wl_display.sync
            name = None
            while True:
                header = events.read(8)
                if len(header) != 8:
                    raise RuntimeError("Wayland display closed before sync")
                target, word = unpack("II", header)
                opcode = word & 0xffff
                payload = events.read((word >> 16) - 8)
                if target == callback:  # wl_callback.done
                    return name
                if target == 1 and opcode == 0:  # wl_display.error
                    raise RuntimeError(f"Wayland protocol error: {payload[12:].rstrip(bytes(1))!r}")
                if target == registry and opcode == 0:  # wl_registry.global
                    global_id, size = unpack_from("II", payload)
                    if payload[8:8 + size] == _MANAGER:
                        name = global_id

        registry = next(ids)
        request(1, 1, pack("I", registry))  # wl_display.get_registry
        name = roundtrip()
        if name is None:
            raise RuntimeError("test compositor lacks zwlr_virtual_pointer_manager_v1")
        manager, device = next(ids), next(ids)
        # wl_registry.bind: the string length includes NUL but not word padding.
        request(registry, 0, pack("II", name, len(_MANAGER)) + _MANAGER
                + b"\0" * (-len(_MANAGER) % 4) + pack("II", 1, manager))
        request(manager, 0, pack("II", 0, device))  # create_virtual_pointer, default seat
        roundtrip()

        def frame(opcode, *args):
            timestamp = (time.monotonic_ns() // 1_000_000) & 0xffffffff
            request(device, opcode, pack(f"I{len(args)}I", timestamp, *args))
            request(device, 4)  # zwlr_virtual_pointer_v1.frame
            roundtrip()

        def click(x, y, width, height, button="left", *, drag=None):
            def move(x, y):
                if not (0 <= x < width and 0 <= y < height):
                    raise ValueError("motion outside test desktop")
                # Aim at the pixel centre, not a boundary subject to rounding.
                frame(1, 2 * x + 1, 2 * y + 1, 2 * width, 2 * height)  # motion_absolute

            code = _BUTTONS[button]
            move(x, y)
            frame(2, code, 1)  # button pressed
            try:
                if drag:
                    drag(move)
            finally:
                frame(2, code, 0)  # button released

        yield click
