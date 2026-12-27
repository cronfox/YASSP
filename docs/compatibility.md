# YASSP 与 SSP 的功能对照

本版是试用范围，不以完整替代 SSP 为目标。下表记录当前行为，不是后续 Baseware 核心功能的承诺。下一版的 [Taromati2 互操作性验收](taromati2.md)单独记录，不计入本版已测结果。

**无参数启动是常驻桌面，`--headless` 是同一事件循环的无界面模式。** 接入引擎后，脚本驱动立绘、文字和气球；点击、计时和脚本指令产生新的 SHIORI 事件。`parse-*`、`boot`、`request`、`snapshot`、`render`、`preview` 和 [`balloon`](balloon.md) 是独立的诊断或静态工具。目录规则及命令示例见[使用指南](usage.md)。

## SHIORI 逐项对照

| 查什么 | 对照表 | 判定依据 |
| --- | --- | --- |
| 请求、响应、状态码、标头、`ValueNotify` 可执行范围 | [SHIORI/3.0 协议](shiori3.md) | 区分规范基础、明确标注的扩展和实际实现 |
| 哪些事件会自动发出、哪些参数不全、哪些是跨本体共同能力 | [SHIORI 事件](shiori-events.md) | 按 UKADOC 的 Materia、SSP、CROW、Ninix 四方支持标记求交集 |

**“核心”是跨 Baseware 的交集，不是优先级。** 例如 `OnBoot` 是共同事件，但崩溃恢复参数并非四方共有。`OnCloseAll` 不在四方交集中，YASSP 仍实现它。下方功能矩阵涵盖桌面和协议之外的能力；没有逐本体证据时不猜测其他 Baseware 的支持情况。

### 常用功能的核心判定示例

同一类功能中，基本操作和扩展可能有不同结论。下表按明确的操作判定；协议页没有逐本体标记的项目保留“未标注”，不以 SSP 的实现代替交集证据。

| SSP 支持的功能 | YASSP 当前实现 | 核心 | 交集依据 |
| --- | --- | --- | --- |
| [切回主角 `\0`、`\h`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/scope/0-h.md) | 支持 | 是 | 四方都标注 |
| [切换表面 `\s[ID]`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/surface/s-ID.md) | 支持编号、隐藏和本地别名 | 是 | 四方都标注 |
| [脚本回调 `\![raise]`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/event/bang-raise-r0-r1-r2.md) | 支持按序传参，保留空槽 | 是 | 四方都标注 |
| [打开输入框](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-open-inputbox-ID.md) | 支持单行输入、超时、选项与输入共存 | 是 | 四方都标注；扩展选项不全是共同能力 |
| [按 ID 关闭输入框](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-close-inputbox-ID.md) | 支持 ID 和 `__SYSTEM_ALL_INPUT__` | 否 | SSP、Ninix |
| [设置菜单标题](https://ukatech.shillest.net/ukadoc-spec/list/shiori-resource/ownerdraw-item-name/configurationrootbutton.caption.md) | `configurationrootbutton` 控制「选项」父菜单，`configurationbutton` 控制「本体设置」子项；均支持 `.caption` 和 `.visible` | 否 | 父菜单仅标注 SSP |
| [脚本打开设置](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-open-configurationdialog-ID.md) | 部分：本地 `\![open,configurationdialog]` 打开同一窗口；不按 SSP 页 ID 定位 | 是 | 四方都标注 |
| [播放器通知](#播放器通知) | 支持音乐回退，扩展元数据和视频分类部分支持 | 否 | 三个事件都只标注 SSP |

## 功能矩阵

对照基准为 [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/) 的 SSP 规格。下表区分解析数据、实际调用和桌面显示；某一层可用不代表整套 Ghost 能像在 SSP 中一样运行。

| SSP 功能 | YASSP 当前可用 | 边界与差异 |
| --- | --- | --- |
| [Shell 与 Surface](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/index.md) | 解析 `descript.txt`、`surfaces*.txt`、PNG/PNA；合成可见层，按实际命中区产生碰触、双击和滚轮事件 | 不播放 APNG；透明孔洞与碰撞区域分别处理 |
| SERIKO 与换装 | 常驻模式推进动画、显式触发和等待、说话与换装；静态工具可指定 bind 和 `--frame A:P` | 静态工具不运行时钟，实时随机轨道不保证与 SSP 逐帧同步 |
| [Balloon](https://ukatech.shillest.net/ukadoc-spec/manual/balloon.md) | 每个角色有[独立气球窗口](usage.md#独立窗口和移动)，可拖动、随角色移动、切换方向并保留手动偏移；支持选项、锚点、点击等待、滚动、简单文本输入及[定位和内联图片](balloon.md#常驻对话中的定位与图片) | 内联图限本地 PNG。静态预览和 PNG 仍可合成；竖排、字体、抗锯齿和折行可能不同 |
| [移动窗口](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/surface/bang-moveasync.note.md) | 本地 `move` / `moveasync`、中断、缓动和完成事件；气球支持 `balloonalign`、`balloonoffset`、拖动锁及重置 | 不支持跨 Ghost 基准、窗口粘连和强制重叠检测；`base` 锚点使用默认底部中心，不读取自定义 `point.basepos` |
| [角色贴边](https://ukatech.shillest.net/ukadoc-spec/descript/shell/descript-txt/seriko.alignmenttodesktop.md) | 默认贴工作区底边，支持拖离、重新吸附及按角色指定 `top`、`bottom`、`free` | 不支持 `osuwari` 跟随其他窗口；无定位协议的 Wayland 桌面由合成器摆放 |
| [SakuraScript](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/index.md) | 保留独立解析器；常驻模式执行对话、角色选择、换图、等待、选择与锚点、`raise`、`embed`、`notify`、跨 Ghost、定时事件及部分属性和插件指令 | 解析词表不等于全部指令均可执行。未实现完整 SSP 附属应用、外部命令、网络操作、多媒体和所有排版扩展 |
| 协议报文 | `parse-message` 解析单条 CRLF 报文：SHIORI/2.x 与 3.0、SSTP/1.x、SAORI/1.0、PLUGIN/2.0、HEADLINE/2.0。保留头部顺序、重复项和空值，区分 `ReferenceN`、`Value`、`ValueNotify` 等 | 输入是协议本身，不是外层 HTTP 请求。能读出方法和字段不代表实现了对应服务；不实现未定稿的 SHIORI/4 传输 |
| [SHIORI/2.x](https://usada.sakura.vg/contents/shiori.html) | 识别旧方法与载荷，常驻模式可按 `shiori.version` 发送 `GET Sentence`、资源、通知、交谈和教学请求 | 不自动试探降级；仅有 `request` 的短时诊断仍以 3.0 启动 |
| [SHIORI/3.0](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/index.md) 与 Ghost | 初始化、首次与常规启动、时钟、键鼠、选择、通信、教学、翻译、关闭和销毁；多 Ghost 独立运行 | 按[早期事件表](https://usada.sakura.vg/contents/specification2.html#shioriprotocol)与现行规范实现对话相关事件。空闲时长按本实例收到的输入计 |
| [本体设置](https://ukatech.shillest.net/ukadoc-ssp/config/index.md) | [主进程独立窗口](usage.md#本体设置)、[导入 `.lang`](usage.md#界面语言)、菜单覆盖、播放通知、窗口置顶、缩放、文字速度与超时 | 设置、菜单及对话框统一使用 [wxWidgets](usage.md#wxwidgets-桌面依赖)。保留应用、确定和取消，不直接解析 SSP 语言包 |
| [任务栏与切换器](https://ukatech.shillest.net/ukadoc-ssp/config/disp/) | 默认隐藏角色与气球，可在「显示」开启每个 Ghost 的主角色入口 | Wayland 是否列出普通顶层窗口由合成器决定；尚无托盘图标和托盘菜单 |
| [Ghost 设置](https://ukatech.shillest.net/ukadoc-ssp/config/eachghost/) | 置顶、外壳和气球倍率独立覆盖或继承；Linux 支持[全局和按 Ghost 的 Wine 前缀](usage.md#linuxwine-前缀) | 倍率按 Ghost 而非按 Shell 保存；不提供 SSP 全部声音和动画开关。Wine 选项是 YASSP 扩展 |
| [开发者选项](usage.md#关于与开发者选项) | 在「关于」点击版本号 7 次开启，可单独启用本次运行的 SHIORI 跟踪 | 不等同于 SSP 调试面板；不自动启用跟踪或解除限制 |
| [播放器通知](#播放器通知) | 分开控制音乐及视频播放通知、扩展事件和旧版回退 | 无封面；视频分类和可用字段取决于播放器及平台 |
| [管理器](https://ukatech.shillest.net/ukadoc-ssp/functions/explorer/) | [启动选择、切换、呼叫、换装、检索、收藏、分组移动、回收站、默认项、快捷方式与登录启动](usage.md#管理器) | 使用配置根内的分组，不导入 SSP 的任意外部搜索目录、图标或收藏数据库 |
| [右键菜单外观](https://ukatech.shillest.net/ukadoc-spec/dev/ownerdraw.md) | 读取 Ghost、Shell 和 SHIORI 的背景、选中图、侧栏、颜色等资源，保留系统菜单导航 | 图片限本地 PNG，实际字体、间距和选中效果随平台变化 |
| [缩略图预览](https://ukatech.shillest.net/ukadoc-ssp/config/disp/) | 切换菜单选中项及管理器悬停行时显示对应包的 PNG 或 PNR 缩略图 | 暂不读取 JPEG；无 layer-shell 时相对于所属窗口定位 |
| [动态库](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md)与扩展 | `module` 调用 SHIORI、SAORI、PLUGIN、HEADLINE；管理器可启停插件、发送 `OnMenuExec`、获取 Headline、RSS 和 Atom | 不广播全部插件事件，不提供自动订阅轮询或通过 DirectSSTP 任意调用 SAORI |
| [日历](https://ukatech.shillest.net/ukadoc-ssp/functions/calendar/) | 只读原生日历、手动更新 iCalendar 传感器、交给外部日历应用、皮肤配色与周起始日 | 不自建个人日程数据库；不支持旧式位图皮肤、日程 DLL、周期展开或到时提醒 |
| [SSTP](https://ukatech.shillest.net/ukadoc-spec/spec/sstp/index.md) | 桌面和无界面模式均接收回环 TCP 与 HTTP `POST /api/sstp/v1`，支持 `SEND`、`NOTIFY`、`COMMUNICATE`、`GIVE`，按目标和回复选择脚本 | `EXECUTE` 仅支持版本、名称等只读查询。外部请求按 `external` 转发，不能靠请求头取得本地权限 |
| Windows DirectSSTP 与 [FMO](https://ukatech.shillest.net/ukadoc-spec/spec/fmo-mutex/index.md) | Windows 桌面自动发布消息窗口；`--headless --direct` 单独测 Direct，`direct` 按名称或 HWND 发送 | `parse-fmo` 在各平台只离线解析 Windows 映射 |
| [Linux DirectSSTP](usage.md#linuxninix-directsstp) | `--direct` 或 `--direct=ninixw` 发布 Ninix 端点；按名称或 UUID 收发，复用现有 SSTP 路由 | 是传输层适配，不是 SSP 的 Unix 规范。`/ninix` 只能有一个发布者，需要匹配的本机 ABI；不实现未评审的项目草案 |
| [本地安装](usage.md#安装-nar)、链接与[更新](https://ukatech.shillest.net/ukadoc-spec/spec/update-file/index.md) | 安装 NAR/ZIP、追加内容和组合包；管理器可手动检查、更新并制作 NAR、ZIP 和更新清单。`parse-link`、`parse-updates` 用于检查输入 | 不自动更新或注册外部服务，不支持加密包、LZH、自解压程序或完整 gitignore 语法 |

### 播放器通知

[设置菜单](usage.md#播放通知)分别控制音乐和视频事件，默认不监听。Linux 读取 MPRIS，Windows 读取 GSMTC；不通过窗口标题猜歌名。每轮读取后等待约 800 毫秒，最多处理 16 个会话，同一曲目暂停后恢复不重复通知。短于采样间隔的变化可能遗漏，播放器不公开曲目 ID 时无法可靠区分连续同名同艺人的两次播放。

桌面事件按 `external` 限制执行，`Reference0`、`Reference1` 是标题和艺人；扩展项按[规范](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlayEx)以字节 `0x01` 连接键和值。未采集封面。识别出的浏览器按视频处理；Linux MPRIS 没有统一的音视频类型。仅收到 SSTP `GIVE` 不能证明原生监测工作正常。

- [Linux 验收](../tests/media_smoke.py)：`/usr/bin/python3 tests/media_smoke.py zig-out/bin/yassp` 在独立会话总线发布测试元数据，不访问原桌面或播放音频。需要 Python D-Bus、PyGObject、`dbus-run-session` 和已缓存的 Kitsune、Watersurface。
- [Windows 验收](../tests/windows_media.ps1)：仅限没有其他媒体会话的私有 Windows 10 1809+ 本地控制台。在 Windows PowerShell 设置 `$env:YASSP_TEST_DISPLAY='1'`，执行 `powershell.exe -NoProfile -Mta -File tests\windows_media.ps1 zig-out\bin\yassp.exe`。先检查系统确实发布了测试元数据，再检查 Ghost 收到的事件。Wine 不代替此验证。

### 桌面操作

参考 [SSP 的两种菜单](https://ukatech.shillest.net/ukadoc-ssp/howto/use.md)和[右键菜单](https://ukatech.shillest.net/ukadoc-ssp/howto/rclick.md)。宿主菜单提供当前可用的缩放、对话、换装和切换操作，不是 SSP 设置中心的完整复制。`OnMouseUp` 有脚本时不再补发 `OnMouseClick`；右键事件已处理或命中禁用菜单的区域时不打开宿主菜单。选项、锚点和菜单按显示位置命中，不执行链接中的任意系统操作。

`raise` 的新对话替换原脚本，`embed` 保留当前位置和后续脚本，`notify` 不执行普通 `Value`。`ValueNotify` 按受限指令集处理。一次自动事件链有深度上限，避免错误辞书在两个事件间无限递归。单次快照的像素对齐率不能衡量实时播放兼容性。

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
| Linux / X11 | GTK 3.24 的 GDK X11 后端，按 Alpha 裁剪窗口和输入区域 | Xvfb 可检查显示和键盘缩放；半透明合成仍需在带合成器的桌面检查。XWayland 也属于这条路径 |
| Linux / 原生 Wayland | 支持 layer-shell v4 且有 `gtk-layer-shell` 时独立定位；否则每个角色使用独立顶层窗口，气球为可拖动的独立子表面 | 普通顶层窗口的移动由合成器控制，无法按脚本定位。原生测试需移除 `DISPLAY`；XWayland 结果不能代替。分数缩放、跨屏移动须在目标合成器检查 |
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
