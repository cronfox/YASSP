# YASSP Baseware 设计评审

## 定位与当前状态

**YASSP 的目标是替代 SSP 的跨平台 Baseware。** 据用户说明，SSP 的全称就是 SakuraScript Player，因此本项目命名为 Yet Another SakuraScript Player；这是命名来由，不表示将产品范围限定为“仅脚本播放器”。

本文按完整 Baseware 的职责评审 Ghost 生命周期、资源管理、引擎交互、输入、安装更新和宿主服务；SakuraScript 解析与执行是其中一部分，而不是从名称中的 “Player” 推导出的产品边界。

[README](../README.md) 写明 “Yet Another SakuraScript Player, will be written in Zig.”。Zig 是实现语言意向，不代表已有实现、已选工具链版本或已经具备跨平台兼容。

评审开始时，仓库只有 README、[BSD 3-Clause LICENSE](../LICENSE)、`.gitignore` 和 Git 元数据，没有可报告的运行实现。当前准备工作包括本评审及按用户要求保存的 [UKADOC 本地副本](reference/ukadoc/INDEX.md)，先固定规范资料，再开展正式实现；不改项目 README、许可证或兄弟项目草案，不实施 SHIORI4，不引入 YASSP 运行依赖。副本包含上游自身的文档工具，但未接入或执行。下文的场景推演和未来验收标准都不是已通过的 Ghost 运行测试。

**跨平台是既定产品目标，用户进一步明确：图形渲染与异形窗口在 Windows、macOS、Linux Wayland、Linux X11 上的实现差异是主要难点。** 这四类桌面都在目标视野中，不等于已经选定支持版本、宿主 ISA、具体桌面/compositor 或各平台落地顺序。[INFERENCE] 跨平台与旧 Ghost 兼容仍同等重要，但应分成两条风险线验证：桌面呈现/输入能力与旧二进制执行能力，不能用其中一条概括全部困难。

**当前功能实现顺序已由用户明确：先保证 Surface 渲染一致，再解决 SakuraScript 解析，最后接入事件触发器等。** 长期兼容边界不是首轮开发的全部前置条件；具体关卡见“后续工作的收敛顺序”。

**i386 存量是旧 Ghost 执行链的独立约束。** 本轮接受用户此前指出的存量观察，不重新普查 DLL 来“确认”它。即使仍在 64 位 Windows，64 位宿主进程也不能直接加载 32 位 DLL，反向亦然；跨位数进程通信则是另一个问题（[Microsoft：Process Interoperability](https://learn.microsoft.com/en-us/windows/win32/winprog64/process-interoperability)）。[INFERENCE] ARM64 等不同指令集宿主还需满足 i386 指令执行条件；IPC 不提供 CPU 指令执行或 OS ABI，Zig 交叉编译宿主也不会重编已有 DLL 及其依赖。下文兼容矩阵中的架构优先顺序用于分析旧二进制，不是功能开发顺序；运行旧 DLL 不是验证 Surface 合成或脚本语法解析的前置条件。

### 证据与决策层级

- **现行规范事实**：以对应 UKADOC 页面及 Microsoft、Apple、Wayland/X.Org 等官方接口/协议文档为依据，在论点旁给链接。规范描述某项契约，不等于 YASSP 已实现，更不等于所有引擎、桌面或 compositor 都提供同样能力。
- **草案主张**：来自相对 YASSP 仓库根目录的 `../shiori/spec/shiori4/` 十份文档；正文用文件名和章节定位。这些是用户的思考材料，不是已被社区采纳的规范。草案中的迁移史、覆盖统计及第三方实现转述不作为独立核实的生态事实。
- **评审建议**：工程推导以 `[INFERENCE]` 标记，说明适用条件，不把候选设计写成现有组件。用户提出的拓扑与优先约束另行注明来源，不能反向归因于草案。
- **尚未选择**：跨平台目标与上述功能顺序已明确；具体 OS 版本、桌面/compositor 范围、宿主架构、各平台落地顺序、旧二进制执行环境、最终拓扑及具体技术栈仍保留为产品决策。不因路线未定而停止需求分析，也不以文档替用户定案。

## 从草案提炼的宿主需求

以下八项是从草案提炼的需求，不是对其解法的接受。**i386 存量执行和跨桌面图形/异形窗口能力是用户另行补充的约束，不来自草案**：更换传输不会让旧 i386 DLL 自动成为宿主架构的可执行物，也不会提供各桌面所需的窗口行为。升级传输不是支持旧 Ghost 的前置条件；这两条风险线在下一节分别讨论。

表中“草案依据”只陈述文本主张；“启示”和“不应承诺”均为 `[INFERENCE]` 评审判断。

| 需求 | 草案依据 | 对 Baseware 的启示 | 不应据此承诺的方案 |
|---|---|---|---|
| 旧内容可观察行为保真 | `axioms.md`“超集公理”“一致性测试”以可观察行为而非线格式定义等价 | 以事件序列、Reference 值及顺序、状态码、脚本副作用和最终可见状态定义兼容基线 | T1/T2/T3 检验草案的新旧路径关系；尤其 T1 的同 Baseware 对照不能独立证明 YASSP 的旧路径与 SSP 一致，也不要求 YASSP 双栈 |
| 界面响应性与耗时计算解耦 | `axioms.md`“背景”；`protocol.md` §5 讨论延迟响应 | 旧 DLL 的同步 `request` 与宿主 UI 是否阻塞是不同问题；耗时调用不能强迫所有窗口事件停顿 | UI 响应不等于引擎已能推送；不据此承诺 JSON-RPC、异步旧 DLL 或 SHIORI4 |
| 事件、再入与演出的顺序可解释 | `protocol.md` §5；`streaming.md` §3 要求脚本串行并允许请求管线化 | 分开描述事件接收、引擎处理、应答到达、脚本执行四种顺序；分析 embed/raise 对当前上下文和引擎状态的影响 | 脚本串行不替代其他顺序保证；不能由响应可关联推出事件并发处理与旧行为等价 |
| 脚本状态与副作用只提交一次 | `streaming.md` §3–5：增量执行、上下文存活、结束语义 | 明确等待、scope、surface、结束及取消的生命周期；新片段只能推进未执行部分，不能重跑已播放声音或已发出的事件 | 不把草案的免 `\C` 会话续接语义施加给现有脚本，也不因保留字符串就声称保留了执行状态 |
| 资源有界与取消有边界 | `framing.md`“帧大小上限”；`protocol.md` §5；`streaming.md` §6 | 输入大小、事件积压、已接收未执行脚本、执行速度是不同资源；取消需区分已提交副作用与尚未执行内容 | 阻塞写管道不自动限制宿主内部队列；不未经事件语义分析就合并或丢弃 `OnSecondChange` 等事件，不照搬草案帧上限作 YASSP 接口 |
| 实例生命周期与故障影响可辨识 | `transport-stdio.md`“进程模型”“生命周期”“退出码约定” | 区分初始化、正常退出、故障、取消与状态恢复；指出在途请求和状态丢失的范围 | 草案采用子进程不等于 YASSP 某个进程拓扑成立；自动重启也不会恢复上一进程的内存状态 |
| 属性访问、能力发现与旧扩展边界清楚 | `protocol.md` §2、§6；`extensions.md` §1–3 | 宿主要知道哪些能力真实可用；属性查询结果与驱动交互的脚本动作需分层，既有扩展需逐项核对 | 不要求新的 initialize 握手、property RPC、订阅协议或结构化 Reference；不把扩展登记表变成实施清单 |
| 来源、信任与数据表示分层 | `mapping.md` §1、§4；`references-schema.md`“split 取值约定”“与 structuredRefs 扩展的对应关系”；`transport-socket.md`“多客户端”“开放问题” | 区分 SenderType（事件来源类别）、SecurityLevel（安全级别）、SecurityOrigin（来源信息）；保留 Reference 顺序、空项和控制字节，脚本 `\1` 不是数据字节 `\x01` | 进程隔离不等于权限沙箱；本地通道不自动授权任意操作；附加结构化字段不能替代原始数据，来源分类也不能冒充授权 |

[INFERENCE] 网络计算、LLM 等只是“结果可能较晚产生”的例子，不构成将 YASSP 定位为 AI 专用前端的理由。`extensions.md` §3.2–3.5 的动态订阅、SAORI 新传输、SakuraScript/2.0 只帮助辨认需求属于哪一层，本轮均不实施、不预留接口；仅运行现有 Ghost 不应以实现 SHIORI4 为门槛。

## 现行生态与兼容边界

### 主要实现难点：画面合成与桌面窗口

[INFERENCE] 用户所说的“图形渲染与异形窗口”需要拆开验证，不能用“图形库支持跨平台”一笔带过：

- **画面合成**：Shell 图层、PNA/alpha、SERIKO、Balloon 文本布局、字体及缩放如何得到正确画面。渲染器能生成透明像素，不等于桌面已按预期显示或路由输入。
- **桌面窗口行为**：无边框和透明外观、局部输入区域/穿透、拖动、位置、层级、焦点、工作区/全屏、多屏与缩放分别受平台契约约束。仅截图正确不能证明这些行为正确。
- **与 Ghost 的语义闭环**：OS 输入区域决定事件是否送到应用，[Shell collision](reference/ukadoc/descript/shell-surfaces/surface-brace/collision-star.md) 决定送达后对应哪个语义区域；二者不应混为一套“透明度判定”。坐标转换、动画轮廓变化和点击回流必须与脚本状态一致。

下表的 API/协议是已核实的公开契约；“边界与验证重点”是 `[INFERENCE]` 评审要求，不是已选后端或支持承诺。

| 桌面环境 | 已核实的契约 | 边界与验证重点 |
|---|---|---|
| Windows | [Win32 Layered Windows](https://learn.microsoft.com/en-us/windows/win32/winmsg/window-features) 支持逐像素 alpha；该类窗口的色键/alpha=0 区域允许鼠标穿过，`WS_EX_TRANSPARENT` 又有整窗穿透语义。窗口 Z-order 与前台激活是不同机制；[Per-monitor DPI](https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows) 仍要求应用处理自绘内容的缩放变化 | 不能把 layered-window 的专有规则推广到任意渲染后端，或直接等同 Shell collision。验证透明洞、半透明边缘、动画轮廓、拖动、不抢焦点、角色/气球层级，以及不同 DPI 屏幕间的文本和事件坐标 |
| macOS | [AppKit 外观文档](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/WinPanel/Tasks/SettingWindowAppearance.html) 提供无边框、非不透明窗口和透明背景；内部 view 保留自身的不透明度。[NSWindow](https://developer.apple.com/documentation/appkit/nswindow) 将外观、窗口管理与输入分别处理，`ignoresMouseEvents` 是整窗鼠标穿透属性 | 不把整窗穿透冒充局部输入命中方案；本轮未核实与 Win32 layered window 相同的逐像素自动穿透契约。验证透明空洞与实体点击、键盘焦点、角色/气球窗口关系、Spaces/全屏和跨屏缩放 |
| Linux / Wayland | [核心协议 `wl_surface.set_input_region`](https://gitlab.freedesktop.org/wayland/wayland/-/raw/main/protocol/wayland.xml) 单独规定 surface-local 的 pointer/touch 输入区域，随 commit 生效，默认及 `NULL` 都是无限区域而非穿透。[标准 xdg-shell](https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/stable/xdg-shell/xdg-shell.xml) 的交互移动依赖用户动作及 serial；compositor 可忽略请求 | 透明像素不会自动产生输入区域。标准 `xdg_toplevel` 没有任意屏幕绝对定位或全局 always-on-top 请求；`set_window_geometry` 不是屏幕定位接口。按实际 compositor/版本/协议验证输入区域更新、拖动、角色与 Balloon 相对布局、层级、工作区和多屏，不能只验证“Wayland 会话能启动” |
| Linux / X11 | [Shape 1.1](https://xorg.freedesktop.org/releases/X11R7.7/doc/xextproto/shape.html) 区分 bounding、clip、input region；[XFixes §8](https://www.x.org/releases/X11R7.7/doc/fixesproto/fixesproto.txt) 提供服务端 region 及窗口 shape 操作。[EWMH](https://specifications.freedesktop.org/wm/latest-single/) 约定 WM/合成管理器相关提示 | 异形 input region 不等于逐像素 alpha 合成，半透明还涉及 compositor；位置、焦点、装饰和层级受 WM 策略影响，`_NET_WM_STATE_ABOVE` 不表示无条件最高。记录 X server/扩展、WM、compositor 组合，验证异形点击、半透明、跨屏、工作区及全屏交互 |

[INFERENCE] Wayland 不是“完全不能异形窗口”，难点是桌面角色所需的窗口角色、位置、输入、层级等能力组合不能仅凭标准 xdg-shell 普遍保证。[wlr-layer-shell](https://gitlab.freedesktop.org/wlroots/wlr-protocols/-/raw/master/unstable/wlr-layer-shell-unstable-v1.xml) 提供另一种 surface role、锚定和层级，但扩展存在不等于所有 compositor 都提供它，也不保证同层排序；本轮不选用它。验证时应记录实际连接的后端和可用扩展，不把 XWayland 路径的成功当作原生 Wayland 证明，也不把一个 compositor 的结果推广为整个 Linux。

**X11 compositor 的优先级：** 用户认为它是透明显示需要面对的环境问题，但不是当前的大障碍。[INFERENCE] 将 compositor 可用性记录为 X11 透明窗口的运行/验证前提即可，不把它升级为 Surface 合成正确性的首要研发关卡。

[INFERENCE] 当前先验证 Surface 渲染结果；上表保留为桌面适配约束，不要求先完成四类桌面的全部窗口行为再开始 Surface 或 SakuraScript 工作。之后声明某个桌面已支持时，仍须用真实窗口验证局部输入、拖动、焦点、层级和多屏等相应行为，不能由合成图像正确替代。A/B 进程与线程切分也不能补出桌面协议缺失的能力或绕过平台 UI 线程约束。


### 旧二进制执行约束：i386 存量

用户指出的 i386 存量是旧 Ghost 执行链的评审起点，不能按 OS 分组后把 CPU 架构问题藏在平台细节中。[INFERENCE] 对这条执行链，应先问“宿主能否执行此 Ghost 实际携带的二进制及其依赖”，再问消息与演出是否一致；这不取代前述跨桌面图形/窗口评审。用户提出的 i386 shim 是两个拓扑都可采用的候选边界，不是已选兼容执行环境；仅替换 SHIORI 主模块，也不自动消除其他 i386 模块的要求。

以下“用户观察或正式契约”列列事实来源；“需要证明的行为”列是 `[INFERENCE]` 验收建议。**当前状态不是支持列表：各项均无 YASSP 实现验证。**

| 兼容维度 | 用户观察或正式契约 | 需要证明的行为 | 当前状态 |
|---|---|---|---|
| CPU 指令集与进程位数 | 用户观察：i386 DLL 存量是旧 Ghost 执行的主要障碍。[Microsoft](https://learn.microsoft.com/en-us/windows/win32/winprog64/process-interoperability) 明确同一 64 位 Windows 下不能在一个进程内混载 32/64 位 DLL，但可跨位数通信 | x86_64 宿主进程面对 i386 DLL 已有加载边界；ARM64 宿主还需提供 i386 指令执行条件。分开证明宿主、加载 DLL 的进程、目标指令集与执行环境；IPC 不替代 CPU 执行或 OS ABI | 用户观察与官方限制已核对；架构/执行路线未选，未验证 |
| 依赖闭包 | [Ghost 文件说明](https://ukatech.shillest.net/ukadoc-spec/manual/ghost.md) 区分 SHIORI、SAORI、可选 translator 和辞书；SAORI 的实际使用由 SHIORI 决定 | SHIORI 可运行还不够：其实际加载的 i386 SAORI、运行库、辅助模块及所需文件/API 也须可用。换成原生 SHIORI 不证明剩余依赖兼容；Baseware 不应被默认要求解释所有辞书和插件语言 | 依赖关系有文档依据；未选样本、未验证闭包 |
| OS/ABI 与运行环境 | [DLL 共通规范](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md) 定义 Windows Global Memory、`load`/`loadu`/`request`/`unload` 与 `__cdecl`；`load` 路径用默认 OEM codepage（日本语环境为 CP932），`loadu` 用 UTF-8 | 在架构条件满足后，再证明调用约定、生命周期、路径编码、内存分配/释放及按长度读写正确。消息格式可解析既不证明 i386 指令能执行，也不证明 Windows ABI 已支持 | 正式契约已核对；无 ABI 或运行环境验证 |
| SHIORI 消息与行为 | [request](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/request.md)、[response](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/response.md)、[capability](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/capability.md)；[事件概述](https://ukatech.shillest.net/ukadoc-spec/memo/shiori-event.md) 解释时间/输入触发 | 分开验证 GET/NOTIFY、Reference 顺序与空值、Charset、状态码、启动/输入时机、能力通知及各 SSP 扩展；来源与安全字段不能互换，ValueNotify 不能当普通 Value | 正式消息契约与说明页已核对；事件/扩展范围未选，未验证 |
| 内容结构与生命周期 | [目录](https://ukatech.shillest.net/ukadoc-spec/manual/directory.md)、[Ghost](https://ukatech.shillest.net/ukadoc-spec/manual/ghost.md)、[Shell](https://ukatech.shillest.net/ukadoc-spec/manual/shell.md)、[Balloon](https://ukatech.shillest.net/ukadoc-spec/manual/balloon.md) 区分三类资源，Shell 从属于 Ghost，Balloon 由 Baseware 统一管理、共享 | 识别和装载资源、创建实例、切换资源、驱动启动/交互/退出；共享 Balloon 资源不等于不同 Ghost 共享可变脚本状态。手工显示一张图不等于加载可运行 Ghost | 资源组织有规范依据；无内容装载或生命周期验证 |
| SakuraScript 解析与执行 | [命令分类](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/index.md)、[转义](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/notes_escape.md)、[寿命](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/notes_lifespan.md) | 处理转义与带引号参数、scope、surface、等待、选择、事件和副作用；状态通常到 `\e` 结束、下次脚本不再保留，例外按具体命令。按命令类别及状态生命周期声明支持，不能只说“支持 SakuraScript” | 语法与生命周期规则已核对；无解析/执行验证 |
| Shell/ Balloon 呈现与输入 | [Shell](https://ukatech.shillest.net/ukadoc-spec/manual/shell.md)、[Balloon](https://ukatech.shillest.net/ukadoc-spec/manual/balloon.md)、[SERIKO](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/surface-brace/introduction_seriko.md)、[碰撞区域](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/surface-brace/collision-star.md)、[OnMouseClick](https://ukatech.shillest.net/ukadoc-spec/list/shiori-event/mouse/OnMouseClick.md) | 图层、透明度、动画、碰撞、文本布局与交互分别验证。OnMouseClick 携带局部坐标、scope、区域和按钮等，且有触发条件；显示结果影响输入，输入又影响 Ghost 行为，不能只验截图，还须结合四类桌面的窗口能力 | 呈现/输入契约已核对；图形后端未选，四类桌面均无 YASSP 实现验证 |
| 外部通信与宿主服务 | [Socket SSTP](https://ukatech.shillest.net/ukadoc-spec/spec/sstp/sstp.md)、[DirectSSTP](https://ukatech.shillest.net/ukadoc-spec/spec/sstp/direct.md)、[属性系统](https://ukatech.shillest.net/ukadoc-spec/list/propertysystem/index.md)、[属性访问说明](https://ukatech.shillest.net/ukadoc-spec/list/propertysystem/property-system/introduction_propertysystem.md)、[执行文件](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-open-file.md) | Socket SSTP 与依赖 Windows 窗口消息/句柄及 FMO 的 DirectSSTP 分开声明；属性读写和事件回流另验。脚本可请求执行文件，必须区分内容播放、宿主服务授权与任意本地代码执行 | 各契约存在且已核对；未选服务范围或安全策略，未验证 |
| 安装与更新 | [安装](https://ukatech.shillest.net/ukadoc-spec/manual/install.md)、[网络更新](https://ukatech.shillest.net/ukadoc-spec/manual/update.md) 描述 NAR/ZIP、install.txt、追加资源、更新清单与删除文件 | 已解压目录可读、NAR 安装、追加 Shell/Balloon/补充包、网络更新、删除旧文件是不同能力；逐项证明文件和用户数据的结果，不能由“能演示 Ghost”推出完整内容管理兼容 | 内容管理契约已核对；无安装/更新验证 |

### 三个容易误判的契约边界

1. **NOTIFY 与 ValueNotify。** [request](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/request.md) 明确 NOTIFY 应答中的普通 `Value` 被忽略；同一事件 ID 仍可能以 GET 或 NOTIFY 发出。[response](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/response.md) 则把 `ValueNotify` 定为 SSP 的实验性受限标签副通道：可在 NOTIFY 下执行，GET 下先于 Value 执行，但普通文字及白名单以外的标签全部忽略。白名单包括 sound、trayicon/trayballoon 设置、raise/notify 系列、timerraiseother/timerraiseplugin，以及文档注明版本后加入的 get/set property；它不是任意脚本输出。通俗[事件说明页](https://ukatech.shillest.net/ukadoc-spec/memo/shiori-event.md) 自称并非严谨规格，不能用其中“NOTIFY 不产生动作”的概括覆盖更具体的 response 规范。[INFERENCE] 把这些内容统一送入通用脚本执行器而不保留限制，会改变可观察行为。
2. **消息数据与 DLL 内存。** [DLL 规范](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md) 要求宿主侧以 GlobalAlloc/GMEM_FIXED 分配输入、模块按 len 读取后 GlobalFree；模块另行分配返回数据，调用方用毕释放。输入不保证 NUL 终止，不能以字符串终止符代替长度。[INFERENCE] 桥接必须让这些 ABI 责任留在真正加载 DLL 的进程，跨进程传递的是数据与调用结果的语义，不能把原指针/内存句柄数值当成另一地址空间可用的参数。
3. **服务能力与授权。** [执行文件命令](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/open/bang-open-file.md) 明确允许指定文件/可执行文件和路径；[request](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/request.md) 又明确 SenderType 与 SecurityLevel 是不同概念。[INFERENCE] 本地来源、进程隔离、BSD 许可证或采用新协议，都不是任意操作已被授权的充分条件。本文的职责分离不是权限沙箱，更不承诺安全地执行任意不可信 Ghost。

[INFERENCE] 建议今后的兼容声明逐项交代：**宿主 ISA/进程位数；引擎及依赖的二进制架构；OS/执行环境；实际验证的引擎与依赖闭包；资源/脚本子集；事件、扩展及可观察差异**。不发布虚构兼容百分比或“全部 SSP 兼容”。本轮没有决定 SHIORI/2.x、特定引擎版本或全部 SSP 扩展的支持范围。

## 多进程与双线程候选评审

### 4.1 两个候选，而不是叠加所有边界

用户的原始首选候选 **A** 是“总控 + 每 Ghost 运行/绘图双进程”，允许评审调整边界。原图列出三条引擎路径，文字补充了独立绘图进程；二者应合并理解，不能把图中未画绘图进程视为相互矛盾。后来提出的 **B** 则以 Ghost 进程内的 Ghost/演出双线程**替代**独立绘图进程，不是额外叠加它。以下重绘自包含，不依赖会话中的原始图片。

```mermaid
flowchart TB
  subgraph A["候选 A：每 Ghost 运行 / 绘图双进程"]
    direction TB
    AM["进程：总控 A"]
    subgraph AI["Ghost 实例 1..G：每实例重复此组"]
      direction TB
      subgraph AG["进程：Ghost 运行"]
        AH["职责：SHIORI 交互协调"]
        AD[["模块：匹配 ISA / 位数 / OS ABI 的 DLL"]]
        AH -. 控制 / 脚本 .-> AD
      end
      AR["进程：独立绘图与窗口"]
      AS["SakuraScript 权威状态待比较：运行进程或绘图进程"]
      AE["进程：独立 STDIO SHIORI"]
      subgraph AX["进程：按需 i386 shim"]
        AB["职责：桥接调用"]
        AL[["模块：旧 i386 DLL"]]
        AB -->|控制 / 脚本| AL
      end
      AH -->|脚本 / 呈现| AR
      AR -->|输入 / 完成 / 事件| AH
      AH -. 控制 / 脚本 .-> AE
      AH -. 控制 / 脚本 .-> AB
    end
    AM -->|实例控制| AH
    AM -->|实例控制| AR
  end
  subgraph B["候选 B：每 Ghost 单进程双线程，无独立绘图进程"]
    direction TB
    BM["进程：总控 B"]
    subgraph BI["Ghost 实例 1..G：每实例重复此组"]
      direction TB
      subgraph BG["进程：Ghost"]
        BH("线程：Ghost — SHIORI 交互")
        BR("线程：演出 — 脚本上下文 / 窗口 / 绘图")
        BD[["模块：匹配 ISA / 位数 / OS ABI 的 DLL"]]
        BH -->|脚本| BR
        BR -->|输入 / 完成 / 事件| BH
        BH -. 控制 / 脚本 .-> BD
      end
      BE["进程：独立 STDIO SHIORI"]
      subgraph BX["进程：按需 i386 shim"]
        BB["职责：桥接调用"]
        BL[["模块：旧 i386 DLL"]]
        BB -->|控制 / 脚本| BL
      end
      BH -. 控制 / 脚本 .-> BE
      BH -. 控制 / 脚本 .-> BB
    end
    BM -->|实例控制| BH
  end
```

**图例与读法：** 标“进程”的矩形/容器是进程边界；圆角节点是内部线程；双边框节点是已加载模块，**DLL 框不计独立进程**。其余节点是职责或状态注记，实例分组不是进程。每个候选中的三条虚线是**每实例互斥的引擎接入候选**：进程内 DLL、独立 STDIO 引擎、i386 shim；不同 Ghost 可选择不同路径，不要求三者同时存在。箭头仅表示交互语义，调用应答可沿相应边返回，不规定消息 schema。一个 Ghost 的多个 scope/窗口不各生成一组进程；例如 [`\_s`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/wait/_s.md) 可使消息在两气球同时显示，这仍是脚本演出行为，不是进程数量规则。

[INFERENCE] 总控的评审基线是**实例生命周期和跨 Ghost 协调**，不是每帧、每字符或每次 SHIORI 请求的中转站。事件、脚本、输入与完成信息在各 Ghost 实例的职责之间闭环。A 中传到绘图侧的是脚本还是呈现操作，取决于下表的状态归属；本图不预先定案。

用户原图的 `SHIORI-EXE/SHIOLINK/JsonRPC?` 是未选传输标注，本轮未核实这些标注对应的规范或兼容性，不选定它们。**STDIO 只说明通道，不是 SHIORI4 的同义词。** i386 shim 则是跨架构 DLL 调用桥，与草案 `mapping.md` §5 在 SHIORI/3.0 与草案新协议间转换的 shim 不是同一承诺。A、B 的旧 DLL 路径和跨位数桥接讨论都可保持现有 SHIORI/3.0 契约，不要求引入 SHIORI4 adapter、协议 shim 或 JSON-RPC 框架。

[INFERENCE] 图中的 DLL 直载以 ISA、进程位数和 OS ABI 匹配为条件；i386 shim 本身仍需可执行旧 DLL 及依赖的环境，不能靠“shim”这个名称绕过 ARM64 上的指令执行问题。依照前节的 [DLL 内存契约](https://ukatech.shillest.net/ukadoc-spec/spec/dll.md)，`load`/`loadu`/`request`/`unload` 及 GlobalAlloc/GlobalFree 责任留在实际装载 DLL 的进程（直载时是 Ghost 运行进程，桥接时是 shim）；原指针/内存句柄不能直接跨地址空间使用。本轮只确定要评审的语义边界，不设计桥接线格式或实现桥。

### 4.2 脚本状态所有权与线程职责

**A-G 与 A-R 是同一 A 拓扑的两种状态放置，不是第三种进程拓扑。** 下表是 `[INFERENCE]` 设计比较，不是实现现状。每种放置均只允许**一个权威脚本上下文**；绘图副本、引擎看到的属性与输入事件不能各自独立改写 scope、脚本位置和等待状态。

| 评审项 | A-G：运行进程执行脚本 | A-R：绘图进程执行脚本 | B：Ghost 进程内演出线程执行脚本 |
|---|---|---|---|
| 权威脚本上下文 | 运行进程持有解析位置、scope、等待、脚本状态；绘图侧消费呈现操作 | 绘图进程持有完整脚本上下文；运行进程负责引擎交互 | 演出线程持有完整脚本上下文；Ghost 线程负责引擎交互 |
| SHIORI 调用序列 | 运行进程的单一责任方协调生命周期与 request；脚本在同进程不代表可并发重入 DLL | 运行进程统一协调；绘图进程的事件回流须经它 | Ghost 线程统一协调；演出线程不得绕过它并发调用 DLL |
| 等待与输入事件循环 | 等待状态在运行侧，输入从绘图侧回流；慢 request 不应阻断绘图侧窗口循环，运行侧调度方式仍待验证 | 等待与窗口输入在绘图侧；等待引擎结果时保留上下文并继续必要的窗口处理 | 等待与窗口循环在演出侧，耗时 SHIORI 在 Ghost 线程；两者不能以相互等待把整条演出循环堵住 |
| scope/气球/字体/表面同步 | 运行侧权威变化要有序反映到绘图侧；绘图本地动画状态和呈现进度需回报，不能各改一份 | 脚本变化与绘图在同进程；运行侧查询到的演出状态仍需有明确时点 | 脚本变化与绘图同属演出侧；共享地址空间不免除状态读写顺序和线程同步 |
| embed/raise 回流 | 脚本执行器向同进程的 SHIORI 协调方发事件；返回内容如何接续依具体标签，不由绘图侧另开脚本 | 绘图侧把事件送回运行侧；embed 返回后在原上下文续行 | 演出线程把事件交给 Ghost 线程；embed 结果回到原上下文，不能变成另一次独立播放 |
| 属性读取与演出完成信息 | 脚本逻辑状态可在运行侧取得，但实际布局、输入和完成信息来自绘图侧 | 演出相关属性与完成信息来自绘图侧，运行侧不能把“已发送脚本”当“已演出完成” | 从演出线程取得对应时点的属性/完成信息；不能从 Ghost 线程任意读半更新状态 |
| 崩溃后的权威状态丢失范围 | 运行进程崩溃丢脚本上下文，直载引擎也丢；绘图进程崩溃丢窗口及其本地呈现状态 | 绘图进程崩溃丢脚本上下文和窗口；运行进程崩溃丢引擎/交互状态，即使脚本上下文还活着也不完整 | Ghost 进程崩溃同时丢脚本、窗口和进程内引擎状态；线程之间没有进程级故障隔离 |
| 跨越的通信边界 | 呈现操作与输入/属性/完成跨运行—绘图进程；可选引擎路径另跨进程 | 脚本及 embed/raise/属性事件、完成信息跨运行—绘图进程；可选引擎路径另跨进程 | 引擎与演出跨线程；仅选 STDIO 或 shim 时另跨引擎进程边界 |

[INFERENCE] **每实例由单一责任方串行协调 SHIORI 生命周期和 request** 是保守基线，不因加线程就假定旧 DLL 支持并发请求。演出触发新事件的“再入”不等于允许并发进入一个尚未返回的 DLL 调用。耗时 request 可以使依赖其结果的脚本等待，但不能要求所有窗口输入、本地动画和已有演出都随之停顿；“能接收输入”与“引擎已经处理该输入”须分别描述。A-G 尤其需验证运行侧的脚本调度不会被同步调用结构不必要地封死；不能仅凭另有绘图进程就声称调度问题已解决。

“演出线程”是用户“绘图线程（处理 SakuraScript）”的工作名，不表示可以在任意后台线程调用图形 API。[Win32 消息队列文档](https://learn.microsoft.com/en-us/windows/win32/winmsg/about-messages-and-message-queues) 要求创建窗口的线程处理其消息；当前 [AppKit NSWindow](https://developer.apple.com/documentation/appkit/nswindow) 声明为 `@MainActor`。[INFERENCE] 若采用 AppKit 路线，B 可由 Ghost 进程主线程承担演出/UI、另一线程承担 SHIORI；Win32 路线也要持续运行窗口所属线程的消息循环。A 的独立绘图进程同样须满足所选后端约束。这里不选择图形库、线程 API 或具体线程亲和性实现；两线程或两进程都不自动证明桌面窗口行为正确。线程可分担阻塞工作，却不会隔离访问违规或进程级崩溃。

### 4.3 用现行脚本行为检查切分

以下是文档层的语义推演，**不是执行结果或新的脚本规范**。来源规则与 `[INFERENCE]` 架构要求分开列出。

1. **embed：`前\![embed,OnEmbedTest]后\e`，事件返回 `中`。** [embed 规范](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/event/bang-embed-r0-r1-r2.md) 要求在当前位置调用事件、用结果替换该标签并继续执行；与 [raise](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/event/bang-raise-r0-r1-r2.md) 的事件触发不同，embed 的返回内容属于同一脚本，字体等上下文仍延续。
   - [INFERENCE] 预期连续得到“前中后”，不能另开脚本、重置上下文或重播“前”。A-G 在运行侧暂停当前位置并协调事件，再向绘图侧提交后续呈现；A-R 在绘图侧保留当前位置，经运行进程取得结果；B 在演出线程保留当前位置，经 Ghost 线程取得结果。走 STDIO/shim 时只增加引擎调用边界，不改变该脚本契约。
   - [INFERENCE] 若 SHIORI 协调方发送脚本后同步等待“整段演出完成”，而脚本走到 embed 又等待同一协调方处理事件，就形成循环等待；跨进程和跨线程都可能如此。A-G 还要检查同进程调用栈/资源占用是否挡住事件回流。约束是：**不能跨耗时调用持有对方继续执行所必需的资源，也不能用等待整段演出完成封住其事件服务责任**；这里不选锁或队列实现。
2. **毫秒等待：`前\_w[1000]后\e`，等待期间发生窗口输入。** [`\_w`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/wait/_w.md) 的单位是毫秒。
   - [INFERENCE] 这里暂停的是脚本续行，不是窗口事件循环。A-G 的等待由运行侧持有，绘图侧仍接收输入并回流；A-R 的绘图侧在保存等待状态的同时处理窗口事件；B 的演出线程同样须继续窗口循环，而 Ghost 线程可处理已获调度的 SHIORI 工作。把整条窗口/演出线程 `sleep` 一秒会把“脚本等待”错误实现成“输入冻结”。新输入是否打断、排队或触发脚本，应按相应事件/模式另行判断，不能为响应性擅改旧顺序。
3. **点击等待：`\1文字\x续文\e`。** [`\x`](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/wait/x.md) 要求点击后 scope 回到 0，并解除 `\f` 字体装饰效果；只在 `\e` 解除的其他效果继续，故点击不是整段脚本结束（另见[状态寿命](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/notes_lifespan.md)）。
   - [INFERENCE] “文字”在 scope 1，点击后“续文”在 scope 0。A-G 的绘图侧报告点击，由运行侧权威上下文完成复位及续行，并有序反映到呈现；A-R 由绘图侧权威上下文处理；B 由演出线程处理。不能让输入侧只改当前窗口、脚本侧仍保留旧 scope，也不能把 `\x` 的复位扩大成所有状态清空。
   - [SERIKO 规范](https://ukatech.shillest.net/ukadoc-spec/descript/shell-surfaces/surface-brace/introduction_seriko.md) 独立规定动画触发、帧等待间隔以及不同动画的异步起止。[INFERENCE] A 的绘图侧、B 的演出侧应能按本地时间线推进动画，不要求总控或 SHIORI 线程逐帧发命令；脚本等待也不应被误当成所有动画停止的通用指令。


### 4.4 故障域与恢复边界

[INFERENCE] **进程比线程多购买的是更细的故障域，不是天然更快或自动安全。** 以下按“停止的是谁”推演；独立地址空间只是局部隔离，不能承诺隔离 OS、驱动或共享外部服务故障。

- **绘图进程或演出线程停止。** A 的绘图故障可与运行进程分开，故引擎可能还活着，但窗口输入/呈现已不可用；A-R 还会丢掉权威脚本上下文。A-G 即使保留脚本上下文，也只有在持有可重建的可见状态、所需资源和动画/布局状态时才有重建绘图的条件。B 的演出线程若只是阻塞，Ghost 线程可能仍运行；若引发进程级崩溃，则同 Ghost 的两个线程一起失效。
- **SHIORI 调用挂起或直载 DLL 崩溃。** 调用挂起时，A 的绘图进程、B 的演出线程应仍能处理不依赖返回值的窗口工作；需引擎应答的事件只能等待其处理，不能假称已经完成。直载 DLL 的访问违规/进程级崩溃影响实际装载它的 Ghost 进程：A 的绘图进程可能存活，B 的窗口与脚本则同处故障域。A 中存活的窗口不意味着 Ghost 已恢复正常交互。
- **独立 STDIO 引擎或 i386 shim 停止。** 上游进程可以存活，但在途请求会失败，引擎的内存状态已丢失；shim 内 DLL 崩溃不因此变成无损失败。草案 `transport-stdio.md`“退出码约定”也承认重启只能重建 load/initialize 可恢复的状态。[INFERENCE] 重新启动进程不证明能透明恢复辞书状态、在途事件或用户交互，不许诺自动重启。
- **Ghost 运行进程停止。** A 失去该实例的 SHIORI 协调，A-G 同时丢脚本上下文；独立绘图、STDIO 引擎或 shim 是否随之退出，取决于未来的生命周期策略，不能留下“活着即健康”的孤立角色。B 则失去整个实例的双线程宿主。其他 Ghost 不共享该地址空间这一点有助于限制直接内存故障，但全局资源和跨 Ghost 协调的结果仍需另验。
- **总控停止。** 所有实例的统一管理及跨 Ghost 协调受影响。子进程是退出还是继续、已存在窗口还能做什么，依进程监管和通道断开策略而定；当前没有选定，不能承诺整个系统继续可用或必然一起退出。

[INFERENCE] 绘图重建必须从**仍可信的权威状态**恢复可见结果，而不是从头重播脚本；重播可能再次发声、执行文件或发送事件。A-R 或 B 丢掉权威上下文后，仅凭引擎存活、保留脚本文本或最后一张图，不能推导出已提交副作用、等待位置与后续状态。这里列出恢复的必要条件，不选择继续、终止、重启或持久化恢复政策。

### 4.5 资源代价与条件性建议

只按用户图中的角色计数，G 为 Ghost 实例数，I 为额外 i386 shim 进程数，E 为额外 STDIO 引擎进程数；I、E 按实际选用的路径计算，不是每个 Ghost 同时必需。兼容执行环境内部可能另有进程，本表不作承诺，也不把 DLL 或 scope/窗口计为进程。

| 候选 | 角色范围内的进程总数 |
|---|---|
| A：每 Ghost 运行/绘图双进程 | `1 + 2G + I + E` |
| B：每 Ghost 单进程双线程 | `1 + G + I + E` |

[INFERENCE] A 的额外代价包括进程启动与监管、跨进程 IPC/同步，以及可能重复的字体、纹理、GPU 上下文和缓存；具体重复程度取决于后端与资源组织，不能从进程数推出内存倍数。B 少一道独立边界，但同进程共享状态、线程同步与竞争仍有成本，也要处理图形后端的线程要求。i386 shim 与独立引擎的启动、通信、编码/ABI 转换成本则应按实际路径分别测量。

[INFERENCE] 未来测量应记录同时启动/常驻的 Ghost 数、素材与动画规模、消息频率及慢 request 工作负载，对比启动时间、输入响应、演出停顿、IPC 数据量、内存和 GPU 资源占用；同时观察点击等待、embed 回流和故障时的结果。本轮没有实现或基准，不能虚构内存、延迟、吞吐数值，也不能以“进程更多”断言会慢多少。

[INFERENCE] 建议实际绘图侧拥有本地动画与布局调度，不把每字符/每帧图像复制跨进程当作默认路径；A-G 仍须保持脚本权威变化与呈现提交的顺序。减少 IPC 不能以改变脚本可观察顺序为代价；共享内存、零拷贝或其他优化均未选定。

**条件性结论 `[INFERENCE]`：若每 Ghost 级故障隔离已足够，且目标桌面的窗口角色与 UI 线程契约可满足，B 减少独立边界，值得作为复杂度较低的验证候选；只有明确需要绘图故障独立隔离等收益时，A 的额外边界才有充分理由继续固化。** 这不是无测量的性能结论，也不推翻用户把 A 作为首选候选的定位。A/B 和 A 的脚本归属均保留为未决；应以桌面窗口能力、语义场景、故障目标与实测成本作选择，而不是只数线程或进程。

## 草案仍需论证的问题

[INFERENCE] 草案值得保留的是**可观察行为保真、传输/语义分层、能力边界与副作用生命周期意识**。下面只评审会影响宿主设计的承诺缺口，不逐行修订草案，不制定新线格式，也不采用未独立核实的迁移史、全面枚举统计或第三方实现断言。重新读取的版本中，下述缺口仍然存在。

### 5.1 不只是换传输就能证明等价

- **文本证据：** `protocol.md` §5 允许在途请求、内部排队或并发处理，并以 id 关联乱序响应；`transport-stdio.md`“并发”却要求 SHIORI 按到达顺序处理。`streaming.md` §3 将各输出源按到达顺序汇入串行脚本流。`axioms.md`“一致性测试”T1 则在同一 Baseware 内，以旧路径为金标比较新路径。
- **尚不能成立的结论 `[INFERENCE]`：** 请求并发、响应可关联与脚本串行不能单独证明事件对引擎状态的读写等价；按序接收不等于按序处理，更不等于按序完成。两个路径共享同一个宿主偏差，也可能通过 T1，故 T1 不是独立的 SSP 兼容证明。
- **对 YASSP 的影响 `[INFERENCE]`：** 保留四种顺序的区别，以现行契约和实际对照定义可观察行为，不把 weak serial 或草案的管线化直接变成 YASSP 调度模型；不据此放宽旧 DLL 调用序列。

### 5.2 ValueNotify 的限制未随映射保留

- **文本证据：** `mapping.md` §2、§5 与 `streaming.md` §1 将 ValueNotify 对应为响应前的通用输出 chunk，强调先于 Value、含 NOTIFY 的执行时机；而 [UKADOC response](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/response.md) 明列受限标签白名单，其他标签及普通文字全部忽略。
- **尚不能成立的结论 `[INFERENCE]`：** 这些映射段落没有写明如何保留该限制。仅保证“先执行”不等于保留“哪些内容可以执行”；因此还不能宣称映射语义等价。NOTIFY 的普通 Value 也不能因统一输出模型而获得执行权（[request](https://ukatech.shillest.net/ukadoc-spec/spec/shiori3/request.md)）。
- **对 YASSP 的影响 `[INFERENCE]`：** 兼容目标应保留受限副通道和普通脚本的区别，不用通用 chunk 假设覆盖既有扩展。本轮只指出承诺缺口，不替草案设计过滤或映射补丁。

### 5.3 增量输出的分层与上下文边界不完整

- **文本证据：** `framing.md`“帧与消息一一对应”“编码与字节记法”要求每帧都是完整、合法的 UTF-8 JSON 对象，并在“解析规则”允许传输读取遇到半包；`streaming.md` §3 却允许 script chunk 在 UTF-8 多字节序列中间切分。其 §2 允许 session 号结束后复用，§6 允许忽略取消后的迟到 chunk；§4–5 又定义免 `\C` 续接和同一 session 内 `\e` 之后的新脚本上下文。
- **尚不能成立的结论 `[INFERENCE]`：** 一个 UTF-8 字符分在两次**传输读取片段**中，可以先收齐完整帧再解码；把同一字符的**原始 UTF-8 字节**分别塞进两个独立 JSON `script` 字符串，则各片段本身不构成合法 UTF-8 字符串，不能靠执行层“以后再拼”满足每帧契约。这是两个不同层次的切分问题。即使只在代码点之间切分，也没有自动解决字素、半个脚本标签、等待状态或副作用提交问题。
- **对 YASSP 的影响 `[INFERENCE]`：** 要分开推理接收字节、完整消息、解析状态与已提交演出。session 复用时如何排除旧会话的迟到内容、`\C`/`\e` 如何对应现有[状态寿命](https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/notes_lifespan.md)、结束/取消如何处理未执行片段仍待论证；“已收到”不等于“已执行”（`streaming.md` §2 的异常描述与“开放问题”也未统一这一边界）。不把这些会话规则写成旧脚本的新语义，不用重播补偿不明确的提交边界。

### 5.4 退出路径尚未统一

- **文本证据：** `protocol.md` §7 已定义 `$/terminate`，要求主动拆除不等 EOF；`transport-stdio.md`“生命周期”“退出码约定”一方面将 stdin EOF 定为灾难性条件和非零退出，另一方面又说宿主关闭 stdin 时应干净退出，开放问题仍称 EOF 是唯一关闭信号。
- **尚不能成立的结论 `[INFERENCE]`：** 主动关闭、通道消失、崩溃与正常退出的判别尚有冲突；不能只凭某一种 EOF/退出码就得到统一生命周期，更不能据此保证可靠恢复。
- **对 YASSP 的影响 `[INFERENCE]`：** 实例退出、取消、故障与状态恢复要分别评审；不要把草案的退出路径或自动重启可能性当作已成立的恢复策略。本轮不统一或修订这些路径。

### 5.5 背压、隔离与授权不是同一件事

- **文本证据：** `streaming.md` §6 要求阻塞写，`transport-stdio.md`“背压”要求宿主持续排空 stdout；`transport-socket.md`“多客户端”允许只读观察者，“端口与命名空间约定”及“开放问题”仍未确定连接权限。该文件的 ninix-kagari 附录自述相关结论来自实现代码。
- **尚不能成立的结论 `[INFERENCE]`：** 管道写入受阻并不意味着宿主已接收、待执行的队列有上限；持续接收但缓慢演出仍可能积压。只读观察者仍可能看到敏感内容，本地连接和进程隔离也不是认证、隐私或授权证明。草案附录是对第三方实现的转述，不是已核实的官方 Unix 规范。
- **对 YASSP 的影响 `[INFERENCE]`：** 分别评审输入/事件/待执行内容的资源边界、故障域及宿主服务授权；不以随意丢弃 `OnSecondChange` 等事件换取有界，也不把草案附录当实现蓝图。本轮未读取 ninix-kagari 源码，不采用其具体数据结构、命名、互斥或发现实现。

## 后续工作的收敛顺序

**前置资料固化已完成**：[UKADOC 离线入口](reference/ukadoc/INDEX.md) 与[固定版本记录](reference/ukadoc-source.json) 已保存。正式实施先以该副本为规范查阅基线；升级资料时明确更换提交并核对契约差异，不无记录地滚动到上游最新版本。

以下前三步的**先后顺序来自用户**，可观察完成标准是 `[INFERENCE]` 评审建议；**本轮只调整评审，不执行项目实现**。先把给定资源和状态画对，再把脚本文本解析对，最后接入事件驱动与交互闭环，不以前置解决全部桌面差异或 i386 执行环境为门槛。

| 关卡 | 可观察完成标准 | 不能由此推出 |
|---|---|---|
| 1. Surface 渲染一致性 | 依据 [Shell](reference/ukadoc/manual/shell.md)、[element 合成](reference/ukadoc/descript/shell-surfaces/surface-brace/element-star.md)、[自身 alpha 设置](reference/ukadoc/descript/shell/descript-txt/seriko.use_self_alpha.md) 和 [SERIKO](reference/ukadoc/descript/shell-surfaces/surface-brace/introduction_seriko.md)，固定资源、surface/动画帧及缩放条件，核对透明色/PNA/自身 alpha、element 替换与层叠顺序、绘制方法、坐标边界和动画帧合成。以规范和明确版本的 SSP 对照结果建立基线，并比较各已实现后端的同一输入；可直接指定 surface/帧来验证真实合成路径，不依赖 SakuraScript 或 SHIORI | 能显示一张 PNG 不等于 Surface 兼容；仅各后端彼此相同也可能是共同偏差，必须有规范/SSP 对照。帧画对不证明触发时机、窗口交互或未验证平台已正确 |
| 2. SakuraScript 解析 | 按[转义与参数规则](reference/ukadoc/list/sakura-script/notes_escape.md) 正确识别文本、命令、参数边界及顺序，包括反斜杠转义、带逗号的引号参数和参数内引号。用固定脚本核对解析结果，不依赖真实 Ghost 或事件源；解析本身不触发绘图、等待或 SHIORI 调用 | 解析成功不等于脚本已经执行；识别 surface、等待或事件命令不证明其状态变化与副作用正确，也不预选具体解析器数据结构 |
| 3. 事件触发器与演出闭环 | 在解析结果与命令执行已接通渲染后，接入输入、定时、生命周期和脚本产生的事件；按对应规范核对触发条件、Reference、scope 与碰撞区域，例如 [OnMouseClick](reference/ukadoc/list/shiori-event/mouse/OnMouseClick.md)。联调事件、SHIORI 应答和脚本回流，以 embed、等待期间输入及点击续行检查上下文、事件次序和副作用只提交一次 | 只识别 `raise`/`embed` 标签不证明正确触发事件；Surface 动画的帧推进不等于逐帧发 SHIORI 事件；固定脚本演示不证明真实 Ghost 或 i386 依赖可运行 |

[INFERENCE] **解析、执行、触发不能混为一层。** 脚本执行仍需承担 scope、surface、等待、选择及结束状态推进，在第二步与第三步联调之间落实；不能把执行副作用塞进解析器，也不能省略执行层。SERIKO 的帧绘制与启动条件同样要分开：第一步可确定性地驱动帧合成，完整触发/调度行为之后再联调，不以此宣称全部动画语义已完成。

这三步规定当前功能工作的先后，不缩减最终 Baseware 目标。后续仍须在所声明的具体桌面上验证透明空洞/实体点击、角色/气球布局、拖动、焦点、跨屏缩放与工作区/全屏行为；一个 compositor 或 XWayland 的结果不能代表其他桌面或原生 Wayland。真实 Ghost 验证仍须使用有授权的样本，记录宿主 ISA/位数、执行环境、i386 SHIORI/SAORI 等实际依赖闭包，并观察启动、交互、应答与退出。资源切换、安装更新、外部通信、宿主服务以及选定拓扑的故障域与资源成本，也仍需分别验证，不能由前三步通过直接推出。

**实现 SHIORI4 不是任何关卡或前置条件。** 这些关卡不要求新增传输、协议 shim、JSON-RPC 框架或未来接口占位；A/B 与 i386 shim 的研究可以围绕现有 SHIORI/3.0 契约开展。真正实施前须另定范围，本评审不授予或暗示运行代码改动。


## 尚未选择的产品路线

以下决定均由用户保留，本评审仅比较与提出有条件建议：

- **具体宿主架构、OS/桌面版本及平台落地顺序**：跨平台目标、四类桌面范围及“Surface → SakuraScript 解析 → 事件触发器”的功能顺序已明确；宿主 ISA/进程位数、系统版本、桌面/compositor 支持矩阵、i386 执行条件和首发平台顺序未选。
- **A/B 最终拓扑及 A 的脚本状态归属**：A-G 与 A-R 的权衡仍开放；B 不额外保留独立绘图进程。
- **i386 shim 所需执行环境、依赖闭包与具体通信方式**：不选择 Wine、CPU 模拟/翻译器或其他二进制执行环境；不制定桥接线格式。
- **首个引擎/样本集和 SSP 扩展范围**：不决定 SHIORI/2.x、特定引擎版本、全部扩展或辞书语言实现范围。

图形库与各桌面后端、IPC、队列/锁、共享内存、Zig 版本及故障恢复政策也未选择；平台缺失能力如何取舍同样尚未定案，不能默默降低行为目标。语言意向、公开第三方方案和架构示意都不能代替这些决定。


## 许可证与资料来源

### 许可证边界

仓库继续采用现有 [BSD 3-Clause License](../LICENSE)，本轮不改其条款。ninix-kagari 在固定提交 `c0403ae27a3904a45927b705b1ece7a6d80beec1` 的 [README 授权声明](https://github.com/Tatakinov/ninix-kagari/blob/c0403ae27a3904a45927b705b1ece7a6d80beec1/README.md#license) 明写 GNU GPL “version 2”，没有 or-later 授权语句，[COPYING](https://github.com/Tatakinov/ninix-kagari/blob/c0403ae27a3904a45927b705b1ece7a6d80beec1/COPYING) 为 GPLv2 正文。本次只核对项目声明，未审计每个文件或依赖的独立授权。

既定工程约束仍是**独立依据公开规范实现，不直接使用、复制、翻译或移植 ninix-kagari 实现代码**；换成 Zig 或拆分进程不是许可证转换，也不提供免除 GPL 义务的法律保证。本轮只读取其项目元数据、README 和 COPYING，未读取实现源码、未克隆实现库，不采用草案附录转述的具体数据结构、命名、互斥和发现实现细节。未来选择任何第三方库仍须分别核查授权；“某 GPL 应用使用了某图形库”不能替代对该库自身许可的核查。

**UKADOC 署名：UKADOC project。** 本文对现行规范的中文释义、必要引用及相关行为例子，依据 [UKADOC](https://ukatech.shillest.net/ukadoc-spec/INDEX.md) 对应原文整理、概括或改编，具体页面已在论点旁链接；并非官方中文译文。评审正文以原创分析和简短必要引用为主，完整原文另行保存在下述副本。上游 [README](reference/ukadoc/README.md) 明确仓库内容（含文档及 scripts 程序）采用 [CC BY 4.0](reference/ukadoc/LICENSE)；本地副本保留这一授权和署名，不改套项目的 BSD 许可证。

### ninix-kagari 的公开图形线索

[固定提交 README](https://github.com/Tatakinov/ninix-kagari/blob/c0403ae27a3904a45927b705b1ece7a6d80beec1/README.md) 确实提供 Linux 图形方案的线索：列出 `ruby-gtk4` 等依赖，并要求 X11 环境启动 compositor 才有透明效果。作者说明默认仅在活动显示器显示，多屏选项可能在许多 Wayland compositors 上失效，且结果会随 compositor 更新而变化。这些是作者公开的支持/限制声明，不是本轮实测；不能据此宣称所有原生 Wayland、X11 或多屏行为已统一解决。

[INFERENCE] 可借鉴的是这些公开需求和失败边界，并据公开 GTK/平台接口文档独立研究；不能拿 GPL 实现代码作 BSD 项目的移植模板，也不因看到 GTK4 依赖就选择 GTK4 为 YASSP 后端。该项目存在某种 Linux 路径，与 YASSP 需要满足 Windows/macOS/Wayland/X11 四类桌面的行为目标，是不同层次的结论。

### UKADOC 本地基线

- **位置与范围**：[`docs/reference/ukadoc/`](reference/ukadoc/INDEX.md) 是官方 [`ukatech/ukadoc-spec`](https://github.com/ukatech/ukadoc-spec) 的完整固定提交源码树，含 Markdown、图片、索引、迁移映射、许可证及上游文档工具；不是 submodule，也不依赖再次联网才能取得正文。不包含 Git 历史、生成后的站点或另行托管的外链资料。
- **版本与完整性**：固定提交为 `c9a8add34da06efb996e7b62b0fd1a9fd18832cc`。[来源记录](reference/ukadoc-source.json) 保存上游 URL、提交时间、取得时间、归档 SHA-256、Git tree、文件数与许可。复制后的 2,090 个文件内容和可执行位已逐一核对，重建 Git tree 与官方提交一致；原文未作本地修改。
- **查阅与更新**：从本地 [INDEX](reference/ukadoc/INDEX.md) 或 [llms.txt](reference/ukadoc/llms.txt) 查阅。正文保留原站 URL 供署名和溯源；同一 URL 在 `/ukadoc-spec/` 之后的路径对应副本内同一路径。副本与 YASSP 分析分离，不在上游原文中直接夹入实现设想；未来更新须同步版本记录并审查变化。

### 来源定位与证据范围

- **仓库材料**：[README](../README.md) 是项目名称及实现语言意向的依据；[LICENSE](../LICENSE) 是项目许可依据。跨平台目标、命名来由、跨桌面图形/异形窗口难点、X11 compositor 的环境前提定位、当前功能顺序、i386 存量约束、A 原图与绘图进程补充、B 双线程替代方案来自用户，不冒充公开规范或已有实现。
- **现行生态与平台资料**：UKADOC 的[本地 INDEX](reference/ukadoc/INDEX.md) 和[原站 INDEX](https://ukatech.shillest.net/ukadoc-spec/INDEX.md) 用于定位，正文对应页面用于核实契约。Microsoft、Apple、Wayland/X.Org 等链接用于核实各平台公开接口；ninix-kagari 的固定提交 README/COPYING 只用于核实其公开声明和许可，不用这些材料推导 YASSP 已支持某个执行环境或桌面。
- **草案材料**：下列路径**统一相对 YASSP 仓库根目录的 `../shiori/spec/shiori4/`**。它们在仓库外，不使用独立克隆后失效的 Markdown 相对超链接。正文已释义所依赖的主张，读者不必拥有兄弟仓库才能理解结论；章节用于持有该材料时追溯，并不代表草案获得官方规范地位。

| 草案文件 | 本评审引用的章节/锚点 | 用途 |
|---|---|---|
| `README.md` | 开头状态与定位、“文档地图”“规范约定”“治理（未决）” | 确认草案范围、文件关系及未定地位 |
| `axioms.md` | “背景”、公理一至四、“UTF-8 与字节记法”“一致性测试” | 提炼保真与分层需求，辨认 T1/T2/T3 的证明边界 |
| `protocol.md` | §2 能力协商、§3 事件、§5 异步与串行、§6 属性、§7 生命周期、§8 RPC 判据 | 分开能力、顺序、属性、交互及退出承诺 |
| `framing.md` | “帧结构”“帧与消息一一对应”“解析规则”“帧大小上限”“编码与字节记法” | 核对消息完整性、读取片段与资源限制 |
| `mapping.md` | §1 请求侧、§2 响应侧、§4 originType、§5 shim 注记 | 核对来源/数据保真和 ValueNotify 映射边界；区别协议 shim 与 i386 桥 |
| `streaming.md` | §1 统一输出、§2 生命周期、§3 增量、§4 免 `\C`、§5 `\e`、§6 背压与取消、“开放问题” | 分析状态续接、迟到内容、一次性副作用及背压缺口 |
| `transport-stdio.md` | “进程模型”“单实例”“生命周期”“退出码约定”“背压”“并发”“开放问题” | 检查生命周期与顺序是否统一，不接受其拓扑为 YASSP 前提 |
| `transport-socket.md` | “目标”“端口与命名空间约定”“拓扑”“多客户端”“TLS 演进路径”、附录来源说明及“开放问题” | 评审权限与隐私缺口；附录仅作草案来源分类，不作实现依据 |
| `references-schema.md` | “split 取值约定”“与 structuredRefs 扩展的对应关系”“开放问题” | 保留顺序、嵌套与空元素；不将其枚举完整性视为已证事实 |
| `extensions.md` | §1 扩展入场、§2 版本化、§3 扩展登记、§4 已除名记录及“开放问题” | 识别需求层次，不承诺 SAORI 新传输、SakuraScript/2.0 或订阅实施 |

本次交付是文档评审与规范资料固化：副本校验确认了所存版本的内容一致性与本地可读性；来源核对、拓扑/状态推演和读者验收不证明构建成功、真实 Ghost 可运行、跨桌面窗口行为一致、性能达标或协议一致性通过。没有 YASSP 运行实现改动，未执行四类桌面的窗口验证；这些仍待另行选定实施范围后完成。
