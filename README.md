# YASSP

**v0.1.0 试用版** · [使用指南](docs/usage.md) · [Balloon 渲染](docs/balloon.md) · [与 SSP 的功能对照及验证范围](docs/compatibility.md)

本版用于验证立绘、气球、协议和引擎互操作，不要求覆盖 SSP 全部功能。
后续 Baseware 的核心功能范围待试用反馈后确定。

Yet Another SakuraScript Player — a Zig implementation of Ukagaka baseware,
targeting [SSP](https://ssp.shillest.net/) compatibility. This is not a full
SSP replacement yet. It renders Shells, selected SERIKO frames and static
Balloons, inspects protocol messages, and hosts SHIORI/3 engines.
**SakuraScript is parsed, not executed.** Balloon text is provided directly;
there is no dialogue player, NAR installer or network updater.

## Build and view a Shell

Use Zig 0.17.1. From the checkout:

```sh
zig build
python3 tests/fetch_examples.py
zig-out/bin/yassp preview zig-out/examples/kitsune/shell/master 0
zig-out/bin/yassp render zig-out/examples/kitsune/shell/master 0 --frame 0:0 --unbind 100 -o blink.png
zig-out/bin/yassp render zig-out/examples/bluebird/shell/master 0 -o bluebird.png
zig-out/bin/yassp balloon zig-out/examples/watersurface 0 --text 'Hello!' --shell zig-out/examples/kitsune/shell/master -o scene.png
```

The normal build and unit tests need no sample downloads. The optional
Python 3.9+ helper and smoke tests fetch a pinned GitHub archive per pack
on first use, extract only allowlisted resources and verify each file against
the [Shell](tests/examples.json) or [Balloon](tests/balloons.json) SHA-256 list. Try
Kitsune `1` for another expression or `10` for the rabbit. Drag the figure, use `+`,
`-` or the wheel to zoom, `0` to reset and Escape to exit. On Linux only
`preview` needs SDL 3 at runtime and the selected X11 or Wayland libraries.
Set `SDL_VIDEO_DRIVER=x11` or `SDL_VIDEO_DRIVER=wayland` to select a driver.
Windows uses a native layered window.
Linux Balloon text requires PangoCairo and installed fonts; Windows uses GDI.
`balloon DIR ID --preview` displays the same static image as PNG export.
See the [Balloon guide](docs/balloon.md) for choices, input boxes, markers,
scrolling, actor-specific artwork and placement beside a Shell.

`render SHELL_DIR ID` reads unpacked PNG/PNA, `descript.txt` and sorted
`surfaces*.txt`. Select `--scope N` (default 0) for costume defaults,
`--bind ID` or `--unbind ID` to override them, and `--frame ANIMATION:PATTERN`
to set a frame. Repeat to select multiple tracks. `--base` skips automatic
startup poses and costume defaults. Snapshots do not run a real-time clock,
random triggers or scripts. APNG and other animated image formats
are not decoded. `--compare reference.png` reports dimensions, origin,
different pixels, maximum channel error and the first difference. Exit 0
means equality (ignoring RGB only where both alphas are zero), 2 means a
mismatch, 1 means a command error. Without `-o`, comparison writes no PNG.

## Scripts and protocols

```sh
printf '%s' '\0\s[0]Hello\![raise,OnTest,"a,b",,42]\e' | zig-out/bin/yassp parse-script
printf 'GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n' | zig-out/bin/yassp parse-message
```

The `parse-*` commands accept a file or stdin (`-`) and print JSON.
`parse-script` retains source ranges, text, variables, extensions and
arguments; it does not validate whether a referenced resource exists.
`parse-message` handles SHIORI/2.x and 3.0, SSTP/1.x, SAORI/1.0, PLUGIN/2.0 and
HEADLINE/2.0. Headers retain order, empty fields and duplicates. Bytes that
are not UTF-8 appear as `{"hex":"..."}`. `parse-fmo`, `parse-link` and
`parse-updates` inspect Windows FMO snapshots, `x-ukagaka-link:` URLs and
`updates2.dau`/`updates.txt` respectively without performing their actions.

## Trusted Ghosts and modules

**Process isolation is not a permission sandbox.** Starting a Ghost or a
module runs its code with your user permissions. Use trusted inputs and
a separate working copy when testing engines that write saves.

```sh
yassp boot path/to/ghost
yassp request path/to/ghost shiori-request.txt
yassp snapshot path/to/ghost 0 -o initial.png
yassp run --port 9801 path/to/ghost another/ghost
yassp send 9801 request.sstp
yassp module headline path/to/module request.headline
```

The controller starts a child per Ghost. Its rendering and SHIORI threads
are separate. A DLL or native shared library runs in a separate Wrapper,
including same-bitness modules. The main executable provides all three
roles. Windows AMD64 and ARM64 builds also install
`yassp-wrapper-i386.exe` beside it for existing x86 DLLs. An i386 execution
environment and the engine's own dependencies are still required.

Point `boot`, `request`, `snapshot` or `run` at the directory containing
`ghost/master/descript.txt` and `shell/master/`. `boot` prints the raw
`OnBoot` reply for each Ghost and shuts down. `request` sends an additional
raw, CRLF-terminated message. `module` calls an isolated `shiori`, `saori`,
`plugin` or `headline` library directly through its Wrapper.

On Linux, `zig build wine` installs the native host and the Windows i386
helper. For an x86 DLL only the helper runs under `wine` from `PATH`. Use
a dedicated `WINEPREFIX` with a `Z:` mapping to `/`. Native shared objects
do not need Wine. A native build without `wine` does not install the helper.
When resolving a Ghost's SHIORI, YASSP inspects the actual file named in
`descript.txt`, not just its extension. A recognized Windows YAYA, Satori
or KAWARI version resource allows a matching native library in the same
directory (`libaya5.so`, `libsatori.so` or `libshiori.so`, respectively).
`module` with an explicit file calls that file, without substitution.

`run` serves loopback Socket SSTP and SSTP over HTTP (`POST /api/sstp/v1`).
On Windows, use `run --direct GHOST...` instead for DirectSSTP with FMO and
`direct NAME_OR_HWND FILE` to send. `--limit N` ends after N TCP connections
or Direct requests. Linux DirectSSTP is deliberately not implemented.
External requests do not acquire local privileges by supplying a header.
Not every SSP command or service is available; scripts never run as commands.

### Direct STDIO engines

The standalone Zig module `shiori_transport` exposes `Client.spawn`,
`request`, `shutdown` and `close`. It does not import the GUI, host or DLL
Wrapper. Linux builds link libc for child process management.
`yassp stdio MODE REQUEST_FILE PROGRAM [ARG]...` runs one exchange;
use `-` for the request on stdin. The executable's directory is its working
directory. No command shell is involved.

For Ghosts, use `shiori,<program>` in `ghost/master/descript.txt` with the
YASSP setting `shiori.transport,shiolink` or `shiori.transport,shiori-exe`.
The Ghost connects directly to the process. Legacy `SHIOLINK.dll` entries
with a matching INI can also select the executable. [SHIOLINK](https://narazaka.github.io/shiolink-ruby/Shiolink.html)
synchronizes with an echoed `*S:` token; [SHIORI-EXE](https://emily.shillest.net/specwiki/?SSP/%E4%BB%95%E6%A7%98%E5%A6%84%E6%83%B3%E3%83%A1%E3%83%A2/SHIORI-EXE)
uses the experimental `function:byte-count` format. Both carry raw
[SHIORI/2.x](https://usada.sakura.vg/contents/shiori.html) or 3.0 records,
not private YASSP IPC. Lifecycle and SSTP-generated events remain 3.0.
No protocol downgrade is inferred, and no draft 3.999/4 transport is assumed.

## Verification

```sh
zig build test fuzz-test
zig build fuzz -- 10000 12345
zig build fuzz-test --fuzz=1000
zig build install fixtures
python3 tests/host_smoke.py zig-out/bin/yassp zig-out/fixtures/libfixture.so
python3 tests/stdio_smoke.py zig-out/bin/yassp
python3 tests/balloon_smoke.py zig-out/bin/yassp
zig build wine
python3 tests/engine_smoke.py zig-out/bin/yassp
python3 tests/ssp_compare.py zig-out/bin/yassp /path/to/ssp.exe
```

Windows engine tests pair YAYA, Satori, Aosora, Minato, Pasta and KAWARI
with original dictionaries and Kitsune. Minato's official template is also
tested separately; ordinary third-party Ghosts stay out of public CI.
Linux CI builds YAYA, Satori and KAWARI from pinned sources. To test one locally:

```sh
python3 tests/engine_smoke.py zig-out/bin/yassp --engine yaya --native /path/to/libaya5.so --with-dll
```

`--with-dll` also checks that a renamed official DLL in the descriptor
selects its native peer without Wine. Omit the flag for a native-only test.
`ssp_compare.py` uses your own SSP installation (2.9.05 or newer) and
[offline dumps](https://ukatech.shillest.net/ukadoc-ssp/option.html);
on Linux it needs Wine. To repeat the optional community comparisons,
supply `--matrix ROOT` with local test packages laid out according to
[the pinned source list](tests/shell_matrix.json): each `ROOT/<folder>`
needs `shell/master/` and a minimal `ghost/master/descript.txt`. No DLL
is needed. The script does not download these resources or invoke their
Ghosts. Follow each author's terms; match the frame, default dress and
runonce state before interpreting differences.

[CI](.github/workflows/ci.yml) separates build, unit, input fuzz, engine
and GUI checks. Cross-compilation is not desktop verification.

| Desktop | GUI smoke and input testing | Additional desktop checks |
| --- | --- | --- |
| Linux / Wayland | Native SDL Wayland, headless labwc | Input region, compositor drag, focus, fractional scaling and multi-output moves |
| Linux / X11 | SDL X11 on Xvfb | Shape input, alpha with compositor, drag, focus and mixed DPI |
| Windows | Win32 layered window; Wine is a separate environment | Per-monitor DPI, transparent holes, drag, focus and z-order |
| macOS | Not implemented | Native window and input behavior require independent validation |

XWayland is an X11 path, not evidence of native Wayland support. Run
`tests/gui_smoke.py` and `tests/pointer_smoke.py` **only on a disposable
desktop**. They inject keys and clicks and take screenshots. A real window
behind preview must receive clicks in a transparent hole, but not through
the opaque body, both before and after zoom. See CI for setup.

## Shell credits

Example art and configuration are fetched on demand into `zig-out/examples/`,
not shipped with YASSP or relicensed under its BSD license. The enclosing
Ghost descriptors are local metadata for SSP's offline exporter. No upstream
Ghost program or dictionary is included.

- `kitsune`: **狐風味**, from the
  [Satolist2 template](https://github.com/kanadelab/Satolist2/tree/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master).
  The [original notice](https://github.com/kanadelab/Satolist2/blob/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master/readme.txt) permits unrestricted use.
- `bluebird`: **鳥籠頭と青い鳥** by
  [月波 清火 (tukinami seika)](https://github.com/tukinami),
  [source](https://github.com/tukinami/cage_head_with_blue_bird/tree/4ba2d51c9c47bbd2fbde14b0bd9d951a231648e1/cage_head_with_blue_bird),
  [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
  The standard edition's PNGs, Shell definitions and notice are unmodified;
  distribution and authoring files are omitted.

## Developer reference

[`.mcp.json`](.mcp.json) configures the [UKADOC documentation search
server](https://ukatech.shillest.net/ukadoc-ssp/other.html) over Streamable HTTP
for compatible development tools. It is not SSP's local control API and
is not used by the YASSP runtime.

Specification references: [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/),
[SSP Help](https://ukatech.shillest.net/ukadoc-ssp/) (CC BY 4.0). Third-party
engines retain their respective licenses.
