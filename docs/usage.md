# YASSP v0.1.0 上手指南

只看立绘，用 `render` 或 `preview`。要把文字放进气球，用 [`balloon`](balloon.md)。这三条命令不启动 Ghost。要看引擎如何回答事件，用 `boot`、`request` 或 `run`。**YASSP 只解析 SakuraScript，不执行脚本**：回复里的 `Value`、`Script` 不会驱动表情和对话气球。目前没有 NAR 安装器或在线更新器。各项 SSP 兼容程度和验证方法见[兼容性说明](compatibility.md)。

## 构建与获取示例

使用 Zig 0.17.1，在仓库根目录执行。除 PowerShell 段落外，示例用 Linux 的 shell，按顺序在同一终端操作。

```sh
zig build
Y=./zig-out/bin/yassp
"$Y" --help
python3 tests/fetch_examples.py
K=zig-out/examples/kitsune/shell/master
"$Y" render "$K" 0 -o kitsune.png
"$Y" render zig-out/examples/bluebird/shell/master 0 -o bluebird.png
"$Y" balloon zig-out/examples/watersurface 0 --shell "$K" --text '欢迎！' -o scene.png
```

- `zig build` 默认安装到 `zig-out/bin/`；也可用 `zig build run -- --help`。交叉构建如 `zig build -Dtarget=x86_64-windows-gnu`。Linux、Windows 的 GNU 目标均有 `x86_64`、`aarch64` 构建配置；交叉编译不代表已验证目标桌面。
- `zig build test fuzz-test` 运行单元测试和输入语料测试；`zig build fuzz -- 10000 12345` 用指定轮次和种子运行。`zig build fixtures` 单独生成示例动态库。Linux 另有 `zig build wine`，用途见下文。
- 普通构建和单元测试不下载示例。可选脚本需要 Python 3.9+。默认获取两套 [Shell](../tests/examples.json) 和四套 [Balloon](../tests/balloons.json)，也可指定单个名称。只提取 GitHub 固定提交归档中的清单文件，逐文件校验 SHA-256，复用通过校验的 `zig-out/examples/` 缓存。Shell 旁生成的 `ghost/master/descript.txt` 供 SSP 离线导出使用，**不含可启动的引擎或词典**。素材授权见 [README](../README.md#shell-credits) 和 [Balloon 指南](balloon.md)。Linux 画文字需要 PangoCairo 和系统字体。

## 预览、换装与比图

`SHELL` 指解包后含 `descript.txt`、`surfaces*.txt` 和 PNG/PNA 资源的目录，而非整个包。第二个参数是 surface 编号，例如狐風味的 `1` 是另一种表情，`10` 是兔子。

```sh
"$Y" preview "$K" 1
"$Y" render "$K" 10 --scope 1 -o rabbit.png
"$Y" render "$K" 0 --unbind 100 --frame 0:0 -o blink.png
"$Y" render "$K" 0 --base --bind 100 -o ears.png
"$Y" render "$K" 0 --unbind 100 --compare kitsune.png -o no-ears.png
```

Linux 只有 `preview` 需要 SDL 3 运行库和相应的图形环境，可用 `SDL_VIDEO_DRIVER=wayland` 或 `SDL_VIDEO_DRIVER=x11` 选择后端；Windows 使用原生分层窗口。拖动角色移动，滚轮或 `+` / `-` 缩放，`0` 复位，Esc 退出。

两条命令共用以下选择参数，输出的都是静态画面，不按时钟播放 SERIKO，不触发随机动作，也不解码 APNG 动画。

| 参数 | 效果 |
| --- | --- |
| `--scope N` | 选择读取哪位角色的默认换装，默认 `0`；不会替你选 surface。 |
| `--bind ID` / `--unbind ID` | 启用或关闭换装项，覆盖默认值。示例中的 `100` 是狐耳。不同 ID 可重复指定。 |
| `--frame A:P` | 指定动画 A 的 pattern P，不是毫秒数。可指定多条轨道，每条只能选一帧。 |
| `--base` | 跳过自动启动姿势和默认换装，仍可显式选帧、换装。 |

`render` 至少要给 `-o` 或 `--compare` 之一；只有 `--compare` 时不写图。最后一条故意与默认装束比图：查看尺寸、原点、差异像素数、最大通道差和首个差异位置。尺寸不符时报告参考图尺寸。退出码 `0` 表示相同（两边都完全透明时忽略 RGB），`2` 表示不同，`1` 表示命令错误。与 SSP 比较前应对齐装束、帧和 `runonce` 状态；有自己的 SSP 2.9.05+ 时，可用 `python3 tests/ssp_compare.py "$Y" /path/to/ssp.exe` 调用离线导出，Linux 还需 Wine。

## 只解析，不启动引擎

`parse-* [FILE|-]` 输出 JSON，省略文件或写 `-` 都从标准输入读。脚本用 `printf '%s'` 保留反斜杠；协议报文则要写入真实的 CRLF，并用空行结束头部。

```sh
printf '%s' '\0\s[0]你好\![raise,OnTest,"a,b",,42]\e' | "$Y" parse-script
printf 'GET SHIORI/3.0\r\nCharset: UTF-8\r\nID: OnBoot\r\n\r\n' | "$Y" parse-message
printf '%s' 'x-ukagaka-link:type=event&ghost=Demo&info=OnTest' | "$Y" parse-link
printf 'file,shell/master/a.png\001d41d8cd98f00b204e9800998ecf8427e\001size=0\r\n' | "$Y" parse-updates
```

`parse-script` 列出原文、命令、变量和参数，偏移按解码后的 UTF-8 字节计算。`parse-message` 接受 SHIORI/2.x、SHIORI/3.0、SSTP/1.x、SAORI/1.0、PLUGIN/2.0、HEADLINE/2.0，保留重复头和空值，非 UTF-8 字节以 `{"hex":"..."}` 表示。`parse-link` 不打开链接；`parse-updates` 可直接读 `updates2.dau` 或 `updates.txt`，不下载文件。`parse-fmo` 见下文。

### 旧版 SHIORI

```sh
printf 'GET Sentence SHIORI/2.2\r\nEvent: OnBoot\r\nCharset: Shift_JIS\r\n\r\n' | "$Y" parse-message
printf 'GET String SHIORI/2.5\r\nID: homeurl\r\n\r\n' | "$Y" parse-message
printf 'SHIORI/2.4 311 Not Enough\r\nSentence: More?\r\n\r\n' | "$Y" parse-message
```

[SHIORI/2.x](https://usada.sakura.vg/contents/shiori.html) 的 `GET Sentence` 用 `Event`，`GET String` 用 `ID`；回复中的 `Sentence`、`String`、`Word` 不会被一律改写成 3.0 的 `Value`。`message` 是原始帧字段，`payload.shiori2_*` 是对应的结构化视图。`module shiori`、`request` 和两种 `stdio` 传输都能发送显式的 2.x 请求；引擎是否接受由它决定。`request` 仍先发 3.0 的 `OnBoot`，只接受旧协议的库可用 `module shiori` 单独调用。本版没有自动协商或降级，也不把未定稿的传输方案当作新报文版本。

## 用可信模块和 Ghost 试发事件

**进程隔离不是权限沙箱。** 下面的命令会以当前用户权限运行代码，包括 `snapshot`。只用可信的包、邻近库和可执行文件；引擎可能写存档，建议用独立副本，必要时用隔离的低权限账户或虚拟机。控制器为每个 Ghost 启动独立进程，渲染与 SHIORI 分线程处理；即使位数相同，动态库也在另一个 Wrapper 进程中加载。

以下 Linux 示例用仓库自带的测试库和刚才的 Shell 组装一个临时 Ghost，不修改下载缓存：

```sh
zig build fixtures
G=$(mktemp -d)
M="$G/ghost/master"
mkdir -p "$M"
cp -R zig-out/examples/kitsune/shell "$G/"
cp zig-out/fixtures/libfixture.so "$M/"
printf '%s\n' charset,UTF-8 type,ghost name,Demo sakura.name,Alice name.allowoverride,0 shiori,libfixture.so > "$M/descript.txt"
printf 'GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: demo\r\nID: OnFixture\r\n\r\n' > "$G/event.req"
"$Y" module shiori "$M/libfixture.so" "$G/event.req"
printf 'GET Headline HEADLINE/2.0\r\n\r\n' | "$Y" module headline "$M/libfixture.so" -
"$Y" boot "$G"
"$Y" request "$G" "$G/event.req"
"$Y" snapshot "$G" 0 -o initial.png
```

- `module TYPE PATH [FILE|-]` 单独调用库，类型为 `shiori`、`saori`、`plugin` 或 `headline`，请求必须匹配协议。指定具体库文件就调用该文件，不自动换引擎。
- `GHOST` 是包含 `ghost/master/descript.txt` 和 `shell/` 的包根目录，默认使用 `shell/master/`。`boot GHOST...` 逐个输出原始 `OnBoot` 回复后关闭；`request GHOST [FILE|-]` 先启动，再只输出追加请求的回复。上述示例可从 `Value` 区分 `Fixture boot` 与 `Fixture event`。`snapshot GHOST ID -o PNG` 在 Ghost 进程中渲染指定 surface，不是对话截图。
- Linux 先按描述文件的 `shiori,相对路径` 选定实际文件；省略时从已知库名中挑选。按内容识别格式，不凭扩展名猜引擎。兼容的 ELF 直接走原生 Wrapper。若 Ghost 选中的是 PE，且版本资源可识别为 YAYA、Satori 或 KAWARI，才考虑同目录、架构校验匹配的 `libaya5.so`、`libsatori.so` 或 `libshiori.so`，不会在系统中全局寻找替代引擎。
- 未识别或没有合适原生库时，原 PE 仍按其架构处理。Linux 运行 Windows x86 DLL 需 `zig build wine`，在 `PATH` 中提供 `wine`，使用单独的 `WINEPREFIX` 并让 `Z:` 映射到 `/`；只有 i386 助手在 Wine 下运行。Windows 构建已附带 `yassp-wrapper-i386.exe`，请与主程序放在一起。两种环境都要能运行 x86 程序并提供 DLL 所需的依赖。

`python3 tests/engine_smoke.py "$Y"` 测试六种 Windows SHIORI；Linux 先运行 `zig build wine` 并配置独立的 Wine 前缀。用 `--engine minato` 可只跑其中一种。测试用项目原创词典验证引擎，另用湊官方发布包中的模板 Ghost 检查启动、菜单事件及立绘快照。普通第三方 Ghost 不进入公共 CI。

若已有自己编译的 POSIX 库，可以用以下命令验证。`--with-dll` 还会获取校验过的官方 Windows 版本，临时将它改名为 `voice.dll` 并写入描述文件，在找不到 Wine 的环境中检查原生选择。去掉该选项则只测 `.so` 自动发现。三种库的源码版本及构建命令见 [CI 的 posix 任务](../.github/workflows/ci.yml)。

```sh
python3 tests/engine_smoke.py "$Y" --engine yaya --native /path/to/libaya5.so --with-dll
python3 tests/engine_smoke.py "$Y" --engine satori --native /path/to/libsatori.so --with-dll
python3 tests/engine_smoke.py "$Y" --engine kawari --native /path/to/libshiori.so --with-dll
```

## Socket SSTP 与 HTTP

继续使用上面的临时包。在终端 A 启动监听，选项放在 Ghost 路径之前：

```sh
"$Y" run --port 9801 --limit 2 "$G"
```

在仓库根目录另开终端 B，分别通过原生 SSTP 和 HTTP 各发一次：

```sh
packet() { printf 'NOTIFY SSTP/1.4\r\nCharset: UTF-8\r\nSender: demo\r\nReceiverGhostName: Alice\r\nEvent: OnFixture\r\n\r\n'; }
packet | ./zig-out/bin/yassp send 9801 -
packet | curl --noproxy '*' -H 'Content-Type: text/plain' --data-binary @- http://127.0.0.1:9801/api/sstp/v1
```

默认只监听 `127.0.0.1:9801`。`run` 可接多个包；`ReceiverGhostName` 匹配主角名，不指定目标时默认发给第一个。`send PORT [FILE|-]` 也接受完整 HTTP 报文。HTTP 使用 `POST /api/sstp/v1`，正文是一条 SSTP 报文，需有正确的 `Content-Length`；HTTP 200 不代表内层 SSTP 成功。转发给 SHIORI 的外部事件不会因自填请求头取得本地权限。`--limit 2` 按 TCP 连接计数，不按长连接内的请求数计数；省略则持续监听。

### Windows：DirectSSTP 和 FMO

Windows 可用 `--direct` **替代** `--port`。准备好示例 Shell 后，在 PowerShell 中构建并组装同类测试包：

```powershell
zig build install fixtures
$g = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
$m = New-Item -ItemType Directory -Force -Path "$g\ghost\master"
Copy-Item -Recurse zig-out\examples\kitsune\shell $g
Copy-Item zig-out\fixtures\fixture-i386.dll $m.FullName
@('charset,UTF-8','type,ghost','name,Demo','sakura.name,YasspDemo','name.allowoverride,0','shiori,fixture-i386.dll') | Set-Content -Encoding ascii "$m\descript.txt"
.\zig-out\bin\yassp.exe run --direct --limit 1 $g
```

在同一桌面的另一个 PowerShell 中按 FMO 注册的主角名发送，也可把名字替换为目标 HWND：

```powershell
$p = New-TemporaryFile
[IO.File]::WriteAllText($p.FullName, "EXECUTE SSTP/1.4`r`nSender: demo`r`nCommand: GetName`r`n`r`n", [Text.Encoding]::ASCII)
.\zig-out\bin\yassp.exe direct YasspDemo $p.FullName
Remove-Item $p.FullName
```

此时 `--limit` 按 Direct 请求计数。Linux 未实现 DirectSSTP。两端均可用 `parse-fmo snapshot.bin` 离线解析已保存的完整 64 KiB `Sakura` 或 `SakuraUnicode` 映射；它不查询当前桌面。

## 直接连接 SHIOLINK / SHIORI-EXE

命令格式为 `stdio MODE FILE PROGRAM [ARG]...`。请求文件位置必填，可写 `-`。程序以其所在目录为工作目录，不经命令解释器。以下 Linux 示例在临时目录使用[独立测试引擎](../tests/stdio_smoke.py)，其文件名须为 `test-engine`：

```sh
D=$(mktemp -d)
install -m 700 tests/stdio_smoke.py "$D/test-engine"
printf 'GET SHIORI/3.0\r\nCharset: UTF-8\r\nID: OnTest\r\nReference0: 雪\r\n\r\n' > "$D/test.req"
"$Y" stdio shiolink "$D/test.req" "$D/test-engine"
"$Y" stdio shiori-exe - "$D/test-engine" < "$D/test.req"
```

要作为 Ghost 启动，把可执行程序放在 `ghost/master/`，并在 `ghost/master/descript.txt` 中指定程序和传输方式。例如：

```text
charset,UTF-8
name,Demo
shiori,test-engine
shiori.transport,shiolink
```

另一种模式将末行改为 `shiori.transport,shiori-exe`。这是 YASSP 的配置项。旧包的 `shiori,SHIOLINK.dll` 若有配套 `SHIOLINK.ini`，也可从 `[SHIOLINK]` 下的 `commandline` 直接启动程序。两种模式下 Ghost 都直连子进程的标准输入输出，不经过 DLL Wrapper。SHIOLINK 通过回显 `*S:` 标记同步；实验性 SHIORI-EXE 使用 `函数名:字节数` 分帧。调用者只提供原始 SHIORI 请求，不要自行添加这些帧头。Zig 项目也可单独使用 `shiori_transport` 模块的 `Client.spawn`、`request`、`shutdown` 和 `close`。

## 查阅规格

仓库根目录的 [`.mcp.json`](../.mcp.json) 只配置 [SSP 帮助列出的远程 UKADOC 文档服务](https://ukatech.shillest.net/ukadoc-ssp/other.html)，地址为 `https://ssp.shillest.net/ukadoc/mcp`。支持项目配置的开发工具在重新加载 MCP 或开启新会话后，可用 `list_categories` 查看来源、用 `search_docs` 搜索单个关键词（如 `OnBoot`），再用结果的 `id` 调用 `get_doc`。查询会发往远端，不要提交私有词典或密钥。此配置不启动 SSP、不连接本机控制接口，也不是构建或运行 YASSP 的依赖。
