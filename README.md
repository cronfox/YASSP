# YASSP

**[下载 YASSP v0.4.1](https://github.com/cronfox/YASSP/releases/tag/v0.4.1)** · [更新日志](CHANGELOGS.MD) · [使用指南](docs/usage.md) · [Balloon 渲染](docs/balloon.md) · [功能对照](docs/compatibility.md) · [SHIORI/3.0 协议](docs/shiori3.md) · [SHIORI 事件与核心交集](docs/shiori-events.md)

常驻模式会向 SHIORI 查询资源，并把 SakuraScript 产生的事件送回同一引擎。要确认某项是可执行、部分支持，还是只有语法识别，请查 [2025 年 SSP 逐项对照](docs/ssp-2025.md)。下载包的安装与配置请看 [v0.4.1 使用指南](https://github.com/cronfox/YASSP/blob/v0.4.1/docs/usage.md)。
[Taromati2 互操作性验收](docs/taromati2.md)单独说明，不能由通用协议支持情况推断。

Yet Another SakuraScript Player — a Zig implementation of Ukagaka baseware,
targeting [SSP](https://ssp.shillest.net/) compatibility. This is not a full
SSP replacement. The resident desktop plays SakuraScript from SHIORI,
updates Shells and Balloons, and routes timers, keyboard, clicks, choices
and script-raised events back to the same engine. The inspection and
single-frame commands remain separate. The current source also supports
manual package updates and NAR creation in [Explorer](docs/usage.md#管理器).

## Start the desktop

On Linux (x86-64 or ARM64), the **AppImage** includes GTK 3.24, PangoCairo
and their desktop libraries. It uses your system fonts. **Wine is not
included**: install it separately to use Windows x86 SHIORI DLLs with
the bundled YASSP wrapper.

```sh
image="./YASSP-v0.4.1-linux-$(uname -m).AppImage"
chmod +x "$image"
"$image"                    # without FUSE: "$image" --appimage-extract-and-run
```

For `.tar.gz` and `.zip` downloads, extract the entire archive. Keep the
desktop bridge, `i18n/` and the Linux [Karikeiyaku](docs/karikeiyaku.md)
`data/` directory beside the executable. The Linux tarball uses the system's
GTK 3.24 and PangoCairo. Both Linux formats target glibc 2.35 or newer
and link wxGTK statically into `libyassp-wx.so`.
Windows archives include wxMSW DLLs and require the matching
[Visual C++ v14 runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist).

Linux distribution packages and normal source builds dynamically link the
system wxGTK, even in Release mode. Only `-Dwx-static=true` prepares the
pinned wxWidgets checkout and its three required submodules automatically.
See [Linux release builds](docs/usage.md#linux-预编译包).

For the current source tree, install Zig 0.17.1, CMake 3.18+, a C++17
compiler and [wxWidgets](docs/usage.md#wxwidgets-桌面依赖). On Arch Linux
the UI package is `wxwidgets-gtk3`; on Ubuntu use `libwxgtk3.2-dev`,
`libgtk-3-dev` and `pkg-config`. On Windows use a matching wxMSW 3.4 SDK.
Then initialize submodules, install a trusted local NAR and launch:

```sh
git submodule update --init --recursive -- vendor
zig build
zig-out/bin/yassp --install /path/to/ghost.nar
zig-out/bin/yassp
```

Alternatively, place an unpacked Ghost at `ghost/<name>/` in the data directory.
The package contains `ghost/master/descript.txt`, its engine and dictionary,
and `shell/master/`. Balloon packs go in `balloon/<name>/`. Double-click
`yassp` or `yassp.exe` **without arguments**. The last successfully started
installed Ghost is preferred. A second launch activates the existing instance.

Open **Functions → Explorer** or press `Ctrl+E` on a character. Start with
`yassp --explorer` to choose Ghosts before any run, or enable the startup
picker under **General**. With no installed Ghosts, use the picker to
install a local NAR. `--profile /absolute/path` selects a specific data
directory for this launch. Without it, the search order is:

| Priority | Data directory |
| --- | --- |
| 1 | `YASSP_HOME` (an absolute directory, no extra suffix) |
| 2 | Directory containing the executable if it contains a `.portable` file |
| 3 | Linux: `$XDG_DATA_HOME/YASSP` or `~/.local/share/YASSP`; Windows: `%APPDATA%\YASSP`; macOS path convention: `~/Library/Application Support/YASSP` |

Drop a `.nar` or `.zip` on the character, use the right-click installer, or
pass the archive as a file argument. Installation alone does not execute
the new Ghost. `--install extra.nar --ghost NAME` targets an installed
Ghost for a Shell or supplement. See the [installation guide](docs/usage.md#安装-nar)
for package validation, backup and refresh behavior.

The working directory never selects installed code. Right-click for the
host menu unless the Ghost handles the click. Double-click for the Ghost's
own response. Ctrl+W closes this Ghost; Ctrl+Q closes all. Windows and
Linux have desktop backends; macOS does not.

In a running Ghost, each character has its own **Shell and Balloon windows**.
Drag a character to move the pair or the group linked by the Ghost. Drag the Balloon background to adjust
only that character's speech position. The adjustment survives redrawing and
hiding the Balloon; **Functions → Reset position** clears it. See
[window movement and Wayland support](docs/usage.md#独立窗口和移动).

Right-click the main character → **Options → Preferences**, or press `Ctrl+,`. The main
process owns one modeless window for the whole profile. Under **General**, use
the language dropdown or **Import language file…** (`Ctrl+O`), then Apply.
You can also control Ghost-defined menus and opt in to music or video/browser
metadata. Both playback options are off by default. `--media` and `--no-media`
override both for this launch. See [external `.lang` files](docs/usage.md#界面语言)
and [platform support and privacy](docs/usage.md#播放通知).

When available, the system tray can restore a minimized Ghost. The [runtime menu](docs/usage.md#运行中控制) can also start a temporary Ghost, adjust how it moves and select recent packages.

**Display** controls the default window layer and independent Shell and
Balloon scales. **Talk and Balloon** sets the character delay and timeouts
for future scripts. Apply updates running Ghosts without restarting a talk;
unrelated edits preserve a Ghost's own zoom and window-layer choices.

In **About**, click the YASSP version seven times without leaving the page
to reveal **Developer**. This saves only the visibility of that page in the
current profile. SHIORI tracing is a separate opt-in for this session; it
writes methods and event IDs to standard error, not to the profile.

```sh
zig build
zig-out/bin/yassp --ghost /path/to/ghost --balloon /path/to/balloon --trace
```

An installed library isn't required with an explicit Ghost path. No
Balloon pack is required for the built-in plain text fallback. Starting
a Ghost runs code with your user permissions, not inside a sandbox.

## Build and view a Shell

Use Zig 0.17.1 and initialize `vendor/` as above. Zig's package manager
imports [encoding](https://github.com/baskingspot/encoding) from `vendor/encoding`
for pure Zig character conversion. `zig build --fetch` caches its pinned `utf`
and `arch` dependencies for offline builds. License notices are installed under
`share/licenses/yassp/`. Only the public-domain
[LZMA decoder](https://www.7-zip.org/sdk.html) is compiled from `vendor/7zip`;
no external `7z` command is required. The optional UKADOC reference is separate:
`git submodule update --init docs/ref/ukadoc-spec`. From the checkout:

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
`-` or the wheel to zoom, `0` to reset and Escape to exit. On Linux both the
resident desktop and `preview` use [GTK 3.24](https://docs.gtk.org/gtk3/)
(bundled in the AppImage). Select a backend with `GDK_BACKEND=x11` or `GDK_BACKEND=wayland`.
Windows uses layered windows. Native Wayland uses `gtk-layer-shell` when
the runtime and compositor support on-demand keyboard focus; otherwise a
Balloon is a separate subsurface attached to its Shell.
All settings, menus, file pickers and
installation dialogs use wxWidgets. Ghosts can supply menu artwork and
package thumbnails. Keep `libyassp-wx.so` or `yassp-wx.dll` and its runtime libraries
with the desktop installation. For command-line or `--headless` use,
`zig build host` installs the same host without building the UI library.
Linux Balloon text requires PangoCairo and installed fonts; Windows uses GDI.
`balloon DIR ID --preview` displays the same static image as PNG export.
See the [Balloon guide](docs/balloon.md) for choices, input boxes, markers,
scrolling, actor-specific artwork and placement beside a Shell.

The desktop can use OpenGL 4.3 compute to scale each bitmap independently.
The window system composites the windows. `YASSP_RENDERER=cpu` forces the portable path;
`YASSP_RENDERER=gpu` requests GPU processing even for small frames.
`zig build test-gpu` explicitly checks driver output against the CPU renderer.
Static PNG exports do not depend on OpenGL. The [Shell Extension draft](draft/shell_extension.h)
is an opt-in provider interface only, unrelated to GPU support. No model
runtime, extension loader or extension tests are included in the standard build.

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

The [December 2025 reference](docs/ssp-2025.md) separates runtime support from
parsing. It covers SakuraScript, SHIORI events and resources, and the property
system.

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
yassp --headless --sstp-listen 9801 --ghost path/to/ghost another/ghost
yassp send 9801 request.sstp
yassp module headline path/to/module request.headline
```

The controller starts a child per Ghost. Its rendering and SHIORI threads
are separate. A DLL or native shared library runs in a separate Wrapper,
including same-bitness modules. The main executable provides all three
roles. Windows AMD64 and ARM64 builds also install
`yassp-wrapper-i386.exe` beside it for existing x86 DLLs. An i386 execution
environment and the engine's own dependencies are still required.

Point `boot`, `request`, `snapshot` or `--ghost` at the directory containing
`ghost/master/descript.txt` and `shell/master/`. `boot` prints the raw
`OnBoot` reply for each Ghost and shuts down. `request` sends an additional
raw, CRLF-terminated message. `module` calls an isolated `shiori`, `saori`,
`plugin` or `headline` library directly through its Wrapper.

On Linux, `zig build wine` installs the native host and the Windows i386
helper. For an x86 DLL only the helper runs under `wine` from `PATH`.
`yassp wine-prefixes` lists usable prefixes, including Bottles and Lutris.
An explicit `WINEPREFIX` overrides the saved per-Ghost choice, then the
profile default. The desktop remembers your selection for that Ghost unless
you choose to set the global default. Change it in **Ghost settings** or
**Preferences → General → Wine prefix**. With no saved choice or candidates,
Wine initializes `wineprefix/` inside the YASSP data directory. A `Z:`
mapping to `/` is required. See [Wine setup](docs/usage.md#linuxwine-前缀).
Native shared objects do not need Wine. A native build without `wine` does
not install the helper.
When resolving a Ghost's SHIORI, YASSP inspects the actual file named in
`descript.txt`, not just its extension. A recognized Windows YAYA, Satori
or KAWARI version resource allows a matching native library in the same
directory (`libaya5.so`, `libsatori.so` or `libshiori.so`, respectively).
`module` with an explicit file calls that file, without substitution.

The desktop serves loopback Socket SSTP and HTTP (`POST /api/sstp/v1`)
by default, plus DirectSSTP/FMO on Windows. `--sstp-listen none` disables
TCP. Linux [Ninix DirectSSTP](docs/usage.md#linuxninix-directsstp) is
opt-in: `--direct` uses the documented ninix-kagari layout; `--direct=ninixw`
uses the ninixw layout. Only one publisher can own `/ninix` at a time.
`direct TARGET FILE` sends by name, Windows HWND or Linux UUID. The Linux
client detects either layout. `--headless --direct` selects DirectSSTP
without TCP or windows. `--limit N` ends unattended sessions after N TCP
connections or Direct requests. External requests cannot acquire local
privileges by supplying a header. Script playback does not execute
arbitrary OS commands.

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
not private YASSP IPC. For legacy resident sessions set `shiori.version,2.2`
(or the appropriate 2.x version) explicitly in the Ghost descriptor. No
protocol downgrade is guessed, and no draft 3.999/4 transport is assumed.

## Verification

```sh
zig build test fuzz-test
zig build fuzz -- 10000 12345
zig build fuzz-test --fuzz=1000
zig build install fixtures
python3 tests/host_smoke.py zig-out/bin/yassp zig-out/fixtures/libfixture.so
python3 tests/stdio_smoke.py zig-out/bin/yassp
python3 tests/loop_smoke.py zig-out/bin/yassp
python3 tests/fetch_examples.py watersurface
python3 tests/nar_smoke.py zig-out/bin/yassp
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

Pushing a `vX.Y.Z` tag matching `.version` in `build.zig.zon` publishes a
GitHub Release after all CI checks pass. It contains the Linux and Windows
archives for x86_64 and aarch64 plus `SHA256SUMS`. Branch pushes, pull
requests and manual runs never publish a release.

| Desktop | GUI smoke and input testing | Additional desktop checks |
| --- | --- | --- |
| Linux / Wayland | GDK Wayland, headless labwc | Independent drag and follow, input regions, focus, fractional scaling and multi-output moves |
| Linux / X11 | GDK X11 on Xvfb | Shape input, alpha with compositor, drag, focus and mixed DPI |
| Windows | Win32 layered windows; Wine is a separate environment | Per-monitor DPI, transparent holes, drag, focus and z-order |
| macOS | Not implemented | Native window and input behavior require independent validation |

XWayland is an X11 path, not evidence of native Wayland support. Run
`tests/desktop_smoke.py`, `tests/gui_smoke.py` and `tests/pointer_smoke.py` **only on a disposable
desktop**. They inject keys and clicks and take screenshots. A real window
behind preview must receive clicks in a transparent hole, but not through
the opaque body, both before and after zoom. The independent Linux input
witness, not YASSP, uses SDL 3. See CI for setup.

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

## Third-party licenses

Installed notices are in `share/licenses/yassp/` (`usr/share/licenses/yassp/`
inside the AppImage, including its runtime and Ubuntu package notices). The package includes
`encoding`, `arch` and `utf` (MIT) and the WHATWG Encoding data
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), BSD 3-Clause
for portions incorporated into source code). The ZIP-LZMA decoder comes
from the public-domain [7-Zip LZMA SDK](https://www.7-zip.org/sdk.html).
The desktop uses [wxWidgets under the wxWindows Library Licence](https://wxwidgets.org/about/licence/).
The Linux prebuilt bridge also includes PCRE2, NanoSVG and JPEG support:
this software is based in part on the work of the Independent JPEG Group.
YASSP itself is distributed under the [BSD 3-Clause License](LICENSE).

## Developer reference

[`.mcp.json`](.mcp.json) configures the [UKADOC documentation search
server](https://ukatech.shillest.net/ukadoc-ssp/other.html) over Streamable HTTP
for compatible development tools. It is not SSP's local control API and
is not used by the YASSP runtime.

Specification references: [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/),
[SSP Help](https://ukatech.shillest.net/ukadoc-ssp/) (CC BY 4.0). Third-party
engines retain their respective licenses.
