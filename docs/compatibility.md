# YASSP v0.1.0 与 SSP 的功能对照

本版是试用范围，不以完整替代 SSP 为目标。下表记录当前行为，不是后续 Baseware 核心功能的承诺。

YASSP 可以离线合成立绘和气球、预览静态画面，也能启动 SHIORI/3 引擎并交换事件。**引擎会运行，返回的 SakuraScript 不会执行。** 要显示气球，请用 [`balloon`](balloon.md) 指定文字和显示状态；`OnBoot` 回复不会自动触发画面或台词。构建、依赖和命令示例见[使用指南](usage.md)。

## 功能矩阵

对照基准为 [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/) 的 SSP 规格。下表区分解析数据、实际调用和桌面显示；某一层可用不代表整套 Ghost 能像在 SSP 中一样运行。

| SSP 功能 | YASSP 当前可用 | 边界与差异 |
| --- | --- | --- |
| [Shell 与 Surface](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/index.md) | `render` / `preview` 读取解包后的 `descript.txt`、`surfaces*.txt`、PNG/PNA；处理范围、排除、追加定义、色键与内嵌 Alpha、裁剪、缩放、偏移和多种图层混合 | 输出单张合成图；不播放 APNG，不将窗口点击转换为 Shell 碰撞区域事件 |
| SERIKO 与换装 | 按 scope 选取默认换装，可用 `--bind` / `--unbind` 覆盖；`--frame A:P` 指定动画 A 的 pattern P，可选多条轨道 | 模拟启动姿态，不是实时播放器；不按时钟、随机触发或对话持续推进动画 |
| [Balloon](https://ukatech.shillest.net/ukadoc-spec/manual/balloon.md) | `balloon` 选择角色、左右底图及逐图配置，排入 UTF-8 文字、选项和锚点，可画箭头、等待图标、SSTP 信息、输入框及组合立绘 | 单帧而非交互控件；竖排按直立字符排列。依赖系统字体，替代字体、抗锯齿和换行结果可能不同 |
| [SakuraScript](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/index.md) | `parse-script` 输出文本、命令、变量、参数、分类和字节偏移，保留未知片段；处理转义、引号、空参数和原文区段 | 只解析，不求值、不执行 `raise`，不驱动 Balloon，也不验证所引用的资源是否存在 |
| 协议报文 | `parse-message` 解析单条 CRLF 报文：SHIORI/2.x 与 3.0、SSTP/1.x、SAORI/1.0、PLUGIN/2.0、HEADLINE/2.0。保留头部顺序、重复项和空值，区分 `ReferenceN`、`Value`、`ValueNotify` 等 | 输入是协议本身，不是外层 HTTP 请求。能读出方法和字段不代表实现了对应服务；不实现未定稿的 SHIORI/4 传输 |
| [SHIORI/2.x](https://usada.sakura.vg/contents/shiori.html) | 识别 `GET Version/Sentence/Word/Status/String`、`NOTIFY OwnerGhostName/OtherGhostName`、`COMMUNICATE Sentence`、`TEACH`，保留 `GhostEx`、`Event`、`Sentence` 和 310–312 状态 | 使用 `module shiori` 或 `stdio` 可直接送旧版请求；不自动降级，不主动发起接续对话或弹出教学框 |
| [SHIORI/3.0](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/index.md) 与 Ghost | `boot` 取启动响应，`request` 可再发送显式 2.x 或 3.0 请求；正常关闭时发送 `OnClose`。`run` 可同时托管多个 Ghost | 生命周期和 SSTP 转发仍产生 3.0 请求。`run` 是服务，不是桌面角色窗口。`snapshot` 在 Ghost 进程中合成指定 ID，不截取对话现场 |
| [动态库](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md)与扩展 | `module` 可单独调用 SHIORI、SAORI、PLUGIN、HEADLINE 库 | 不提供完整的插件管理、事件广播或新闻订阅界面；不通过 DirectSSTP 开放任意 SAORI 调用 |
| [SSTP](https://ukatech.shillest.net/ukadoc-spec/spec/sstp/index.md) | `run` / `send` 使用本机回环 TCP，支持原生 SSTP 和 HTTP `POST /api/sstp/v1`；处理 `SEND`、`NOTIFY`、`COMMUNICATE`、`GIVE`，可向 SHIORI 转发事件并返回 `Script` | `EXECUTE` 仅支持版本、名称等只读查询。外部请求按 `external` 转发，不能靠请求头取得本地权限；返回脚本不等于播放脚本 |
| DirectSSTP 与 [FMO](https://ukatech.shillest.net/ukadoc-spec/spec/fmo-mutex/index.md) | Windows 可用 `run --direct` 发布并接收，`direct` 按名称或 HWND 发送；`parse-fmo` 可离线读快照 | Direct 模式与 TCP 监听二选一。Linux 未实现 DirectSSTP；能读 FMO 文件不表示已接入实时发现 |
| 链接、安装与[更新](https://ukatech.shillest.net/ukadoc-spec/spec/update-file/index.md) | `parse-link` 解析 `x-ukagaka-link:`，`parse-updates` 读取 `updates2.dau` / `updates.txt` | 不激活链接、不安装 NAR、不执行网络更新 |

### 静态快照如何选帧

默认取并发 `runonce` 启动过程结束时的画面。`always` 只计算到该时刻，`periodic` 只考虑首轮，区间等待取中点向下取整。显式指定的轨道使用所选 pattern。`--base` 跳过自动启动姿态和默认换装，**并非** SSP 默认离线导出的同义选项。

`render` 和 `preview` 只读 Shell，不启动 SHIORI。`snapshot` 会启动 Ghost，并使用其选定的 Shell 和透明度设置；只想检查美术资源时用前两者。

PNA 遮罩按左上角对齐，不拉伸。与 PNG 尺寸不同时，超出部分裁掉，未覆盖的像素全透明。SSP 2.9.52 会报告尺寸不符但仍导出画面；YASSP 按相同规则合成，不复现该诊断。若 `seriko.use_self_alpha` 为 `1` 或 `full` 且 PNG 自带 Alpha，则优先使用内嵌通道。

### 引擎与进程边界

控制进程为每个 Ghost 启动独立进程，进程内分开处理渲染和 SHIORI。动态库即使与宿主同位数，也由独立 Wrapper 加载。**进程隔离用于限制崩溃影响，不是权限沙箱。** 只运行可信的 Ghost、模块和外部程序；引擎可能写存档。

- **Windows**：同架构 DLL 使用主程序的 Wrapper 角色；AMD64 和 ARM64 构建另带 `yassp-wrapper-i386.exe` 处理 x86 DLL。系统仍须能运行 x86 程序并提供引擎所需依赖。
- **Linux**：先按 `ghost/master/descript.txt` 的 [`shiori`](https://ukatech.shillest.net/ukadoc-spec/descript/ghost/descript-txt/shiori.md) 定位文件，未指定时才从已知候选中选择。检查实际文件头和架构，不凭后缀判断。若 PE 版本资源的 `ProductName` 对应 YAYA、里々或华和梨，检查该文件同目录的 `libaya5.so`、`libsatori.so` 或 `libshiori.so`。匹配宿主架构的 ELF 走原生 Wrapper；没有匹配项的 i386 DLL 需 Wine 和 i386 Wrapper。原生库选中后若初始化失败，不会自动重启另一份引擎。直接向 `module` 传入库文件可指定确切实现。
- **标准输入输出**：独立的 `shiori_transport` 直接连接引擎子进程。SHIOLINK 使用 `*S:` 回显同步，实验性 [SHIORI-EXE](https://emily.shillest.net/specwiki/?SSP/仕様妄想メモ/SHIORI-EXE) 按函数名和字节数分帧。两者都传递 SHIORI/2.x 或 3.0 报文，复用 `shiori_wire` 方法与版本判定，不套用 DLL Wrapper 或内部 IPC 格式。

## 桌面预览和验证范围

`preview` 显示可拖动、缩放的透明静态窗口。核对标准错误中的 `preview:` 后端名，不要仅凭桌面会话类型判断实际路径。

| 环境 | 显示与输入 | 验证边界 |
| --- | --- | --- |
| Linux / X11 | SDL 3 的 `x11` 驱动，X Shape 裁剪窗口和输入区域 | Xvfb 可检查显示和键盘缩放；半透明合成仍需在带合成器的桌面检查。XWayland 也属于这条路径 |
| Linux / 原生 Wayland | SDL 3 的 `wayland` 驱动，设置 `wl_surface` 输入区域，由合成器处理拖动 | 在无 `DISPLAY` 的独立 labwc 会话检查；XWayland 结果不能代替。分数缩放、跨屏移动须在目标合成器检查 |
| 原生 Windows | Win32 分层窗口，逐像素 Alpha、命中测试和拖动 | 在 Windows 桌面检查透明孔洞、焦点、跨屏 DPI 和层级。Wine 运行 Windows 程序的结果不能替代原生验证 |
| macOS | 未实现 `preview` 后端 | 无桌面兼容性结论 |

[公共 CI](../.github/workflows/ci.yml) 将构建、单元测试、库输入模糊测试、引擎和 GUI 检查分开。ARM64 交叉编译和产物架构检查不能证明真机可运行、桌面行为正确或 x86 模块可加载。[GUI 检查](../tests/gui_smoke.py) 用截图中的颜色面积和按键序列检查显示、缩放、复位和退出，不是逐像素对照。

**看得见后窗和点击能落到后窗是两项测试。** [穿透检查](../tests/pointer_smoke.py) 在预览后放置另一个窗口，先点击不透明画面，再点击内部完全透明的孔。后窗必须只收到孔内的左键按下与抬起。测试在 100% 和 125% 下各执行一次；缩放后使用会让旧遮罩得出相反结论的坐标。X11 通过 X Shape 裁剪，Wayland 设置局部输入区域，Windows 分层窗口按实际 Alpha 建立区域。透明度非零的像素仍参与命中。

测试会移动指针、点击并发按键。只在可丢弃的 Xvfb、headless labwc 或独立 Windows 测试桌面设置 `YASSP_TEST_DISPLAY=1`，不要在日常桌面执行。Linux 分别运行 `python3 tests/pointer_smoke.py zig-out/bin/yassp x11` 或 `wayland`，后者要求合成器支持 `zwlr_virtual_pointer_manager_v1`。Windows 另需编译[后窗测试程序](../tests/windows_pointer.zig)，命令见 CI。

[引擎检查](../tests/engine_smoke.py) 将独立引擎与项目自写词典、开放 Shell 组装为测试包，检查 `OnBoot` 和携带 `Reference0` 的 `OnTest` 响应。另测湊官方发布包中的模板 Ghost，普通第三方 Ghost 仅供本地隔离测试，不进入公共 CI。引擎能返回预期值，不能推导出某个使用它的完整 Ghost 兼容。

## 独立复核 Surface 像素

使用独立安装的 [SSP](https://ssp.shillest.net/) 2.9.05 或更新版本作为参考，Linux 还需 `wine` 和 `winepath`。在仓库根目录运行：

```sh
python3 tests/ssp_compare.py zig-out/bin/yassp /path/to/ssp.exe
```

[对照脚本](../tests/ssp_compare.py) 按[清单](../tests/examples.json)获取并校验示例 Shell，用 SSP 的 [`--offline-dump`](https://ukatech.shillest.net/ukadoc-ssp/option.html) 在新临时目录生成参考图，再让 YASSP 从原始 Shell 独立合成。它会检查每张参考图是否实际生成，不复用旧图；两边都不需要启动 Ghost。可选 `--matrix ROOT` 改用[本地样本清单](../tests/shell_matrix.json)，需自行按授权准备 `ROOT/<folder>/shell/master/` 和 `ROOT/<folder>/ghost/master/descript.txt`，脚本不下载这些样本。

手动复核时，固定 SSP 版本、同一份资源、Surface ID、scope、透明度、换装和启动状态。SSP 的 `--dump-bind` 使用类别与部件名，YASSP 用对应的 bind ID。`--dump-animation` 的输出序号不一定是 pattern ID，例如 `start` / `stop` 控制项不单独出图。确认状态对应后使用 `yassp render SHELL ID --compare REFERENCE.png`，必要时附加选帧参数。

[比较规则](../src/compare.zig)：宽高必须相同；逐像素比较解码后的 RGBA，**只有双方 Alpha 都是 0 时忽略该像素的 RGB**。其余通道差 1 也算不同。`different` 是不同像素数，`max_delta` 是最大通道差，`first` 指出首个差异位置。`render --compare` 退出码 `0` 表示一致，`2` 表示尺寸或像素不同，`1` 表示命令出错。PNG 压缩方式、元数据和画布原点不参与比较。结论仅适用于所选样本和帧，不涵盖实时播放或桌面合成。

## v0.1.0 本地实测

参考为 Wine 11.23 中的 SSP 2.9.52。测试主机是 x86-64 Linux；Windows 栏是 **Windows x64 程序在 Wine 中运行**，不是 Windows 真机。以下按样本组列出，示例 Shell 与社区清单有重叠，不合并为“SSP 总兼容率”。

| 比较对象 | 像素完全一致 | 覆盖内容 |
| --- | ---: | --- |
| 社区 Shell，Linux | 117 / 117 | [清单](../tests/shell_matrix.json)中 30 套 Shell 的指定画面 |
| 两套示例 Shell，Linux | 11 / 11 | 默认姿势、狐耳开关、指定眨眼帧与 Bluebird |
| SSP 默认 Balloon，Linux / PangoCairo | 11 / 15 | 8 张底图和 3 张图标层一致。单行、双行、发送者与计数器的字形像素不同 |
| 同一 Balloon，Windows / GDI | 15 / 15 | 在该 Wine 的系统字体及平滑设置下，以上四张文字图也一致；更换字体后须复核 |

Balloon 不是 `--offline-dump` 的输出。在可丢弃的 SSP 环境中，用可信测试 Ghost 显示所需状态，再由 **SSP** 执行 [`\![execute,dumpballoon,dump,0,check]`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/misc/bang-execute-dumpballoon-ID-prefix-ID.md)，读取 `dump/check0.png`。文件名末位是 scope，不是气球编号。示例：以默认气球的主角左向 0 号显示 `Hello` 后导出，再运行 `yassp balloon /path/to/balloon/ssp 0 --text Hello --compare /path/to/dump/check0.png`。本地样本还包括伙伴、反向与大号底图，上下箭头、SSTP 图标、`Hello` 换行 `World`、发送者 `Oracle` 及计数器 `test 1/5`。参考 PNG 不随仓库分发。

| SHIORI 引擎 | Windows i386 DLL | Linux 原生 `.so` |
| --- | --- | --- |
| YAYA | Tc574-11 | Tc608-12 |
| 里々（Satori） | Mc206-9 | Mc206-9 |
| 华和梨（KAWARI） | v9.3.4 | v9.3.4 |
| 蒼空（Aosora） | 1.0.13 | 未测 |
| 湊（Minato） | v0.6.0 | 未测 |
| Pasta | v0.7.5 | 未测 |

六份 DLL 均在 Linux 宿主配 Wine 助手和 Windows x64 宿主配 i386 助手下测试。三份原生库另外在 `PATH` 不含 Wine 的条件下，分别验证自动发现和根据重命名 DLL 的版本资源选库。里々还使用 `GET Sentence SHIORI/2.2` 验证旧事件与 `Sentence` 回复。湊官方模板验证 `OnBoot`、`OnMenu` 和 355×500 的立绘快照。另有 9 个公开 Ghost、12 种搭配仅在本地无网络沙箱检查启动、`OnSecondChange` 与退出，不代表其完整剧情和扩展可用。

X11、原生 Wayland 和 Wine 分层窗口均检查了 100% / 125% 下的跨窗口点击穿透，以及立绘和气球的合成预览。ARM64 Linux 和 Windows 仅交叉编译。公共工作流描述的是自动化步骤，不表示已在 GitHub 托管环境或实体桌面上完成验收。
