# ![YASSP — Yet Another SakuraScript Player](docs/yassp.png)

<p align="center">
  <a href="README.md">English</a> ·
  <a href="https://github.com/cronfox/YASSP/releases/latest"><strong>下载</strong></a> ·
  <a href="#文档">文档</a> ·
  <a href="CHANGELOGS.MD">更新日志</a>
</p>

**YASSP** 是一款尽可能去兼容 [SSP](https://ssp.shillest.net/) 的现代跨平台高性能「何か」「伺か」Baseware。

本体用 Zig 编写，原生支持 **Linux 和 Windows**。已支持的功能和已知限制见 [SSP 功能对照表](docs/compatibility.md)。

## 快速开始

在[最新发布页](https://github.com/cronfox/YASSP/releases/latest)选择与处理器匹配的版本：**x86-64**（`x86_64`）或 **ARM64**（`aarch64`）。同页的 `SHA256SUMS` 可用于校验下载的文件。

| 安装包 | 启动方式 |
| --- | --- |
| **Linux** AppImage | 在文件属性中允许作为程序执行，然后双击打开。已包含 GTK 和 PangoCairo。 |
| **Linux** `.tar.gz` | 完整解压后运行 `./yassp`。系统需安装 GTK 3.24 和 PangoCairo。 |
| **Windows** `.zip` | 完整解压后双击 `yassp.exe`。如缺少运行库，请安装对应架构的 [Visual C++ v14 运行库](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist)。 |

两种 [Linux 安装包](docs/usage.md#linux-预编译包)都需要 glibc 2.35 或更新版本，支持 X11 和 Wayland。没有 FUSE 时，启动 AppImage 可加上 `--appimage-extract-and-run` 参数。

**需要安装 Wine 吗？** 只有在 Linux 上运行 32 位 Windows 引擎（SHIORI DLL）时，才需要另装[支持 x86 的 Wine](docs/usage.md#linuxwine-前缀)。加载 DLL 的包装器通过 Wine 运行，桌面本体仍原生运行。

### 运行第一个 Ghost

YASSP 不附带角色包（Ghost）。请先从你信任的作者那里下载 `.nar` 文件。**Ghost 和插件会以你的用户权限执行代码。** 独立进程不是权限沙箱。

1. 启动 YASSP。还没有安装 Ghost 时，程序会自动打开**管理器**。
2. 把 `.nar` 拖进管理器，或选择**文件 → 安装包…**。安装完成后不会自动运行新角色。
3. 选中刚安装的 Ghost，点击**运行**。不用另外下载气球包，YASSP 自带简易文字气球。

试试双击角色，许多 Ghost 会列出可聊的话题。点一下角色让窗口获得焦点，按 `Ctrl+E` 打开管理器，`Ctrl+,` 打开本体设置，`Ctrl+Q` 退出所有 Ghost。

## 从源码构建

需要 **Zig 0.17.1**、CMake 3.18 或更新版本、C++17 编译器和 [wxWidgets 开发包](docs/usage.md#本机构建)（Linux 使用 wxGTK 3.2 或更新版本，Windows 使用 wxMSW 3.4）。在 Git 仓库根目录执行：

```sh
git submodule update --init --recursive -- vendor/7zip vendor/encoding
zig build
```

构建后运行 `zig-out/bin/` 下的 `yassp` 或 `yassp.exe`。Linux 上如需 Windows x86 包装器，将 `zig build` 换成 `zig build wine`。只使用命令行工具或 `--headless` 时，可用 `zig build host -p zig-out/host`，无需 wxWidgets 或 CMake。

### 渲染页首的角色和气球

下面的 Linux 示例需要 Python 3.9+、PangoCairo 和支持中日文的字体。它只下载示例素材和配置，生成 `zig-out/hello.png`，不运行 Ghost，也不打开窗口。

```sh
python3 tests/fetch_examples.py kitsune
python3 tests/fetch_examples.py staysee
./zig-out/bin/yassp balloon zig-out/examples/staysee 0 \
  --shell zig-out/examples/kitsune/shell/master \
  --text 'こんにちは、世界！' --choice 'Hello, world!' --choice '你好，世界！' \
  --select 0 --font 'Noto Sans CJK JP' --font-height 28 -o zig-out/hello.png
```

<details>
<summary>测试与诊断</summary>

`zig build test fuzz-test` 运行单元测试和模糊测试语料，不下载示例包。下面两条 Linux 命令中，事件回环测试会按需下载未缓存的 `kitsune` 和 `watersurface`，气球测试可离线运行。

```sh
python3 tests/loop_smoke.py zig-out/bin/yassp
python3 tests/balloon_smoke.py zig-out/bin/yassp --generated-only
```

引擎和桌面测试见 [CI 工作流](.github/workflows/ci.yml)。[图形界面和输入测试](docs/compatibility.md#桌面预览和验证范围)会模拟按键、点击和截屏，请只在一次性测试桌面上运行。

</details>

## 文档

| 想做什么 | 从这里开始 |
| --- | --- |
| 设置桌面角色 | [上手指南](docs/usage.md) · [数据目录](docs/usage.md#准备桌面角色) · [窗口移动与 Wayland](docs/usage.md#独立窗口和移动) · [本体设置](docs/usage.md#本体设置) |
| 管理 Ghost | [安装 NAR](docs/usage.md#安装-nar) · [管理器](docs/usage.md#管理器) · [更新和分发](docs/usage.md#更新和分发) · [脚本权限](docs/usage.md#ghost-脚本权限) |
| 制作立绘和气球 | [预览、换装与比图](docs/usage.md#预览换装与比图) · [气球渲染](docs/balloon.md) |
| 核对兼容性 | [SSP 功能对照](docs/compatibility.md) · [SSP 2025 逐项对照](docs/ssp-2025.md) · [Taromati2](docs/taromati2.md) · [Karikeiyaku 兼容补丁](docs/karikeiyaku.md) |
| 调试 Ghost | [解析脚本与报文](docs/usage.md#只解析不启动引擎) · [SHIORI/3.0 协议](docs/shiori3.md) · [事件表](docs/shiori-events.md) · [引擎诊断](docs/usage.md#用可信模块和-ghost-试发事件) |
| 连接其他程序 | [Socket SSTP 与 HTTP](docs/usage.md#socket-sstp-与-http) · [Linux DirectSSTP](docs/usage.md#linuxninix-directsstp) · [Windows DirectSSTP](docs/usage.md#windowsdirectsstp-和-fmo) · [SHIOLINK 和 SHIORI-EXE](docs/usage.md#直接连接-shiolink--shiori-exe) |

**遇到兼容性问题？** 可以先[查看已有问题](https://github.com/cronfox/YASSP/issues)，或[提交新 Issue](https://github.com/cronfox/YASSP/issues/new)。请写明 YASSP 版本、操作系统、处理器架构、Ghost 和引擎版本、复现步骤、实际表现与预期结果。Linux 下请注明 X11 或 Wayland，用到 Wine 时附上版本号。请勿上传私人辞书或存档。

## 示例素材与署名

页首的「狐風味」和 Staysee 气球由 YASSP 渲染。[立绘包](tests/examples.json)和[气球包](tests/balloons.json)按需下载，不随应用发布。

- `kitsune` — [Satolist2 模板中的「狐風味」](https://github.com/kanadelab/Satolist2/tree/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master)，[作者说明](https://github.com/kanadelab/Satolist2/blob/40a80712531993ea08b1048b152845e710887044/SatolistResource/data/template/shell/master/readme.txt)允许自由使用。
- `staysee` — ponapalt（SSP BUGTRAQ）的 [Balloon for Staysee Syncfield](https://github.com/ponapalt/StayseeBalloon/tree/fe1b02f30d5e263cf30df800c32b2b525a52e3ad)，以 [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) 发布。
- `bluebird` — [月波 清火（tukinami seika）](https://github.com/tukinami)的[「鳥籠頭と青い鳥」](https://github.com/tukinami/cage_head_with_blue_bird/tree/4ba2d51c9c47bbd2fbde14b0bd9d951a231648e1/cage_head_with_blue_bird)，采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。示例保留原始 PNG、外壳定义和说明文件，未作修改。

## 许可证

YASSP 采用 [BSD 3-Clause 许可证](LICENSE)。第三方代码和素材保留各自的许可。安装包内的许可声明位于 `share/licenses/yassp/`（AppImage 内为 `usr/share/licenses/yassp/`）。

<details>
<summary>第三方许可与致谢</summary>

[encoding](https://github.com/baskingspot/encoding)、`arch` 和 `utf` 采用 MIT 许可证。WHATWG Encoding 数据采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)，纳入源代码的部分适用 BSD 3-Clause 条款。LZMA 解码器来自公有领域的 [7-Zip LZMA SDK](https://www.7-zip.org/sdk.html)。

桌面界面使用 [wxWidgets](https://wxwidgets.org/about/licence/)。Linux 预编译包还包含 PCRE2、NanoSVG 和 JPEG 支持。This software is based in part on the work of the Independent JPEG Group.

规格参考：[UKADOC project](https://ukatech.shillest.net/ukadoc-spec/) 和 [SSP 帮助](https://ukatech.shillest.net/ukadoc-ssp/)（CC BY 4.0）。

</details>
