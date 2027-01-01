# YASSP 与 SSP 的功能对照

本页记录 [YASSP v0.5.1](https://github.com/cronfox/YASSP/releases/tag/v0.5.1) 的用户可见行为，不把仅能解析的指令算作可用功能。[Taromati2 互操作性验收](taromati2.md)单列，不推断任意 Ghost 都能正常运行。

**无参数启动是常驻桌面，`--headless` 是同一事件循环的无界面模式。** 接入引擎后，脚本驱动立绘、文字和气球；点击、计时和脚本指令产生新的 SHIORI 事件。`parse-*`、`boot`、`request`、`snapshot`、`render`、`preview` 和 [`balloon`](balloon.md) 是独立的诊断或静态工具。目录规则及命令示例见[使用指南](usage.md)。

## SHIORI 逐项对照

| 查什么 | 对照表 | 判定依据 |
| --- | --- | --- |
| 请求、响应、状态码、标头、`ValueNotify` 可执行范围 | [SHIORI/3.0 协议](shiori3.md) | 区分规范基础、明确标注的扩展和实际实现 |
| 哪些事件会自动发出、哪些参数不全、哪些是跨本体共同能力 | [SHIORI 事件](shiori-events.md) | 按 UKADOC 的 Materia、SSP、CROW、Ninix 四方支持标记求交集 |
| 2025 年末的脚本、资源标识符、可读写属性、事件编号 | [SSP 2025 逐项对照](ssp-2025.md) | 固定历史提交；四方交集、支持与部分支持分别统计 |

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
| [脚本打开设置](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-open-configurationdialog-ID.md) | 部分：可按 SSP 页面 ID 打开本体设置；没有对应选项的页只提供说明 | 是 | 四方都标注 |
| [播放器通知](#播放器通知) | 支持音乐回退，扩展元数据和视频分类部分支持 | 否 | 三个事件都只标注 SSP |
| [键盘模拟手柄](usage.md#键盘模拟手柄) | 支持按键分配、解除、清空和五种手柄事件；没有实体手柄输入 | 否 | [SSP 2.9.45 扩展](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/gamepad/notes_gamepad_keyassign.md) |

## 功能矩阵

对照基准为 [UKADOC project](https://ukatech.shillest.net/ukadoc-spec/) 的 SSP 规格。下表区分解析数据、实际调用和桌面显示；某一层可用不代表整套 Ghost 能像在 SSP 中一样运行。

| SSP 功能 | YASSP 当前可用 | 边界与差异 |
| --- | --- | --- |
| [Shell 与 Surface](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/index.md) | 解析 `descript.txt`、`surfaces*.txt`、PNG/PNA；合成可见层，按实际命中区产生碰触、双击和滚轮事件 | 不播放 APNG；透明孔洞与碰撞区域分别处理 |
| SERIKO 与换装 | 常驻模式推进动画、显式触发和等待、说话与换装；支持整窗 [scaling](https://ukatech.shillest.net/ukadoc-spec/descript_shell_surfaces.html#scaling) 和多轨倍率叠加。`surfaces.txt` 中的 `Surface`、`Surface.Append` 和动画关键字不区分大小写。静态工具可指定 bind 和 `--frame A:P` | 静态工具不运行时钟，实时随机轨道不保证与 SSP 逐帧同步 |
| [Balloon](https://ukatech.shillest.net/ukadoc-spec/manual_balloon.html) | 独立窗口、逐图布局、横竖排、字体、透明遮罩、滚动、在线动画、SSTP 标记、c0–c5 输入框、缩略图与专属气球询问。见[气球指南](balloon.md) | 静态导出不执行脚本；字体回退、抗锯齿和折行因平台而异。RTF 仅读取文本，合成器可能限制定位 |
| [移动窗口](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/surface/bang-moveasync.note.md) | 本地 `move` / `moveasync`、跨角色锚点、`point.basepos`、窗口粘连和层次分组；支持气球对齐、偏移和独立拖动 | 只在当前 Ghost 内分组。Wayland 不保证全局坐标或重排，不能定位时取消脚本移动 |
| [角色贴边](https://ukatech.shillest.net/ukadoc-spec/descript/shell/descript-txt/seriko.alignmenttodesktop.md) | 默认贴工作区底边；可沿四边吸附、解除吸附或按当前外壳限制自由移动 | 不支持 `osuwari` 跟随其他窗口；无定位协议的 Wayland 桌面由合成器摆放 |
| [SakuraScript](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/index.md) | 实时对话、[环境变量与 SHIORI 词语替换](ssp-2025.md#s295-内置变量)、表面与动画、文字格式、输入、`raise` / `embed` / `notify`、计时器、跨 Ghost 操作和受限系统命令 | 详见[逐项对照](ssp-2025.md#sakurascript)。识别标签不代表可以执行，不转发任意系统消息或执行任意命令 |
| 协议报文 | `parse-message` 解析单条 CRLF 报文：SHIORI/2.x 与 3.0、SSTP/1.x、SAORI/1.0、PLUGIN/2.0、HEADLINE/2.0。保留头部顺序、重复项和空值，区分 `ReferenceN`、`Value`、`ValueNotify` 等 | 输入是协议本身，不是外层 HTTP 请求。能读出方法和字段不代表实现了对应服务；不实现未定稿的 SHIORI/4 传输 |
| [SHIORI/2.x](https://usada.sakura.vg/contents/shiori.html) | 识别旧方法与载荷，常驻模式可按 `shiori.version` 发送 `GET Sentence`、`GET Word`、资源、通知、交谈和教学请求 | 不自动试探降级；仅有 `request` 的短时诊断仍以 3.0 启动 |
| [SHIORI/3.0](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/index.md) 与 Ghost | 启动、切换、热恢复、关闭、销毁、消灭、设备状态、对话、输入、选择、翻译和多 Ghost 通知 | [事件表](shiori-events.md)区分参数、回退和来源。无法获知系统空闲状态时按本会话计算空闲时间 |
| [SHIORI Resource](ssp-2025.md#shiori-resource) | 引擎资料、称呼、推荐与门户站点（含无链接标题和分隔线）、提示、菜单标题与显隐、AI 状态 | 数据不等于指令。保留固定的 Language 入口、解除对话限制和敏感操作确认 |
| [Property System](ssp-2025.md#property-system) | 通过 `%property[...]` 和脚本回调查询系统、角色、包、布局、使用历史，支持指定的可写属性 | Wayland layer-shell 只知道工作区大小时，角色 `.rect` 使用该工作区内的坐标，绝对 `.x`、`.y` 无值。缺失值与已知空值不同；扩展属性只请求当前 Ghost |
| [本地消息、资料](usage.md#ghost-私有设置和本地消息)和[邮件](usage.md#邮箱和日历提供方) | 向当前实例发送单行消息；按授权提供资料或离线邮件统计 | 不读取系统登录名、不登录邮箱，不自动联系网络消息服务 |
| [离线语音](usage.md#离线朗读和识别)与[本地音乐](usage.md#ghost-音效和本地音乐) | 用户选择朗读或识别单个 WAV；按本机解码能力播放包内音效和本地音频，支持长曲目、暂停续播、循环、等待和静音。关闭气球不停止音频。`ssp` 模式支持本地 Ghost 歌单中的绝对路径，包括 Wine 的 `Z:\` | 不录麦克风，不跟随播放列表或网络音源；受限模式下包外播放需本次会话选取或拖放 |
| [时间和系统服务](usage.md#时间比较和系统操作) | 通过指定的 SNTP 服务比时；校时优先请求系统对时，明确失败时按有效时差回退。根据系统可用信息通知电源、会话、回收站等变化 | 校时需另行配置和系统权限，受限模式分别确认比时和校时 |
| [本体设置](https://ukatech.shillest.net/ukadoc-ssp/config/index.md) | [主进程独立窗口](usage.md#本体设置)、帮助与页面定位、界面语言、播放通知、窗口层次、缩放、文字速度与超时 | 设置、菜单及对话框统一使用 [wxWidgets](usage.md#wxwidgets-桌面依赖)。保留应用、确定和取消，不直接解析 SSP 语言包 |
| [任务栏与切换器](https://ukatech.shillest.net/ukadoc-ssp/config/disp/) | 可在「显示」开启每个 Ghost 的主角色任务栏入口。每个实例有独立的托盘图标、快捷菜单和通知；最小化时依次选用 `icon.minimize`、正常图标、本体默认图标 | 描述文件图标支持 ICO。实际展示和定位由系统面板、通知服务及合成器决定；没有可用的还原途径时不提供最小化 |
| [Ghost 设置](https://ukatech.shillest.net/ukadoc-ssp/config/eachghost/) | 按 Ghost 固定倍率、置顶、换装、默认编码、资料授权和 Linux [Wine 前缀](usage.md#linuxwine-前缀)；按 Shell 保存移动与渲染选项 | 个人资料默认不共享。定义文件的 `charset` 无法解码时，先自动检测，再用默认编码；未设置时以 CP932 兜底。Wine 前缀为 YASSP 扩展 |
| [开发者选项](usage.md#关于与开发者选项) | 在「关于」点击版本号 7 次解锁；`Ctrl+Shift+I` 打开 SHIORI 工具，`Ctrl+L` 打开[运行日志](usage.md#运行日志)，可跟踪内部流程和查看实际 SHIORI 收发报文 | 报文捕获需单独开启，不导出原始报文，不从日志重放脚本；手动请求的回复只作文本 |
| [播放器通知](#播放器通知) | 分开控制音乐及视频播放通知、扩展事件和旧版回退 | 无封面；视频分类和可用字段取决于播放器及平台 |
| [管理器](https://ukatech.shillest.net/ukadoc-ssp/functions/explorer/) | [启动选择、切换、呼叫、换装、检索、收藏、分组移动、回收站、默认项、快捷方式与登录启动](usage.md#管理器) | 使用配置根内的分组，不导入 SSP 的任意外部搜索目录、图标或收藏数据库 |
| [右键菜单外观](https://ukatech.shillest.net/ukadoc-spec/dev/ownerdraw.md) | 读取 Ghost、Shell 和 SHIORI 的背景、选中图、侧栏、颜色等资源，保留系统菜单导航 | 图片限本地 PNG，实际字体、间距和选中效果随平台变化 |
| [缩略图预览](https://ukatech.shillest.net/ukadoc-ssp/config/disp/) | 切换菜单选中项及管理器悬停行时显示对应包的 PNG 或 PNR 缩略图 | 暂不读取 JPEG；无 layer-shell 时相对于所属窗口定位 |
| [动态库](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md)与扩展 | `module` 调用 SHIORI、SAORI、PLUGIN、HEADLINE；管理器可启停插件、发送 `OnMenuExec`、获取 Headline、RSS 和 Atom | 不广播全部插件事件，不提供自动订阅轮询或通过 DirectSSTP 任意调用 SAORI |
| [日历](https://ukatech.shillest.net/ukadoc-ssp/functions/calendar/) | 日历缓存、手动订阅、五分钟前提醒、日期悬停和[向外部 PIM 投递单条日程](usage.md#邮箱和日历提供方) | 不自建 PIM，不展开周期规则，不运行旧式日历插件。写入本地收件目录不等于日历应用已导入 |
| [Ghost HTTP/RSS](usage.md#ghost-启动程序) | GhostPath 按 Ghost 和站点记住允许的决定；SSP 直接访问；受限时禁止。HTTP 完成回调可使用本地 Ghost 指定的事件名 | 无界面不新增授权；不跟随重定向。只允许本地 Ghost 用 `--file` 刷新指定的普通文件，网络回复不取得本地脚本权限 |
| [SSTP](https://ukatech.shillest.net/ukadoc-spec/spec/sstp/index.md) | 桌面和无界面模式均接收回环 TCP 与 HTTP `POST /api/sstp/v1`，支持 `SEND`、`NOTIFY`、`COMMUNICATE`、`GIVE`，按目标和回复选择脚本 | `EXECUTE` 仅支持版本、名称等只读查询。[本地级别](usage.md#ghost-脚本权限)同时取决于传输来源、显式 `SecurityLevel`、HTTP Origin 与目标策略；不实现 Owned SSTP |
| Windows DirectSSTP 与 [FMO](https://ukatech.shillest.net/ukadoc-spec/spec/fmo-mutex/index.md) | Windows 桌面自动发布消息窗口；`--headless --direct` 单独测 Direct，`direct` 按名称或 HWND 发送 | `parse-fmo` 在各平台只离线解析 Windows 映射 |
| [Linux DirectSSTP](usage.md#linuxninix-directsstp) | `--direct` 或 `--direct=ninixw` 发布 Ninix 端点；按名称或 UUID 收发，复用现有 SSTP 路由 | 是传输层适配，不是 SSP 的 Unix 规范。`/ninix` 只能有一个发布者，需要匹配的本机 ABI；不实现未评审的项目草案 |
| [本地安装](usage.md#安装-nar)、链接与[更新](https://ukatech.shillest.net/ukadoc-spec/spec/update-file/index.md) | 本地安装、追加内容、组合包、地址栏、经确认的脚本安装和更新、开发者制包及立绘导出 | 不自动下载安装可执行文件；安装器不支持加密包、LZH、自解压程序或完整 gitignore 语法。脚本在受限数据目录中的解压另见 S258 |

### 播放器通知

[设置菜单](usage.md#播放通知)分别控制音乐和视频事件，默认不监听。Linux 读取 MPRIS，Windows 读取 GSMTC；不通过窗口标题猜歌名。每轮读取后等待约 800 毫秒，最多处理 16 个会话，同一曲目暂停后恢复不重复通知。短于采样间隔的变化可能遗漏，播放器不公开曲目 ID 时无法可靠区分连续同名同艺人的两次播放。

桌面事件按 `external` 限制执行，`Reference0`、`Reference1` 是标题和艺人；扩展项按[规范](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlayEx)以字节 `0x01` 连接键和值。未采集封面。识别出的浏览器按视频处理；Linux MPRIS 没有统一的音视频类型。仅收到 SSTP `GIVE` 不能证明原生监测工作正常。

- [Linux 验收](../tests/media_smoke.py)：`/usr/bin/python3 tests/media_smoke.py zig-out/bin/yassp` 在独立会话总线发布测试元数据，不访问原桌面或播放音频。需要 Python D-Bus、PyGObject、`dbus-run-session` 和已缓存的 Kitsune、Watersurface。
- [Windows 验收](../tests/windows_media.ps1)：仅限没有其他媒体会话的私有 Windows 10 1809+ 本地控制台。在 Windows PowerShell 设置 `$env:YASSP_TEST_DISPLAY='1'`，执行 `powershell.exe -NoProfile -Mta -File tests\windows_media.ps1 zig-out\bin\yassp.exe`。先检查系统确实发布了测试元数据，再检查 Ghost 收到的事件。Wine 不代替此验证。

### 桌面操作

参考 [SSP 的两种菜单](https://ukatech.shillest.net/ukadoc-ssp/howto/use.md)和[右键菜单](https://ukatech.shillest.net/ukadoc-ssp/howto/rclick.md)。宿主菜单提供当前可用的缩放、对话、换装和切换操作，不是 SSP 设置中心的完整复制。`OnMouseUp` 有脚本时不再补发 `OnMouseClick`；右键事件已处理或命中禁用菜单的区域时不打开宿主菜单。选项、锚点和菜单按显示位置命中，不执行链接中的任意系统操作。

本地 `raise` 在脚本到达标签时调用，普通回复在本轮脚本让出执行时替换对话，`\C` 回复按顺序追加。`embed` 保留当前位置和后续脚本，`notify` 不执行普通 `Value`。`ValueNotify` 按受限指令集处理。对方 Ghost 自动转交的 `OnCommunicate` 回复不能关闭收件方；后续嵌套事件也继承这一限制。一次自动事件链有深度上限，避免错误辞书在两个事件间无限递归。单次快照的像素对齐率不能衡量实时播放兼容性。

本地 `open,file` 区分普通文件与程序。文件交给系统默认应用，程序默认只允许当前 Ghost 目录内的目标和已启用的 Linux 等效工具。Linux 支持资源管理器的目录、`/e` 和 `/select`，也能用默认文本编辑器打开记事本指定的文本，或用画图工具打开图片。未知 Windows 选项只在程序权限为 SSP 时交给 Wine。[程序权限和参数示例](usage.md#ghost-启动程序)。

### 静态快照如何选帧

默认取并发 `runonce` 启动过程结束时的画面。`always` 只计算到该时刻，`periodic` 只考虑首轮，区间等待取中点向下取整。显式指定的轨道使用所选 pattern。`--base` 跳过自动启动姿态和默认换装，**并非** SSP 默认离线导出的同义选项。

`render` 和 `preview` 只读 Shell，不启动 SHIORI。`snapshot` 会启动 Ghost，并使用其选定的 Shell 和透明度设置；只想检查美术资源时用前两者。

同一姿势下，画布会给直接引用的换装部件和其他动画帧预留右侧和底部的空间。未穿戴的部件只留透明边距，不显示图案，也不激活它的触碰区域。气球仍以角色底图为定位基准。

PNA 遮罩按左上角对齐，不拉伸。与 PNG 尺寸不同时，超出部分裁掉，未覆盖的像素全透明。SSP 2.9.52 会报告尺寸不符但仍导出画面；YASSP 按相同规则合成，不复现该诊断。若 `seriko.use_self_alpha` 为 `1` 或 `full` 且 PNG 自带 Alpha，则优先使用内嵌通道。

### 引擎与进程边界

控制进程为每个 Ghost 启动独立进程，进程内分开处理渲染和 SHIORI。动态库即使与宿主同位数，也由独立 Wrapper 加载。**进程隔离用于限制崩溃影响，不是权限沙箱。** 只运行可信的 Ghost、模块和外部程序；引擎可能写存档。

- **Windows**：同架构 DLL 使用主程序的 Wrapper 角色；AMD64 和 ARM64 构建另带 `yassp-wrapper-i386.exe` 处理 x86 DLL。系统仍须能运行 x86 程序并提供引擎所需依赖。
- **Linux**：先按 `ghost/master/descript.txt` 的 [`shiori`](https://ukatech.shillest.net/ukadoc-spec/descript/ghost/descript-txt/shiori.md) 定位文件，未指定时才从已知候选中选择。检查实际文件头和架构，不凭后缀判断。若 PE 版本资源的 `ProductName` 对应 YAYA、里々或华和梨，检查该文件同目录的 `libaya5.so`、`libsatori.so` 或 `libshiori.so`。匹配宿主架构的 ELF 走原生 Wrapper；没有匹配项的 i386 DLL 需 Wine 和 i386 Wrapper。原生库选中后若初始化失败，不会自动重启另一份引擎。直接向 `module` 传入库文件可指定确切实现。
- **标准输入输出**：独立的 `shiori_transport` 直接连接引擎子进程。SHIOLINK 使用 `*S:` 回显同步，实验性 [SHIORI-EXE](https://emily.shillest.net/specwiki/?SSP/仕様妄想メモ/SHIORI-EXE) 按函数名和字节数分帧。两者都传递 SHIORI/2.x 或 3.0 报文，复用 `shiori_wire` 方法与版本判定，不套用 DLL Wrapper 或内部 IPC 格式。

**Materia 583 内置的「さくら」**：可直接选择解出的 `ghost/first` 目录。仅对随包的 `first.dll`（F.I.R.S.T. 3.0.661，文件指纹匹配）兼容其启动时的本体名检查，默认用 Shift_JIS 收发对话。无需运行 Materia、改名或修改原 DLL。同名的其他版本不适用。引擎仍会在包内写入存档。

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

[比较规则](../src/surface/compare.zig)：宽高必须相同；逐像素比较解码后的 RGBA，**只有双方 Alpha 都是 0 时忽略该像素的 RGB**。其余通道差 1 也算不同。`different` 是不同像素数，`max_delta` 是最大通道差，`first` 指出首个差异位置。`render --compare` 退出码 `0` 表示一致，`2` 表示尺寸或像素不同，`1` 表示命令出错。PNG 压缩方式、元数据和画布原点不参与比较。结论仅适用于所选样本和帧，不涵盖实时播放或桌面合成。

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
