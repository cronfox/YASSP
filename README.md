# ![YASSP — Yet Another SakuraScript Player](docs/yassp.png)

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="https://github.com/cronfox/YASSP/releases/latest"><strong>Download</strong></a> ·
  <a href="#documentation">Docs</a> ·
  <a href="CHANGELOGS.MD">Changelog</a>
</p>

**YASSP** is modern, high-performance Ukagaka (「何か」「伺か」) baseware designed to be as compatible with [SSP](https://ssp.shillest.net/) as possible.

Written in Zig, YASSP runs natively on **Linux and Windows**. See the [SSP compatibility guide](docs/compatibility.md) for supported features and known limitations.

## Quick start

[Download the latest release](https://github.com/cronfox/YASSP/releases/latest) for your CPU: **x86-64** (`x86_64`) or **ARM64** (`aarch64`). The release includes `SHA256SUMS` for checking your download.

| Package | How to start |
| --- | --- |
| **Linux** AppImage | Mark the file as executable and open it. GTK and PangoCairo are included. |
| **Linux** `.tar.gz` | Extract the entire archive and run `./yassp`. Requires system GTK 3.24 and PangoCairo. |
| **Windows** `.zip` | Extract the entire archive and open `yassp.exe`. Install the matching [Visual C++ v14 runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist) if needed. |

Both [Linux packages](docs/usage.md#linux-预编译包) require glibc 2.35 or newer and support X11 and Wayland. Without FUSE, launch the AppImage with `--appimage-extract-and-run`.

**Do I need Wine?** Only if you run a 32-bit Windows engine (SHIORI DLL) on Linux. Install [Wine with x86 support](docs/usage.md#linuxwine-前缀) separately. The DLL wrapper runs under Wine; the desktop itself stays native.

### Run your first Ghost

YASSP doesn't include any character packages (Ghosts). Download a `.nar` file from an author you trust. **Ghosts and plugins run code with your user permissions.** Separate processes do not sandbox them.

1. Start YASSP. If no Ghosts are installed, **Explorer** opens automatically.
2. Drop the `.nar` into Explorer or choose **File → Install package…**. Installing a Ghost doesn't start it.
3. Select the Ghost and click **Run**. If you don't have a Balloon pack, YASSP uses a built-in text balloon.

Try double-clicking the character. Many Ghosts respond with a menu of conversation topics. With the character focused, press `Ctrl+E` for Explorer, `Ctrl+,` for Preferences or `Ctrl+Q` to quit all Ghosts.

## Build from source

You'll need **Zig 0.17.1**, CMake 3.18+, a C++17 compiler and the [wxWidgets development files](docs/usage.md#本机构建) (wxGTK 3.2+ on Linux or wxMSW 3.4 on Windows). From the root of a Git checkout:

```sh
git submodule update --init --recursive -- vendor/7zip vendor/encoding
zig build
```

Run `yassp` or `yassp.exe` from `zig-out/bin/`. On Linux, use `zig build wine` instead of `zig build` to include the Windows x86 wrapper. For command-line tools and `--headless` without wxWidgets or CMake, use `zig build host -p zig-out/host`.

### Render the character and balloon from the banner

This Linux example needs Python 3.9+, PangoCairo and a font covering Chinese and Japanese. It fetches only the example artwork and configuration, then writes `zig-out/hello.png` without running a Ghost or opening a window.

```sh
python3 tests/fetch_examples.py kitsune
python3 tests/fetch_examples.py staysee
./zig-out/bin/yassp balloon zig-out/examples/staysee 0 \
  --shell zig-out/examples/kitsune/shell/master \
  --text 'こんにちは、世界！' --choice 'Hello, world!' --choice '你好，世界！' \
  --select 0 --font 'Noto Sans CJK JP' --font-height 28 -o zig-out/hello.png
```

<details>
<summary>Tests and diagnostics</summary>

`zig build test fuzz-test` runs the unit tests and fuzz corpus without downloading example packs. On Linux, the event loop test fetches `kitsune` and `watersurface` if not cached. The balloon test below runs offline.

```sh
python3 tests/loop_smoke.py zig-out/bin/yassp
python3 tests/balloon_smoke.py zig-out/bin/yassp --generated-only
```

See the [CI workflow](.github/workflows/ci.yml) for engine and desktop checks. Run [GUI and input tests](docs/compatibility.md#桌面预览和验证范围) only on a disposable desktop: they inject keystrokes and clicks and capture screenshots.

</details>

## Documentation

The detailed guides are in Simplified Chinese.

| I want to… | Start here |
| --- | --- |
| Set up my desktop | [User guide](docs/usage.md) · [Profiles](docs/usage.md#准备桌面角色) · [Window placement and Wayland](docs/usage.md#独立窗口和移动) · [Preferences](docs/usage.md#本体设置) |
| Manage Ghosts | [Install NARs](docs/usage.md#安装-nar) · [Explorer](docs/usage.md#管理器) · [Updates and packaging](docs/usage.md#更新和分发) · [Script permissions](docs/usage.md#ghost-脚本权限) |
| Work on artwork | [Preview and compare Shells](docs/usage.md#预览换装与比图) · [Render Balloons](docs/balloon.md) |
| Check compatibility | [SSP feature matrix](docs/compatibility.md) · [SSP 2025 reference](docs/ssp-2025.md) · [Taromati2](docs/taromati2.md) · [Karikeiyaku Wine patches](docs/karikeiyaku.md) |
| Debug a Ghost | [Parse scripts and messages](docs/usage.md#只解析不启动引擎) · [SHIORI/3.0](docs/shiori3.md) · [Event reference](docs/shiori-events.md) · [Engine diagnostics](docs/usage.md#用可信模块和-ghost-试发事件) |
| Connect another program | [Socket SSTP and HTTP](docs/usage.md#socket-sstp-与-http) · [Linux DirectSSTP](docs/usage.md#linuxninix-directsstp) · [Windows DirectSSTP](docs/usage.md#windowsdirectsstp-和-fmo) · [SHIOLINK and SHIORI-EXE](docs/usage.md#直接连接-shiolink--shiori-exe) |

**Found a compatibility problem?** [Check existing issues](https://github.com/cronfox/YASSP/issues) or [open a new one](https://github.com/cronfox/YASSP/issues/new). Include your YASSP version, OS, CPU architecture, Ghost and engine versions, steps to reproduce, and expected and actual results. On Linux, include X11 or Wayland and the Wine version if applicable. Please leave out private dictionaries and save files.

## Shell credits

The banner pairs **狐風味** with the **Staysee** balloon, rendered by YASSP. The [Shell](tests/examples.json) and [Balloon](tests/balloons.json) packs are downloaded on demand, not bundled with the application.

- `kitsune` — [狐風味 from the Satolist2 template](https://github.com/kanadelab/Satolist2/tree/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master). The [author's notice](https://github.com/kanadelab/Satolist2/blob/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master/readme.txt) permits unrestricted use.
- `staysee` — [Balloon for Staysee Syncfield](https://github.com/ponapalt/StayseeBalloon/tree/fe1b02f30d5e263cf30df800c32b2b525a52e3ad) by ponapalt (SSP BUGTRAQ), [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/).
- `bluebird` — [鳥籠頭と青い鳥](https://github.com/tukinami/cage_head_with_blue_bird/tree/4ba2d51c9c47bbd2fbde14b0bd9d951a231648e1/cage_head_with_blue_bird) by [月波 清火 (tukinami seika)](https://github.com/tukinami), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The example uses the original PNGs, Shell definitions and notice without modification.

## License

YASSP is distributed under the [BSD 3-Clause License](LICENSE). Third-party code and artwork retain their own licenses. Installed notices are in `share/licenses/yassp/` (`usr/share/licenses/yassp/` inside the AppImage).

<details>
<summary>Third-party acknowledgements</summary>

[encoding](https://github.com/baskingspot/encoding), `arch` and `utf` use the MIT license. WHATWG Encoding data is [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), with BSD 3-Clause terms for portions incorporated into source code. The LZMA decoder comes from the public-domain [7-Zip LZMA SDK](https://www.7-zip.org/sdk.html).

The desktop uses [wxWidgets](https://wxwidgets.org/about/licence/). Linux prebuilt packages also include PCRE2, NanoSVG and JPEG support. This software is based in part on the work of the Independent JPEG Group.

Specification references: [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/) and [SSP Help](https://ukatech.shillest.net/ukadoc-ssp/) (CC BY 4.0).

</details>
