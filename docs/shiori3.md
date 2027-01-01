# SHIORI/3.0 请求与响应对照

[总表](compatibility.md) · [逐事件对照](shiori-events.md) · [2025 年行为对照](ssp-2025.md) · UKADOC [请求](https://ukatech.shillest.net/ukadoc-spec/spec_shiori3.html#request) / [响应](https://ukatech.shillest.net/ukadoc-spec/spec_shiori3.html#response)

**请求由本体发给 SHIORI，响应由 SHIORI 返回本体。** SSP 列按 UKADOC 所述行为填写；YASSP 列看当前常驻会话实际发出什么、收到后做什么。支持某个字段不代表支持所有使用它的事件或脚本。

- **支持**：常驻路径实现该项；**部分**：只实现列出的范围；**未实现**：没有对应的发送或执行行为。**仅解析**表示能读出数据或识别指令，不算运行时支持。
- **核心**指 Materia、SSP、CROW、Ninix 四方的交集。协议页没有逐项的四方支持标记，普通规范项记为**未标注**，不等于不支持，也不能仅凭写入规范就判为核心。**否（SSP 扩展）**依据该页的扩展标记，不断言其他本体从未采用。事件的四方标记不能推及每个标头。

## 报文记录

| 项目 | SSP / SHIORI/3.0 规范 | YASSP | 核心 |
| --- | --- | --- | --- |
| 请求首行 | `GET SHIORI/3.0` 或 `NOTIFY SHIORI/3.0` | 支持。按大写方法和版本识别；其他单词即使能读作方法，也不按 3.0 事件处理 | 未标注 |
| 响应首行 | `SHIORI/3.0 状态码 原因短语` | 支持。解析三位数 `100`–`599` 和非空原因短语，按数字而非短语处理 | 未标注 |
| 标头和结束符 | 每行 `名称: 值`，换行用 CRLF，最后一个标头后以 `\r\n\r\n` 结束 | 支持。单条 SHIORI 报文不带正文；缺空行、裸 LF 或末尾多余数据均不作为完整单条报文接受 | 未标注 |
| 扩展能力通知 | 初始化时以 [`capability`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#capability) 通知，每个 `ReferenceN` 放一个 `request.` 或 `response.` 加小写标头名 | 支持。`OnInitialize` 后发 `NOTIFY`，依次声明 `request.sendertype`、`request.securitylevel`、`request.status`、`request.baseid`、`response.valuenotify`。声明不表示所有子项都可用 | 否（SSP 扩展） |

[报文解析](../src/protocol.zig)保留标头原拼写、顺序、重复项和空值，查单值时忽略名称大小写并取首项。[方法识别](../src/shiori/wire.zig)和[字段解析](../src/protocol/messages.zig)不执行脚本；`parse-message` 能读出标头，不表示本体会生成或使用它。[常驻收发](../src/shiori/events.zig)另做编码转换、来源处理和响应分类。

## 请求

| 方法或标头 | SSP 用途 | YASSP | 核心 |
| --- | --- | --- | --- |
| `GET` | 期待通过 `Value` 得到结果 | 支持。按 ID 区分事件脚本和文本资源 | 未标注 |
| `NOTIFY` | 不期待返回值，忽略普通 `Value`；同一 ID 可按情境改用 `GET` | 支持。启动通知以及忙时的秒、分钟事件用 `NOTIFY`；可以说话时后两者用 `GET`。仅对 Materia 583 的 F.I.R.S.T. 3.0.661，包装器用 `GET` 交付通知，会话仍忽略普通 `Value`。另见 `ValueNotify` | 未标注 |
| `Charset` | 声明编码，建议放在首个标头，至少在非 ASCII 内容前 | 支持。生成请求时首个标头为 Ghost 的编码，整条报文按此编码发送 | 未标注 |
| `Sender` | 事件发送者 | 支持。默认 `YASSP`；跨 Ghost、插件回调和 SSTP 按来源填写。SSTP 缺 `Sender` 时可用 `User-Agent` | 未标注 |
| `SenderType`（2.5.05 起） | 发送者属性，可用逗号组合；`OnTranslate` 继承原事件属性 | 部分。生成下表所列组合，翻译时沿用原属性；解析器按逗号拆项 | 否（SSP 扩展） |
| `SecurityLevel` | 尽早给出，至少在 `ID` 前；`OnTranslate` 继承安全级别 | 支持。先写级别再写 ID；翻译沿用来源限制，原响应还可把脚本降为外部级别 | 未标注 |
| `SecurityLevel: local` | 来自本机；与 `SenderType: external` 不冲突 | 支持。本地事件默认 `local`；本地脚本向另一 Ghost 发事件也可为 `external,raise` 加 `local`。本地 Ghost 主动发起的 HTTP 回调使用 `internal` 和 `local`，下载内容及回调脚本仍按外部数据处理 | 未标注 |
| `SecurityLevel: external` | 来自本机外，需限制脚本权限 | 支持。远程来源、其他 Ghost 自动转来的通信内容及插件回调受限。SSTP 只有本机直连或回环明确指定 `local` 才能使用本地级别，HTTP 还要求本机 Origin；受限模式始终按外部处理 | 未标注 |
| `SecurityOrigin` | 来源不明时用 `null`；否则为 `方案://主机` 或 `方案://主机:端口`。方案通常为 `http`、`https`、`sstp`，主机可为域名或 IP，端口用于接收回复 | 部分。SSTP 传入的值作为字符串转交，缺失时填 `null`；翻译沿用。普通内部事件没有来源时省略，不推算或验证服务器地址 | 否（SSP 扩展） |
| `Status` | 当前状态，多个以逗号分隔 | 部分。根据播放器和会话生成，空闲时可为空。解析器拆分逗号，不解释括号内的状态细节 | 否（SSP 扩展） |
| `ID` | 事件名或文本资源标识符 | 支持。既发 `OnBoot` 等事件，也读取 `username` 等资源；不接受空白 ID 或控制字符 | 未标注 |
| `BaseID` | 本事件兼容的基本事件名，例如 `OnFirstBoot` 对应 `OnBoot` | 首次启动、被切换或被呼出时附 `OnBoot`，原生 `OnMusicPlayEx` 附 `OnMusicPlay`，收到 `204` 才补发基本事件。`OnCloseAll` 附 `OnClose`，`204` 或 `400` 时补发。`OnInstallCompleteEx` 不附 `BaseID`，但对这两种状态回退到 `OnInstallComplete` | 否（SSP 扩展） |
| `Reference*` | `Reference` 加十进制序号；条数只受可用内存约束 | 部分。生成时按位置编号，跳过缺项、保留空串。解析器保留原序号和重复项；常驻入口还原参数时只接受 `0`–`65535`，同号取首项。进程间单帧上限 16 MiB | 未标注 |
| `X-SSTP-PassThru-*`（2.5.05 起） | 仅 SSTP 事件转交此前缀加任意后缀的请求头 | 支持。SSTP 转事件时按原名称和值逐项写入，普通内部事件不生成；按目标编码转码 | 否（SSP 扩展） |

依据：[事件默认值](../src/live_types.zig)、[请求编排](../src/shiori/lifecycle.zig)、[收发与编号](../src/shiori/events.zig)、[字符编码](../src/charset.zig)、[进程间报文](../src/ipc.zig)、[翻译](../src/sakura/translate.zig)、[SSTP 路由](../src/sstp/router.zig)。SSTP 的 `SEND` 和 `NOTIFY` 方法本身不决定 SHIORI 方法；这两种请求带 `Option: notify` 时才改发 SHIORI `NOTIFY`。

### SenderType 子项

| 属性 | SSP 来源 | YASSP | 核心 |
| --- | --- | --- | --- |
| `internal` | 应用内部 | 支持。常规内部事件的默认值 | 否（SSP 扩展） |
| `external` | 应用外部，不等同于安全级别 | 支持。用于其他 Ghost、插件及 SSTP 等来源 | 否（SSP 扩展） |
| `sakuraapi` | Sakura API | 未实现。仅能解析此属性，不生成 | 否（SSP 扩展） |
| `embed` | `\![embed]` 引发 | 支持。嵌入和重新嵌入均为 `internal,embed` | 否（SSP 扩展） |
| `raise` | `\![raise]` 引发 | 支持。本 Ghost 为 `internal,raise`，其他 Ghost 收到 `external,raise`；脚本 `notify` 也走此来源分类 | 否（SSP 扩展） |
| `property` | 属性查询引发 | 支持。`get,property` 指定的回调和当前 Ghost 的 `property.get`、`property.set` 扩展请求使用 `internal,property`。此来源不授予本地权限 | 否（SSP 扩展） |
| `plugin` | 插件引发 | 支持。插件返回给当前 Ghost 的事件及插件脚本的翻译请求使用 `external,plugin` | 否（SSP 扩展） |
| `sstp` | SSTP 引发 | 支持。SSTP 事件为 `external,sstp`，可再加 `communicate` | 否（SSP 扩展） |
| `communicate` | 通信协议引发 | 部分。跨 Ghost 通信以及 SSTP `COMMUNICATE`、`GIVE` 文档带此标记；用户通信框提交的 `OnCommunicate` 为 `internal` | 否（SSP 扩展） |

来源分配见[会话派发](../src/session.zig)、[插件回调](../src/session/plugin_events.zig)、[属性回调](../src/session/properties.zig)、[输入框](../src/prompt.zig)和 [SSTP 事件构造](../src/sstp/router.zig)。

### Status 子项

| 状态 | SSP 含义 | YASSP | 核心 |
| --- | --- | --- | --- |
| `talking` | 正在说话 | 支持。播放器仍在执行脚本时报告 | 否（SSP 扩展） |
| `choosing` | 正在显示选项 | 支持。可见气球中有非锚点选项时报告 | 否（SSP 扩展） |
| `minimizing` | 已最小化 | 支持。桌面收到最小化通知后置位，还原时清除 | 否（SSP 扩展） |
| `induction` | 已进入 `inductionmode` | 支持。随本地脚本进入、离开引导模式切换。与被动模式互斥 | 否（SSP 扩展） |
| `passive` | 已进入 `passivemode` | 支持。随本地脚本进入、离开被动模式而切换 | 否（SSP 扩展） |
| `timecritical` | 在 `\t` 临界段内 | 支持。屏蔽普通鼠标和悬停事件，保留选择和等待点击；允许用户打断时可双击气球中断 | 否（SSP 扩展） |
| `nouserbreak` | 禁止用户打断，规范示例为 `\![enter,nouserbreak]` | 部分。可报告此状态；播放器切换状态用的是 `nouserbreakmode`，不是示例中的 `nouserbreak` | 否（SSP 扩展） |
| `online` | 正在网络通信 | 部分。`\![enter,onlinemode]` 期间报告；不会根据任意网络流量自动置位 | 否（SSP 扩展） |
| `opening(种类)` | `communicate` 通信框、`input` 输入框、`teach` 教学框、`dialog` 文件选择或取色等对话框；多种用 `/` 分隔 | 部分。普通、密码、日期、时间、IPv4 和滑块框报告 `opening(input)`，通信和教学各有标记；系统选择器不报告 `dialog` | 否（SSP 扩展） |
| `balloon(ID组)` | `角色ID=气球ID`，多组用 `/` 分隔，如 `balloon(0=2/1=0)` | 支持。按实际显示的气球编号报告，包括等待点击的气球和缺图回退；将方向对折算为偶数编号 | 否（SSP 扩展） |

依据：[播放器状态](../src/player.zig)、[会话状态与计时](../src/session.zig)、[Linux 窗口](../src/preview/gtk.zig)、[Windows 窗口](../src/preview/win32.zig)。

## 响应

### 状态码

[响应分类](../src/shiori/reply.zig)结合请求方法、ID 和状态码选择脚本或数据。[常驻会话](../src/session.zig)与[教学框](../src/prompt.zig)负责后续交互；单独解析一个状态码不会打开输入框。

| 状态 | SSP 含义 | YASSP | 核心 |
| --- | --- | --- | --- |
| `2xx` / 其他 | `2xx` 成功，其他通常为失败；教学有专用续答码 | 支持。成功时才收集 `ValueNotify`；普通失败不播放 `Value`。`GET OnTeach` 的两种续答可另带脚本 | 未标注 |
| `200 OK` | 成功，有返回值 | 支持。读取首个 `Value`；缺失或为空不开始说话，也不等价于 `204` | 未标注 |
| `204 No Content` | 成功，无普通返回值 | 支持。即使有 `Value` 也不播放；仍处理 `ValueNotify`。部分派生事件据此回退 | 未标注 |
| `311 Not Enough` | `OnTeach` 还需更多信息，重开输入框，将新输入追加到已有参数后 | 支持。本地教学框等待答复时保留本次输入，下一次提交多一个 `Reference` | 未标注 |
| `312 Advice` | `OnTeach` 最后一次输入无法理解，丢弃末项并重新询问 | 支持。同一教学流程只保留此前已接受的输入，重开后重填末项 | 未标注 |
| `400 Bad Request` | SHIORI 无法解释请求 | 支持。保留失败码，不播放返回脚本；SSTP 路由回 `400` | 未标注 |
| `500 Internal Server Error` | SHIORI 内部错误 | 支持。保留失败码，不播放返回脚本；SSTP 路由回 `500` | 未标注 |

`311`、`312` 与旧版 `TEACH` 对应。外部转发的 `OnTeach` 不会替调用者开启本地教学流程。SSTP 返回的是[路由器](../src/sstp/router.zig)按脚本和后备脚本决定的结果，并非照抄 SHIORI 状态行。

### 返回值、安全与显示

| 标头 | SSP 用途 | YASSP | 核心 |
| --- | --- | --- | --- |
| `Charset` | 声明响应编码，建议置于首个标头或非 ASCII 内容前 | 支持。先校验报文，再按声明解码；缺失沿用请求编码，重复声明或未知编码拒收。支持 UTF-8、ASCII、CP932、CP936、GB18030、CP949、CP950 及相应别名 | 未标注 |
| `Sender` | 回应方，通常是 SHIORI 名称 | 仅解析。可读发送者名称，常驻会话不据此选择脚本、权限或通信目标 | 未标注 |
| `Value` | 要说的 SakuraScript，也可按资源 ID 返回文本 | 支持。事件脚本可经 `OnTranslate` 再播放；已识别的资源按数据处理。普通 `NOTIFY` 不执行。解析器可保留多个值，常驻处理取首项 | 未标注 |
| `ValueNotify`（2.5.35 起，实验性） | 即时执行受限脚本。2.6.76 起不再限于 `NOTIFY` 或没有 `Value` 时；`GET` 先执行它，再执行 `Value` | 部分。按报文顺序处理成功响应的所有此类标头，先于普通脚本。忽略文字和白名单外标签；白名单内也有仅识别的指令，详见下表 | 否（SSP 扩展） |
| `SecurityLevel` | 为返回的脚本指定执行级别 | 支持。按来源和响应中更严格的级别处理；缺失时沿用请求限制 | 否（SSP 扩展） |
| `SecurityLevel: local` | 按本机脚本执行 | 支持。本地请求可保持本地级别；外部请求不能借响应升为本地 | 否（SSP 扩展） |
| `SecurityLevel: external` | 按外部脚本执行，部分指令受限 | 支持。任一非 `local` 值均触发限制，例如不调用本地插件或执行属性写入；翻译响应也能收紧限制 | 否（SSP 扩展） |
| `Marker` | 在本方气球下方显示附加文字 | 支持。按气球设置绘制发送者和图片，文字不执行脚本；无台词的回复不产生新气球 | 否（SSP 扩展） |
| `BalloonOffset` | 以 `X,Y` 指定气球偏移 | 仅解析。保留字符串，不据此调整气球坐标 | 否（SSP 扩展） |

依据：[编码](../src/charset.zig)、[字段解析](../src/protocol/messages.zig)、[响应处理](../src/shiori/events.zig)、[资源与脚本分类](../src/shiori/reply.zig)、[会话执行](../src/session.zig)和[播放器](../src/player.zig)。

### ValueNotify 白名单

表中为指令前缀，省略具体参数。YASSP 的[白名单判断](../src/sakura/directives.zig)能识别以下全部 16 项，但只有[受限执行路径](../src/session.zig)实际派发的指令才会生效。单条受限脚本上限 256 KiB，嵌套事件还受会话深度和调用次数限制。

| 指令 | SSP 允许的操作 | YASSP | 核心 |
| --- | --- | --- | --- |
| `\![sound]` | 控制声音 | 部分。本地操作可控制包内音效。`ValueNotify` 不阻塞当前对话，不借此访问远程资源 | 否（SSP 扩展） |
| `\![set,trayicon]` | 设置托盘图标 | 支持。只接受本地脚本和包内图标；须有可用的托盘服务 | 否（SSP 扩展） |
| `\![set,trayballoon]` | 设置托盘气泡 | 支持。本地通知的点击或超时回到发起方；显示方式受系统限制 | 否（SSP 扩展） |
| `\![raise]` | 触发本 Ghost 事件 | 支持。派发 `GET` 并处理回复 | 否（SSP 扩展） |
| `\![raiseother]` | 触发其他 Ghost 事件 | 部分。派发给同一 YASSP 进程内运行的目标 | 否（SSP 扩展） |
| `\![raiseplugin]` | 触发插件事件 | 部分。仅本地级别，可向已安装的目标插件发 `GET`，处理返回给本 Ghost 的事件或脚本 | 否（SSP 扩展） |
| `\![timerraiseother]` | 定时触发其他 Ghost 事件 | 部分。定时器到期后走 `raiseother` 路径 | 否（SSP 扩展） |
| `\![timerraiseplugin]` | 定时触发插件事件 | 部分。到期后走 `raiseplugin` 路径，外部级别不能调用插件 | 否（SSP 扩展） |
| `\![notify]` | 通知本 Ghost | 支持。派发 `NOTIFY`，不播放普通 `Value` | 否（SSP 扩展） |
| `\![notifyother]` | 通知其他 Ghost | 部分。向同一进程内运行的目标发通知 | 否（SSP 扩展） |
| `\![notifyplugin]` | 通知插件 | 部分。仅本地级别，向已安装的目标插件发 `NOTIFY`，不执行插件返回脚本 | 否（SSP 扩展） |
| `\![get,property]` | 获取属性（2.6.82 起） | 部分。仅本地级别。按顺序传给指定回调，未知项不占用其他项编号，扩展值限当前 Ghost | 否（SSP 扩展） |
| `\![set,property]` | 写入属性（2.6.82 起） | 部分。仅本地级别。可改写角色表面、气球、动画、指针和菜单的可写属性；扩展写入送给当前 Ghost 的 `property.set` | 否（SSP 扩展） |
| `\![gamepad,keyassign]` | 分配手柄按键（2.9.45 起） | 支持。本地 Ghost 以键名或 `vk:十进制编号` 绑定[键盘模拟手柄](usage.md#键盘模拟手柄)的按钮或轴 | 否（SSP 扩展） |
| `\![gamepad,keyunassign]` | 解除手柄按键分配（2.9.45 起） | 支持。按键名解除同名按键，或按虚拟键码单独解除 | 否（SSP 扩展） |
| `\![gamepad,keyclear]` | 清空手柄按键分配（2.9.45 起） | 支持。仅清空当前 Ghost 的键盘映射，释放按键并通知断开 | 否（SSP 扩展） |

跨 Ghost 目标由[本体实例表](../src/app.zig)解析；插件和属性分别见[插件事件](../src/session/plugin_events.zig)与[属性系统](../src/session/properties.zig)。普通脚本可用的 `embed`、本地 `timerraise` 和 `timernotify` 等不在这份白名单中。

### 错误报告

| 标头或级别 | SSP 行为 | YASSP | 核心 |
| --- | --- | --- | --- |
| `ErrorLevel` | 多项用字节 `0x01` 分隔。可设置通知阈值，通常为 `error` 及以上；SSP 记录错误日志并在通知区显示错误图标 | [运行日志](usage.md#运行日志)按 `0x01` 拆项并分级显示，每次调用最多记录 32 项；不弹出通知 | 否（SSP 扩展） |
| `info` | 信息，不是错误 | 信息 | 否（SSP 扩展） |
| `notice` | 提示有应修改的内容 | 提示 | 否（SSP 扩展） |
| `warning` | 警告，处理仍可继续 | 警告 | 否（SSP 扩展） |
| `error` | 错误，处理已停止且不能恢复 | 错误 | 否（SSP 扩展） |
| `critical` | 严重错误，需要立即处理 | 严重错误 | 否（SSP 扩展） |
| `ErrorDescription` | 仅与 `ErrorLevel` 同时出现才有效；多项也用 `0x01` 分隔，数量必须与级别一致 | 按位置匹配级别，缺失的说明留空，私密调用隐藏说明 | 否（SSP 扩展） |

[诊断字段解析](../src/protocol/messages.zig)与[响应状态处理](../src/shiori/events.zig)是两件事；收到 `ErrorLevel: error` 不等于收到 `500`。

### 通信与 SSTP 回传

| 标头 | SSP 用途 | YASSP | 核心 |
| --- | --- | --- | --- |
| `Reference0` | 指定通信目标 Ghost 的 `\0` 侧名称 | 部分。有非空脚本和目标时，向同一进程内匹配的 Ghost 派发 `OnCommunicate`；不由此对外发送 SSTP | 未标注 |
| `Reference1` 起 | 附加信息。响应 `Reference1` 对应 SSTP `COMMUNICATE` 的 `Reference0`，对应接收方 `OnCommunicate` 的 `Reference2`，后续依次顺延 | 部分。进程内直送时前两项为发送者和脚本，附加信息从 `Reference2` 开始；收到 SSTP `COMMUNICATE` 时也将其序号加二 | 未标注 |
| `Age` | 通信代数，从 `0` 开始，每轮加一；兼容 SHIORI/2.x | 部分。进程内转发取响应代数，否则沿用事件代数，再缺省为 `0`，加一后交给接收方。SSTP 入站的 `Age` 可解析但未转交 | 否（SSP 扩展） |
| `MarkerSend` | 希望对方显示的气球标记，以 SSTP `Marker` 发送 | 部分。转给本进程内接收 `OnCommunicate` 的 Ghost，按文字显示；不对外建立 SSTP 连接 | 否（SSP 扩展） |
| `X-SSTP-PassThru-*`（2.5.03 起） | 仅 SSTP 触发时回传；多项应使用不同名称。旧前缀 `X-SSTP-Return-` 预定废弃 | 支持。SSTP 路由逐项回写新前缀标头，不强制名称唯一；不回传旧前缀。普通会话不使用这些标头 | 否（SSP 扩展） |

依据：[响应目标与附加参数](../src/shiori/events.zig)、[通信事件构造](../src/session.zig)、[实例投递](../src/app.zig)、[SSTP 请求与响应](../src/sstp/router.zig)。
