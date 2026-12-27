# SHIORI 事件对照

[功能总表](compatibility.md) · [SHIORI/3.0 请求与响应](shiori3.md) · [UKADOC 事件原表](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html)

**四个本体共同标注的 42 个事件中，YASSP 能主动触发 27 个，其中 12 个仍有参数或触发条件差异。** 缺失的 15 个集中在消灭、文件拖放新版接口、网络更新和推荐网站选择。能收到同名的自定义事件，不等于能在真实操作时触发它。

| 范围 | ID 数 | 支持 | 部分 | 仅转发 | 未实现 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 原表全部条目 | 325 | 60 | 39 | 0 | 226 |
| 标注 SSP 且未废止 | 322 | 60 | 39 | 0 | 223 |
| 四方交集 | 42 | 15 | 12 | 0 | 15 |

三行是包含关系，不可相加。统计单位是事件 ID，不是参数、功能权重或测试通过率。

## 如何读表

- **SSP**：“是”表示 UKADOC 标注支持；数字沿用原表的版本说明。`Ref` 指 `Reference` 参数。标注 SSP 的 324 项包括两项已废止的日历投稿事件；`OnSSTPBlacklisting` 仅标注 Materia。“旧版”表示旧接口，不表示已废止。
- **其他本体**：逐项列出有标记的 Materia、CROW、Ninix。未列出或“—”仅表示没有标记。**核心**要求这三者和 SSP 都有标记，按 ID 求交，不要求各实现的所有参数相同，也不代表本版必做。例如 `OnBoot` 是核心，但 `Reference6`、`Reference7` 只标注 Materia 和 SSP。
- **YASSP**：“支持”指常驻会话能在对应场景触发主要行为；“部分”指已触发，但条件、参数或平台有限；“仅转发”指只实现了来自其他协议的专用映射；“未实现”指没有对应事件源。普通 `raise`、手工 `request`、原样转发外部 ID 或仅能解析命令均不计入。“实现边界”中的“—”表示没有额外说明。
- **范围**：按 [UKADOC project](https://github.com/ukatech/ukadoc-spec/tree/0e2b9c21e44d641d9b6483c37d2e0fb72f291307) 的[事件目录](https://github.com/ukatech/ukadoc-spec/tree/0e2b9c21e44d641d9b6483c37d2e0fb72f291307/list/shiori-event)整理并翻译（[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)）。事件 ID 链接至在线说明；仓库的 `docs/ref/ukadoc-spec` 子模块固定在 `0e2b9c21e44d`。原表包含 SHIORI/3.0 与 SSP 扩展事件；不含另列的资源 ID 和外部事件。YASSP 一栏依据本仓库实现，不是对每种本体逐一做过实机测试。

分组：[启动与切换](#启动与切换) · [输入框](#输入框) · [对话框](#对话框) · [时钟](#时钟) · [消灭](#消灭) · [选项与锚点](#选项与锚点) · [表面](#表面) · [鼠标](#鼠标) · [手柄](#手柄) · [气球](#气球) · [托盘通知](#托盘通知) · [安装](#安装) · [文件拖放](#文件拖放) · [网址拖放](#网址拖放) · [网络更新](#网络更新) · [网络校时](#网络校时) · [邮箱](#邮箱) · [新闻订阅](#新闻订阅) · [日历](#日历) · [SSTP](#sstp) · [其他通信](#其他通信) · [投递失败](#投递失败) · [重叠与离屏](#重叠与离屏) · [系统状态](#系统状态) · [区域选择](#区域选择) · [语音](#语音) · [其他事件](#其他事件) · [启动与状态通知](#启动与状态通知)

## 启动与切换

代码：[app](../src/app.zig)、[library](../src/library.zig)、[lifecycle](../src/lifecycle.zig)、[session](../src/session.zig)、[wardrobe](../src/wardrobe.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnFirstBoot`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFirstBoot) | 首次启动 Ghost | 是 | Materia、CROW、Ninix | **是** | 支持 | 按目录的启动记录判断；无消灭操作，Reference0 为 `0`。返回 204 时转 `OnBoot` |
| [`OnBoot`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBoot) | 正常启动或特殊启动事件返回 204 | 是 | Materia、CROW、Ninix | **是** | 部分 | 带当前 Shell 名；支持首次、切入和被呼叫后的回退，缺异常退出信息 Reference6、7 和消灭后的回退 |
| [`OnClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnClose) | 关闭当前 Ghost 或在切出、全部退出时回退 | 是 | Materia、CROW、Ninix | **是** | 部分 | 原因固定为 `user`，Reference1、2 共用同一角色编号；不区分菜单归属与操作窗口 |
| [`OnCloseAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCloseAll) | 全部退出、关闭最后一个 Ghost 或系统关机 | 是 | Ninix | 否 | 部分 | 前两种触发，`204` 或 `400` 时转 `OnClose`；不报 `system`，Reference1、2 使用同一角色编号 |
| [`OnGhostChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostChanged) | 从另一个 Ghost 切入当前 Ghost | 是 | Materia、CROW、Ninix | **是** | 部分 | 首次启动优先；缺前一方脚本 Reference1，Reference2、3 按本体名查安装目录，带新 Shell 名 |
| [`OnGhostChanging`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostChanging) | 当前 Ghost 即将切换到另一方 | 是 | Materia、CROW、Ninix | **是** | 部分 | 只发目标本体名和 `manual`，缺目标 Ghost 名及路径 Reference2、3；204 时转 `OnClose` |
| [`OnGhostCalled`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCalled) | 被另一个 Ghost 呼叫启动 | 是 | — | 否 | 部分 | 首次启动优先；缺呼叫脚本 Reference1，Reference2、3 依赖安装记录；已运行时仅激活窗口 |
| [`OnGhostCalling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCalling) | 呼叫方发起对另一 Ghost 的呼叫 | 是 | Ninix | 否 | 未实现 | 能启动对方，但不向呼叫方发送此事件 |
| [`OnGhostCallComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCallComplete) | 被呼叫方播完启动脚本后通知呼叫方 | 是 | — | 否 | 未实现 | — |
| [`OnOtherGhostBooted`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostBooted) | 被呼叫方启动完毕后通知旁观的 Ghost | 是 | Ninix | 否 | 未实现 | — |
| [`OnOtherGhostChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostChanged) | 其他两个 Ghost 之间发生切换 | 是 | Ninix | 否 | 未实现 | — |
| [`OnOtherGhostClosed`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostClosed) | 同时运行的另一个 Ghost 退出 | 是 | Ninix | 否 | 未实现 | — |
| [`OnShellChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellChanged) | 切换到新 Shell 后通知 | 是 | Materia、CROW、Ninix | **是** | 支持 | 带新 Shell 名、当前 Ghost 名和新 Shell 路径 |
| [`OnShellChanging`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellChanging) | 切换到新 Shell 前通知 | 是 | Materia、CROW、Ninix | **是** | 部分 | Reference1 传入目标路径而非当前 Shell 名，缺 Reference2 |
| [`OnDressupChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDressupChanged) | 通知换装部件的启用或停用 | 是 | Ninix | 否 | 支持 | 区分菜单和脚本；多项变化仅末项用 GET，满 100 项改发完整清单，`bind-noevent` 不通知 |
| [`OnBalloonChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonChange) | 切换气泡样式后通知 | 是 | Ninix | 否 | 支持 | 带新气泡名和路径 |
| [`OnWindowStateRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowStateRestore) | 窗口从最小化状态恢复 | 是 | Materia、CROW、Ninix | **是** | 部分 | 响应原生窗口恢复，缺最小化原因 Reference0 |
| [`OnWindowStateMinimize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowStateMinimize) | 窗口收到最小化指令 | 是 | Materia、CROW、Ninix | **是** | 部分 | 原生窗口最小化时只发 NOTIFY，缺原因 Reference0 |
| [`OnFullScreenAppMinimize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFullScreenAppMinimize) | 因全屏应用启动而最小化 | 是 | — | 否 | 未实现 | — |
| [`OnFullScreenAppRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFullScreenAppRestore) | 全屏应用结束后恢复窗口 | 是 | — | 否 | 未实现 | — |
| [`OnVirtualDesktopChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVirtualDesktopChanged) | 切换虚拟桌面并报告可见状态和桌面 ID | 是 | — | 否 | 未实现 | — |
| [`OnCacheSuspend`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCacheSuspend) | Ghost 进入缓存时挂起 | 是 | — | 否 | 未实现 | — |
| [`OnCacheRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCacheRestore) | Ghost 离开缓存时恢复 | 是 | — | 否 | 未实现 | — |
| [`OnInitialize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInitialize) | 启动或重载时通知初始化 | 是 | — | 否 | 支持 | 重载时 Reference0 为 `reload`，普通启动不传该项 |
| [`OnDestroy`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDestroy) | 退出或重载时通知销毁 | 是 | Ninix | 否 | 支持 | 正常结束会话时通知，重载时 Reference0 为 `reload` |
| [`OnSysResume`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSysResume) | 系统从睡眠或休眠中恢复 | 是 | — | 否 | 未实现 | — |
| [`OnSysSuspend`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSysSuspend) | 系统即将进入睡眠或休眠 | 是 | — | 否 | 未实现 | — |
| [`OnBasewareUpdating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBasewareUpdating) | SSP 下载更新后、替换文件前通知旧版本 | 是 | — | 否 | 未实现 | — |
| [`OnBasewareUpdated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBasewareUpdated) | SSP 更新后启动 Ghost 时通知新版本 | 是 | — | 否 | 未实现 | — |

## 输入框

代码：[player](../src/player.zig)、[session](../src/session.zig)、[prompt](../src/prompt.zig)、[app](../src/app.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnTeachStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeachStart) | 打开教学输入框 | 是 | Materia、Ninix | 否 | 支持 | 打开 `teachbox` 时触发 |
| [`OnTeachInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeachInputCancel) | 取消教学输入 | 是 | Ninix | 否 | 支持 | 按 Esc 或超时时 Reference0 为空、Reference1 为 `cancel` |
| [`OnTeach`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeach) | 提交教学词语及此前的输入历史 | 是 | Ninix | 否 | 支持 | 按提交顺序传词；311 保留本次输入并继续，312 重试当前词 |
| [`OnCommunicate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCommunicate) | 收到用户对话输入或其他 Ghost 的脚本 | 是 | Materia、Ninix | 否 | 支持 | 用户输入以 `user` 标识；同一实例组内转发本体名、脚本和扩展参数 |
| [`OnCommunicateInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCommunicateInputCancel) | 取消对话框输入 | 是 | Ninix | 否 | 支持 | 按 Esc 或超时时 Reference0 为空、Reference1 为 `cancel` |
| [`OnUserInput`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUserInput) | 确认提交输入框内容 | 是 | Materia、CROW、Ninix | **是** | 部分 | 支持单行和密码框、`On` 开头的自定义事件及附加参数；无滑块范围，普通事件 Reference2 为空 |
| [`OnUserInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUserInputCancel) | 输入框关闭或超时 | 是 | Ninix | 否 | 部分 | 单行和密码框区分 `close`、`timeout`，保留附加参数；超时无脚本时转 `OnUserInput`，缺滑块范围 |
| [`OnTextAreaInput`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextAreaInput) | 提交多行输入框内容 | 2.9.10 | — | 否 | 未实现 | — |
| [`OnTextAreaInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextAreaInputCancel) | 关闭多行输入框或超时并返回草稿 | 2.9.10 | — | 否 | 未实现 | — |
| [`inputbox.autocomplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#inputbox.autocomplete) | 打开输入框时索取自动补全候选列表 | 是 | — | 否 | 未实现 | 打开输入框时不查询候选词 |

## 对话框

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSystemDialog`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSystemDialog) | 确认文件、目录或颜色选择对话框 | 是 | — | 否 | 未实现 | 安装包选择器不产生脚本对话框回调 |
| [`OnSystemDialogCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSystemDialogCancel) | 取消文件、目录或颜色选择对话框 | 是 | — | 否 | 未实现 | — |
| [`OnConfigurationDialogHelp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnConfigurationDialogHelp) | 在设置对话框中查询某项的帮助 | 是 | — | 否 | 未实现 | — |
| [`OnGhostTermsAccept`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostTermsAccept) | 点击 Ghost 使用条款对话框的接受按钮 | 2.5.33 | — | 否 | 未实现 | 安装包授权不等于 `\![open,terms]` 的接受回调 |
| [`OnGhostTermsDecline`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostTermsDecline) | 点击 Ghost 使用条款对话框的拒绝按钮 | 2.5.33 | — | 否 | 未实现 | 拒绝安装包条款不触发此事件 |

## 时钟

代码：[session](../src/session.zig)、[lifecycle](../src/lifecycle.zig)、[live_types](../src/live_types.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSecondChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSecondChange) | 每秒报告运行时间和对话状态 | 是 | Materia、CROW、Ninix | **是** | 部分 | 无法说话时改发 NOTIFY；Reference2 重叠标志固定为 `0`，Reference4 仅统计本会话空闲时间 |
| [`OnMinuteChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMinuteChange) | 每分钟报告运行时间和对话状态 | 是 | Materia、CROW、Ninix | **是** | 部分 | 跨分钟触发，忙时改发 NOTIFY；Reference2 固定为 `0`，Reference4 非系统级空闲时间 |
| [`OnHourTimeSignal`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHourTimeSignal) | 整点报时，忙时等到可以说话再触发 | 是 | — | 否 | 部分 | 按时间戳跨整小时调度，忙时延后；Reference2 固定为 `0`，Reference4 只计本会话空闲时间 |

## 消灭

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnVanishSelecting`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishSelecting) | 用户发起消灭 Ghost 操作 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnVanishSelected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishSelected) | 在确认框中同意消灭 Ghost | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnVanishCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishCancel) | 在确认框中取消消灭 Ghost | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnVanishButtonHold`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishButtonHold) | 消灭过程中双击中断并报告脚本位置 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnVanished`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanished) | 前一 Ghost 消灭后切入，或旁观者事件无应答 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnOtherGhostVanished`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostVanished) | 同时运行的另一 Ghost 被消灭 | 是 | — | 否 | 未实现 | — |

## 选项与锚点

代码：[interaction](../src/interaction.zig)、[session](../src/session.zig)、[player](../src/player.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnChoiceSelect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceSelect) | 选中普通选项后报告选项 ID | 是 | Materia、CROW、Ninix | **是** | 支持 | `OnChoiceSelectEx` 未返回脚本时仅传 ID |
| [`OnChoiceSelectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceSelectEx) | 选中选项时优先报告标签、ID 和扩展参数 | 是 | — | 否 | 支持 | 普通选项先发此事件；直接事件和 `script:` 选项另行处理 |
| [`OnChoiceEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceEnter) | 鼠标移入或移出选项 | 是 | Materia、CROW、Ninix | **是** | 支持 | 移入带标签、ID 和扩展参数，移出不带参数 |
| [`OnChoiceTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceTimeout) | 等待用户选择超时 | 是 | Materia、CROW、Ninix | **是** | 支持 | Reference0 附超时脚本；默认 30 秒，可由脚本调整或禁用 |
| [`OnChoiceHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceHover) | 鼠标在选项上静止 | 是 | — | 否 | 支持 | 静止 500 毫秒后发送标签、ID 和扩展参数 |
| [`OnAnchorSelect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorSelect) | 点击锚点后报告锚点 ID | 是 | Materia、CROW、Ninix | **是** | 支持 | `OnAnchorSelectEx` 未返回脚本时仅传 ID |
| [`OnAnchorSelectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorSelectEx) | 点击锚点时优先报告文本、ID 和扩展参数 | 是 | — | 否 | 支持 | 普通锚点先发此事件；`On` 开头的 ID 直接作为事件名 |
| [`OnAnchorEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorEnter) | 鼠标移入或移出锚点 | 是 | — | 否 | 支持 | 移入带文本、ID 和扩展参数，移出不带参数 |
| [`OnAnchorHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorHover) | 鼠标在锚点上静止 | 是 | — | 否 | 支持 | 静止 500 毫秒后发送文本、ID 和扩展参数 |

## 表面

代码：[session](../src/session.zig)、[lifecycle](../src/lifecycle.zig)、[stage](../src/stage.zig)、[player](../src/player.zig)、[app](../src/app.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSurfaceChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSurfaceChange) | 角色的 Surface 改变时通知 | 是 | CROW、Ninix | 否 | 支持 | 带主副角色当前编号；Reference2 含变更角色、Surface 编号和未缩放宽高 |
| [`OnSurfaceRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSurfaceRestore) | 对话超时后再过 15 秒请求恢复表情 | 是 | Materia、CROW、Ninix | **是** | 部分 | 气泡超时或对话中断后计时，带主副角色编号；超时设为 `0` 时不会自动安排恢复 |
| [`OnOtherSurfaceChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherSurfaceChange) | 订阅其他 Ghost 的 Surface 变化 | 是 | Ninix | 否 | 部分 | 需启用 `othersurfacechange`；Reference5 为 `0,0,宽,高` 而非 `宽,高` |
| [`OnMoveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMoveComplete) | 带事件 ID 的同步或异步移动结束或被中断 | 2.9.45 | — | 否 | 部分 | 本地 `move` 用 NOTIFY，`moveasync` 用 GET；通知 ID、角色、结果、位置、剩余距离和用时。`On` 开头的 ID 用作事件名；不支持外部 `EXECUTE MoveAsync` |

## 鼠标

代码：[session](../src/session.zig)、[interaction](../src/interaction.zig)、[desktop](../src/desktop.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)、[scene](../src/scene.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnMouseClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseClick) | 松开后 `OnMouseUp` 未响应时单击 | 是 | Materia、CROW、Ninix | **是** | 支持 | 左右键未拖动且松开时无返回脚本才发；中键只走 Ex，Reference6 固定为 `mouse` |
| [`OnMouseClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseClickEx) | 中键或侧键松开后 `OnMouseUpEx` 未响应 | 是 | Ninix | 否 | 部分 | 两端支持 `middle`；仅 Linux 还传 `xbutton1`、`xbutton2`，输入源固定为 `mouse` |
| [`OnMouseDoubleClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDoubleClick) | 鼠标左键或右键双击 | 是 | Materia、CROW、Ninix | **是** | 支持 | 按原生双击通知发送；不再为第二次松开发送 Up，Reference6 固定为 `mouse` |
| [`OnMouseDoubleClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDoubleClickEx) | 鼠标中键或侧键双击 | 是 | Ninix | 否 | 部分 | 两端支持中键双击，侧键双击仅 Linux；Reference6 固定为 `mouse` |
| [`OnMouseMultipleClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMultipleClick) | 左右键连续点击至少三次，报告次数 | 是 | — | 否 | 未实现 | 仅按单击、双击处理，不发送 Reference7 |
| [`OnMouseMultipleClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMultipleClickEx) | 中键或侧键连续点击至少三次，报告次数 | 是 | — | 否 | 未实现 | — |
| [`OnMouseUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseUp) | 松开鼠标左键或右键 | 是 | Ninix | 否 | 支持 | 普通松开先于 Click；拖动结束和双击后的松开不另发 Up，中键走 Ex |
| [`OnMouseUpEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseUpEx) | 松开鼠标中键或侧键 | 是 | Ninix | 否 | 部分 | 两端均发中键松开，侧键仅 Linux；无脚本且未拖动才回退到 ClickEx |
| [`OnMouseDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDown) | 按下鼠标左键或右键 | 是 | Ninix | 否 | 支持 | 命中角色时 Reference5 为左 `0`、右 `1`；Reference6 只报 `mouse` |
| [`OnMouseDownEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDownEx) | 按下鼠标中键或侧键 | 是 | Ninix | 否 | 部分 | Reference5 两端均有 `middle`，仅 Linux 有 `xbutton1`、`xbutton2` |
| [`OnMouseMove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMove) | 指针在角色上移动 | 是 | Materia、CROW、Ninix | **是** | 支持 | 按缩放前的局部坐标、角色编号和判定区上报；禁用移动通知的区域除外，输入源只报 `mouse` |
| [`OnMouseWheel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseWheel) | 滚轮转动，或竖向触屏手势未获响应 | 是 | Materia、CROW、Ninix | **是** | 部分 | Reference2 为带符号的纵向滚动格数；没有触屏手势回退，气泡滚动另行处理 |
| [`OnMouseEnterAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseEnterAll) | 指针进入角色窗口 | 是 | Ninix | 否 | 支持 | 按角色图层的非透明像素判定，切换角色时也触发；先于进入判定区 |
| [`OnMouseLeaveAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseLeaveAll) | 指针离开角色窗口 | 是 | Ninix | 否 | 支持 | 离开角色图层、切换角色或失焦时，使用上次命中的角色和坐标 |
| [`OnMouseEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseEnter) | 指针进入角色的碰撞判定区 | 是 | Ninix | 否 | 支持 | 切换角色或判定区名称时触发，Reference4 为新区域名 |
| [`OnMouseLeave`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseLeave) | 指针离开角色的碰撞判定区 | 是 | Ninix | 否 | 支持 | 使用上次命中的坐标和区域名；跨区时先发离开，再发进入 |
| [`OnMouseDragStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDragStart) | 开始拖动角色，被动模式下不通知 | 是 | Ninix | 否 | 部分 | 两端仅左键可启动拖动，任一轴移动至少 4 像素才触发；被动模式下不发 |
| [`OnMouseDragEnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDragEnd) | 结束拖动角色，被动模式下不通知 | 是 | Ninix | 否 | 部分 | 仅处理左键拖动；捕获期间仍按原角色报告局部坐标。拖动气球、被动模式下不发 |
| [`OnMouseHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseHover) | 鼠标指针停留不动 | 是 | — | 否 | 未实现 | 选项和锚点有各自的悬停事件，不是角色悬停 |
| [`OnMouseGesture`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseGesture) | 右键或中键拖动，报告手势方向和角度 | 是 | — | 否 | 未实现 | — |

## 手柄

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnGamepadButtonDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadButtonDown) | 实体或键盘模拟手柄的按钮刚按下 | 2.7.54 | — | 否 | 未实现 | — |
| [`OnGamepadButtonUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadButtonUp) | 实体或键盘模拟手柄的按钮松开 | 2.7.54 | — | 否 | 未实现 | — |
| [`OnGamepadAxisMove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadAxisMove) | 手柄摇杆或扳机明显变动或回中 | 2.7.54 | — | 否 | 未实现 | — |
| [`OnGamepadConnected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadConnected) | 手柄已连接、新接入或首次绑定模拟按键 | 2.7.54 | — | 否 | 未实现 | — |
| [`OnGamepadDisconnected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadDisconnected) | 手柄断开或解除最后一个模拟按键绑定 | 2.7.54 | — | 否 | 未实现 | — |

## 气球

代码：[session](../src/session.zig)、[player](../src/player.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnBalloonBreak`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonBreak) | 非 SSTP 操作中断气泡脚本 | 是 | Ninix | 否 | 未实现 | 可中断播放，但不向当前 Ghost 发送脚本、角色编号及中断位置 |
| [`OnBalloonClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonClose) | 关闭气泡时报告原脚本 | 是 | Ninix | 否 | 未实现 | 清除气泡不触发此事件 |
| [`OnBalloonTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonTimeout) | 未显示选项的气泡超时 | 是 | Ninix | 否 | 支持 | 脚本播放结束后按 `balloontimeout` 计时，传原脚本和剩余时间 `0`；有选项时改发 `OnChoiceTimeout` |

## 托盘通知

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnTrayBalloonClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTrayBalloonClick) | 点击托盘气泡或弹出中的通知 | 是 | — | 否 | 未实现 | — |
| [`OnTrayBalloonTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTrayBalloonTimeout) | 托盘气泡或弹出通知超时、被关闭 | 是 | — | 否 | 未实现 | — |

## 安装

代码：[app](../src/app.zig)、[nar](../src/nar.zig)、[session](../src/session.zig)、[nar/events](../src/nar/events.zig)、[nar/target](../src/nar/target.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnInstallBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallBegin) | 开始安装压缩包 | 是 | Materia、CROW | 否 | 支持 | 常驻会话在写入前发送一次，不传路径；早期失败先补发，单纯预览条款不发 |
| [`OnInstallComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallComplete) | 安装成功，旧接口最多报告前两项 | 是 | Materia、CROW、Ninix | **是** | 支持 | Ex 返回 `204` 或 `400` 时回退；传首项类型、名称及可选的第二项名称 |
| [`OnInstallCompleteEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallCompleteEx) | 安装成功，报告各项类型、名称及安装位置 | 是 | Ninix | 否 | 支持 | 每包先发 Ex；同捆项目的三列分别用 `0x01` 连接，顺序一致 |
| [`OnInstallCompleteAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallCompleteAll) | 同批安装包全部成功后汇总通知 | 2.9.00 | Ninix | 否 | 支持 | 向原接收方汇总成功拖放的一批 `.nar` 或 `.zip`，包括单包；有失败时不发。独立的 `--install` 命令不触发批次汇总 |
| [`OnInstallFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallFailure) | 安装失败时报告原因 | 是 | Materia、CROW、Ninix | **是** | 支持 | Reference0 区分包格式、解压、密码、取消等；其余归为 `unsupported`，目标不匹配另报拒绝 |
| [`OnInstallRefuse`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallRefuse) | 安装包通过 `accept` 指定了其他 Ghost | Ref1 起 2.4.85 | Materia、CROW、Ninix | **是** | 支持 | 外壳或补充包找不到匹配接收方且未改派时，传指定名、类型及项目名 |
| [`OnInstallReroute`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallReroute) | 安装包指定另一运行中的 Ghost，后续事件转交给它 | 2.4；Ref1 起 2.4.85 | — | 否 | 部分 | 拖放时须唯一匹配；安装成功才通知原接收方改派，单包完成发给目标，失败及批次汇总仍发给原接收方 |

## 文件拖放

代码：[session](../src/session.zig)、[nar](../src/nar.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnFileDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropping) | 拖着文件移入角色上方，尚未松手 | 是 | CROW | 否 | 未实现 | — |
| [`OnFileDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropped) | 放下文件后通知路径、角色及 MIME（旧接口） | 旧版 | CROW | 否 | 未实现 | 不在 `OnFileDropEx` 的回退链中 |
| [`OnFileDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDrop) | 放下文件后通知单个文件信息（旧接口） | 旧版 | CROW | 否 | 部分 | 仅 `OnFileDropEx` 未返回非空脚本时发送；沿用整组路径，不逐个发送，缺 Reference1 角色编号及 Reference2 MIME |
| [`OnFileDropEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropEx) | 放下多个文件或目录，批量通知（旧接口） | 旧版 | — | 否 | 部分 | 绝对路径的 `.nar`、`.zip` 先分流安装；其余仅传 `0x01` 分隔的路径，缺 Reference1 角色编号及 Reference2 MIME |
| [`OnFileDrop2`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDrop2) | 放下文件或目录，若响应则跳过默认打开操作 | 是 | Materia、CROW、Ninix | **是** | 未实现 | 普通文件走 `OnFileDropEx` → `OnFileDrop`，不经过此事件 |
| [`OnMediaPlayerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMediaPlayerOpen) | 拖放文件后由默认处理打开媒体播放器 | 2.8.51 | — | 否 | 未实现 | — |
| [`OnPictureViewerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPictureViewerOpen) | 拖放文件后由默认处理打开图片查看器 | 2.8.51 | — | 否 | 未实现 | — |
| [`OnArchiveViewerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnArchiveViewerOpen) | 拖放文件后由默认处理打开压缩包查看器 | 2.8.57 | — | 否 | 未实现 | — |
| [`OnOtherObjectDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherObjectDropping) | 拖着非文件对象移入角色上方 | 2.6.41 | — | 否 | 未实现 | — |
| [`OnOtherObjectDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherObjectDropped) | 将非文件对象放到角色上，如回收站 | 2.6.41 | — | 否 | 未实现 | — |
| [`OnDirectoryDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDirectoryDrop) | 将目录拖放到角色上 | 是 | CROW | 否 | 未实现 | 目录路径不单独分类通知 |
| [`OnWallpaperChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWallpaperChange) | 通过拖放图片更换桌面壁纸 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnUpdatedataCreating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdatedataCreating) | 拖放 Ghost 目录，开始生成更新清单 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnUpdatedataCreated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdatedataCreated) | 生成 `updates2.dau` 更新清单后通知 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnNarCreating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNarCreating) | 拖放含 `install.txt` 的目录，开始打包 NAR | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnNarCreated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNarCreated) | 生成 NAR 后报告名称、绝对路径及类型 | 是 | Materia、CROW | 否 | 未实现 | — |

## 网址拖放

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnURLDragDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDragDropping) | 拖着可接受的 URL 移入角色上方 | 2.6.37 | — | 否 | 未实现 | — |
| [`OnURLDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropping) | 放下 URL 后即将开始下载，不含订阅或主页安装 | Ref1 2.6.36 | Materia、CROW | 否 | 未实现 | — |
| [`OnURLDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropped) | 拖入的 URL 下载完成，即将安装 NAR | Ref1,2 2.6.36 | Materia、CROW | 否 | 未实现 | — |
| [`OnURLDropFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropFailure) | 拖入 URL 后接收失败或取消安装包下载 | Ref2,3 2.6.36 | Materia、CROW | 否 | 未实现 | — |
| [`OnURLQuery`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLQuery) | 放下 URL 时询问是否接管，返回脚本则取消默认下载 | Ref3 2.6.35 | — | 否 | 未实现 | — |
| [`OnXUkagakaLinkOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnXUkagakaLinkOpen) | 打开或拖入事件链接，向指定 Ghost 发送外部通知 | 是 | — | 否 | 未实现 | `parse-link` 仅解析链接，不启动或通知 Ghost |

## 网络更新

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnUpdateProcessExec`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateProcessExec) | 收到更新指令，可返回脚本接管默认流程 | 2.6.23 | — | 否 | 未实现 | 管理器的手动更新不交给脚本接管 |
| [`OnUpdateBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateBegin) | 开始网络更新，报告目标名称与路径 | 是 | Materia、CROW、Ninix | **是** | 未实现 | 本地安装 NAR 不触发网络更新事件 |
| [`OnUpdateReady`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateReady) | 确认待更新文件，报告末项序号与文件列表 | 是 | Materia、CROW、Ninix | **是** | 未实现 | 管理器可检查更新，但不向 Ghost 发送中间文件清单 |
| [`OnUpdateComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateComplete) | 网络更新成功，报告结果及已更新文件 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnUpdateFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateFailure) | 网络更新失败，报告原因及失败文件名 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnUpdate.OnDownloadBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnDownloadBegin) | 开始下载单个更新文件，报告文件名与进度序号 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnUpdate.OnMD5CompareBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareBegin) | 开始比对更新文件的预期与实际 MD5 值 | 是 | Materia、CROW、Ninix | **是** | 未实现 | 只检查清单中 MD5 字段的格式，不比对下载内容 |
| [`OnUpdate.OnMD5CompareComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareComplete) | 更新文件的 MD5 值匹配 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnUpdate.OnMD5CompareFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareFailure) | 更新文件的 MD5 值不匹配 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnUpdateOtherBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherBegin) | 开始更新 Ghost 以外的组件 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOtherReady`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherReady) | 确认其他组件的待更新文件列表与末项序号 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOtherComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherComplete) | 其他组件网络更新成功，报告已更新文件 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherFailure) | 其他组件网络更新失败，报告原因及文件列表 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOther.OnDownloadBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnDownloadBegin) | 开始下载其他组件的单个更新文件 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOther.OnMD5CompareBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareBegin) | 开始比对其他组件更新文件的 MD5 值 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOther.OnMD5CompareComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareComplete) | 其他组件更新文件的 MD5 值匹配 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateOther.OnMD5CompareFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareFailure) | 其他组件更新文件的 MD5 值不匹配 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateCheckComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckComplete) | 脚本检查更新成功，报告文件总数或 `none` | 是 | — | 否 | 未实现 | — |
| [`OnUpdateCheckFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckFailure) | 脚本检查更新失败，报告原因 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateResult`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResult) | 按执行顺序汇总各类组件的更新结果 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateResultEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResultEx) | 汇总更新结果，并列出各目标名称 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateCheckResult`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckResult) | 选择仅检查更新后，汇总各目标的检查结果 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateCheckResultEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckResultEx) | 汇总仅检查更新的结果，并列出各目标名称 | 是 | — | 否 | 未实现 | — |
| [`OnUpdateResultExplorer`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResultExplorer) | 汇总从 Ghost 管理器发起的网络更新结果 | 是 | — | 否 | 部分 | 按所选包的顺序返回类型、结果和文件数或失败原因；不含具体失败文件。仅检查不触发 |

## 网络校时

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSNTPBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPBegin) | 开始网络校时，报告服务器名 | 是 | Materia、CROW | 否 | 未实现 | 识别 `executesntp` 语法，但不连接时间服务器 |
| [`OnSNTPCompareEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCompareEx) | 连接后报告双方时间及带正负号的高精度时差 | 2.5.66 | — | 否 | 未实现 | — |
| [`OnSNTPCompare`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCompare) | 连接后报告双方时间及时差绝对值 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnSNTPCorrectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCorrectEx) | 执行 `\6` 后报告高精度时差及是否实际调钟 | 2.5.66 | — | 否 | 未实现 | — |
| [`OnSNTPCorrect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCorrect) | 执行 `\6` 后报告整秒时差及是否实际调钟 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnSNTPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPFailure) | 网络校时失败，报告服务器名 | 是 | Materia、CROW | 否 | 未实现 | — |

## 邮箱

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnBIFFBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFBegin) | 开始检查邮件，报告账户名 | 是 | Materia、CROW | 否 | 未实现 | 识别 `biff` 语法，但不检查邮箱 |
| [`OnBIFFComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFComplete) | 邮件检查成功，报告邮件总量、新增数及邮件头 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnBIFF2Complete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFF2Complete) | 邮件数增加且 `OnBIFFComplete` 未返回脚本 | 是 | Materia | 否 | 未实现 | — |
| [`OnBIFFFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFFailure) | 邮件检查失败，报告原因及账户名 | 是 | Materia、CROW | 否 | 未实现 | — |

## 新闻订阅

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnHeadlinesenseBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseBegin) | 开始获取新闻标题，报告站点名和网址 | 是 | Materia | 否 | 支持 | 从管理器手动执行 |
| [`OnHeadlinesense.OnFind`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesense.OnFind) | 找到可朗读的新闻标题，报告朗读阶段与内容 | 是 | Materia | 否 | 支持 | 按页交给 Ghost，未提供台词时显示转义后的标题 |
| [`OnHeadlinesenseComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseComplete) | 新闻标题获取成功但没有更新 | 是 | Materia | 否 | 支持 | `no update` |
| [`OnHeadlinesenseFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseFailure) | 新闻标题获取失败，报告原因 | 是 | Materia | 否 | 支持 | 区分下载与解析失败 |
| [`OnRSSBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSBegin) | 开始获取 RSS，未响应则改用新闻标题开始事件 | 是 | — | 否 | 支持 | 从管理器手动执行 |
| [`OnRSSComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSComplete) | 返回 RSS 条目或 `no update`，未响应则转新闻标题流程 | 作者与内容 2.4.10 | — | 否 | 支持 | RSS 和 Atom 均按外部内容处理；204 回退 |
| [`OnRSSFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSFailure) | 获取 RSS 失败，未响应则改用新闻标题失败事件 | 是 | — | 否 | 支持 | 204 回退到 `OnHeadlinesenseFailure` |

## 日历

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnScheduleTodayNotify`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScheduleTodayNotify) | 今日日程有变时向所有运行中的 Ghost 广播新列表 | 2.8.90 | — | 否 | 未实现 | 只读日历可查看订阅，不广播日程 |
| [`OnSchedule5MinutesToGo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedule5MinutesToGo) | 日历中的日程开始前五分钟提醒 | 是 | — | 否 | 未实现 | — |
| [`OnScheduleRead`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScheduleRead) | 鼠标悬停在日历图标上，准备朗读日程 | 是 | — | 否 | 未实现 | — |
| [`OnSchedulesenseBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseBegin) | 仅在手动刷新日程订阅时广播连接开始通知 | 是 | — | 否 | 未实现 | — |
| [`OnSchedulesenseComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseComplete) | 手动刷新日程订阅成功时广播条数，无变化也通知 | 是 | — | 否 | 未实现 | — |
| [`OnSchedulesenseFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseFailure) | 手动或定时刷新日程订阅失败时广播原因及订阅名 | 是 | — | 否 | 未实现 | — |
| [`OnSchedulepostBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulepostBegin) | 旧版开始提交日程；现行 SSP 已取消投稿功能 | 已废止 | — | 否 | 未实现 | — |
| [`OnSchedulepostComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulepostComplete) | 旧版日程提交完成；现行 SSP 已取消投稿功能 | 已废止 | — | 否 | 未实现 | — |

## SSTP

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSSTPBreak`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSSTPBreak) | SSTP 播放被中断，报告脚本、气球作用域与字符位置 | 是 | Materia | 否 | 未实现 | 可中断播放，但 `OnOtherGhostTalk` 的 `break` 标记不等于本事件 |
| [`OnSSTPBlacklisting`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSSTPBlacklisting) | 仅 Materia：将最近的 SSTP 客户端列入黑名单 | 未标 | Materia | 否 | 未实现 | — |

## 其他通信

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnExecuteHTTPComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPComplete) | HTTP 请求成功，返回正文或文件路径及响应头 | 是 | Ninix | 否 | 未实现 | 仅能解析 HTTP 命令，不执行请求 |
| [`OnExecuteHTTPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPFailure) | HTTP 请求失败，返回原因或状态码 | 是 | Ninix | 否 | 未实现 | — |
| [`OnExecuteHTTPProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPProgress) | 指定 `--progress-notify` 时报告 HTTP 进度 | 2.6.44 | — | 否 | 未实现 | — |
| [`OnExecuteHTTPStreaming`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPStreaming) | 指定 `--streaming` 时分段返回 HTTP 数据 | 2.8.14 | — | 否 | 未实现 | — |
| [`OnExecuteHTTPSSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPSSLInfo) | 报告最终 HTTPS 连接的 TLS 和证书信息 | 是 | — | 否 | 未实现 | — |
| [`OnExecuteHTTPInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPInfo) | 指定 `--info` 时在 HTTP 结果前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| [`OnExecuteICalComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalComplete) | iCalendar 获取并解析成功，返回日历和日程 | 2.8.90 | — | 否 | 未实现 | — |
| [`OnExecuteICalFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalFailure) | iCalendar 获取或解析失败 | 2.8.90 | — | 否 | 未实现 | — |
| [`OnExecuteICalProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalProgress) | 指定 `--progress-notify` 时报告日历下载进度 | 2.8.90 | — | 否 | 未实现 | — |
| [`OnExecuteICal_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICal_SSLInfo) | 报告获取 iCalendar 时的 TLS 连接信息 | 2.8.90 | — | 否 | 未实现 | — |
| [`OnExecuteICal_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICal_Info) | 指定 `--info` 时在日历解析前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| [`OnExecuteRSSComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSSComplete) | RSS 获取成功，逐条返回筛选出的订阅内容 | 作者与内容 2.4.10 | — | 否 | 未实现 | — |
| [`OnExecuteRSSFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSSFailure) | RSS 获取或解析失败 | 是 | — | 否 | 未实现 | — |
| [`OnExecuteRSS_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSS_SSLInfo) | 报告获取 RSS 时的 TLS 连接信息 | 是 | — | 否 | 未实现 | — |
| [`OnExecuteRSS_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSS_Info) | 指定 `--info` 时在 RSS 解析前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| [`OnExecuteWhoisComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWhoisComplete) | WHOIS 查询成功，返回结果及所经服务器 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteWhoisFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWhoisFailure) | WHOIS 查询失败，返回失败原因 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteRDAPComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPComplete) | RDAP 查询成功，返回 JSON 或文件路径 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteRDAPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPFailure) | RDAP 查询失败，返回原因或 HTTP 状态码 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteRDAPProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPProgress) | 指定 `--progress-notify` 时报告 RDAP 进度 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteRDAP_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAP_SSLInfo) | 报告 RDAP 查询服务器的 TLS 信息，不含引导查询 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteRDAP_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAP_Info) | 指定 `--info` 且已尝试请求时报告 RDAP 传输信息 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteNetworkComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteNetworkComplete) | 按网络配置连接或断开成功，含已处于目标状态 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteNetworkFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteNetworkFailure) | 网络连接或断开失败，返回原因及系统错误码 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnExecuteScheduleComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleComplete) | 添加或删除 Ghost 日程成功，返回操作和日程 UID | 2.8.91 | — | 否 | 未实现 | — |
| [`OnExecuteScheduleFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleFailure) | 添加或删除 Ghost 日程失败，返回原因和指定的 UID | 2.8.91 | — | 否 | 未实现 | — |
| [`OnExecuteScheduleGetComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleGetComplete) | 读取 Ghost 专用日程表，不含用户日程 | 2.8.91 | — | 否 | 未实现 | — |
| [`OnExecuteFileWatchChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteFileWatchChange) | 监视的文件或目录发生变化，合并短时间内的变更 | 2.8.91 | — | 否 | 未实现 | — |
| [`OnExecuteFileWatchFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteFileWatchFailure) | 文件或目录监视无法启动或继续，解除该项监视 | 2.8.91 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocketOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketOpen) | WebSocket 首次握手成功，不含重连 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocketReceive`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketReceive) | 收到完整的 WebSocket 文本或二进制消息 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocketReconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketReconnect) | WebSocket 异常断开后自动重连成功 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocketClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketClose) | WebSocket 正常关闭或强制中断，不含连接失败 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocketFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketFailure) | WebSocket 首次握手失败或五次自动重连均失败 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocket_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocket_SSLInfo) | 首次 WSS 连接建立 TLS 后报告证书信息，无论升级成败 | 2.8.05 | — | 否 | 未实现 | — |
| [`OnExecuteWebSocket_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocket_Info) | 指定 `--info` 时报告首次 WebSocket 握手信息 | 2.9.47 | — | 否 | 未实现 | — |
| [`OnPingComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPingComplete) | 完成指定次数的 Ping，返回统计和逐次结果 | 是 | — | 否 | 未实现 | — |
| [`OnPingProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPingProgress) | Ping 期间报告累计统计及已发送各次的结果 | 是 | — | 否 | 未实现 | — |
| [`OnNSLookupComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNSLookupComplete) | DNS 正向或反向查询成功，返回地址、主机名或记录 | 是 | — | 否 | 未实现 | — |
| [`OnNSLookupFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNSLookupFailure) | DNS 查询失败，直接查询时附失败原因 | 是 | — | 否 | 未实现 | — |

## 投递失败

代码：[app](../src/app.zig)、[session](../src/session.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnRaisePluginFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRaisePluginFailure) | `raiseplugin` 向插件发起事件失败 | 是 | — | 否 | 未实现 | 找不到插件或插件返回非 200 时不回送失败事件 |
| [`OnNotifyPluginFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyPluginFailure) | `notifyplugin` 向插件发送通知失败 | 是 | — | 否 | 未实现 | 不根据插件的通知响应生成失败事件 |
| [`OnRaiseOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRaiseOtherFailure) | `raiseother` 向其他 Ghost 发起事件失败 | 是 | — | 否 | 部分 | 仅定向投递全部失败时触发，排除 `OnCommunicate`；Reference0、1 为目标和事件 ID，缺原因和原参数 |
| [`OnNotifyOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyOtherFailure) | `notifyother` 向其他 Ghost 发送通知失败 | 是 | — | 否 | 部分 | 仅定向投递全部失败时触发，排除 `OnCommunicate`；Reference0、1 为目标和事件 ID，缺原因和原参数 |

## 重叠与离屏

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnOverlap`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOverlap) | 本 Ghost 的角色窗口重叠或解除重叠 | 是 | Ninix | 否 | 未实现 | 时钟事件的重叠标志默认为 0，不报告窗口对变化 |
| [`OnOtherOverlap`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherOverlap) | 所有运行中 Ghost 的角色窗口重叠状态变化，含自身 | 是 | Ninix | 否 | 未实现 | — |
| [`OnOffscreen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOffscreen) | 本 Ghost 的角色窗口越出工作区或返回 | 是 | Ninix | 否 | 未实现 | 仅在时钟事件中传越界标志，不报告前后角色列表 |
| [`OnOtherOffscreen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherOffscreen) | 所有运行中 Ghost 的角色窗口越界状态变化，含自身 | 是 | Ninix | 否 | 未实现 | — |

## 系统状态

代码：[app](../src/app.zig)、[lifecycle](../src/lifecycle.zig)、[session](../src/session.zig)、[live_types](../src/live_types.zig)、[preview/win32](../src/preview/win32.zig)、[translate](../src/translate.zig)、[preview/gtk](../src/preview/gtk.zig)、[desktop](../src/desktop.zig)、[player](../src/player.zig)、[sakura/catalog](../src/sakura/catalog.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnNetworkHeavy`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkHeavy) | 远端服务器响应超时，报告超时限值和已用秒数 | 是 | Materia、CROW | 否 | 未实现 | — |
| [`OnNetworkStatusChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkStatusChange) | 启动及联网状态变化时报告地址、类型、速率和计费方式 | 是 | — | 否 | 未实现 | 不监测系统联网状态，启动时也不发送初始值 |
| [`OnNetworkAdapterChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkAdapterChange) | 启动后网卡或连接配置状态变化时逐项通知 | 2.9.53 | — | 否 | 未实现 | — |
| [`OnScreenSaverStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScreenSaverStart) | 屏幕保护程序启动时发送通知 | 是 | — | 否 | 未实现 | 计时事件的空闲秒数来自窗口输入，不表示屏保已启动 |
| [`OnScreenSaverEnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScreenSaverEnd) | 屏幕保护程序退出时报告名称、路径和等待时间 | 是 | — | 否 | 未实现 | — |
| [`OnSessionLock`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionLock) | 登录会话锁定或快速切换用户时触发 | 2.5.50 | — | 否 | 未实现 | 窗口失焦不代表系统会话锁定 |
| [`OnSessionUnlock`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionUnlock) | 从锁屏返回正常操作时触发 | 2.5.50 | — | 否 | 未实现 | — |
| [`OnSessionDisconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionDisconnect) | 快速切换至其他用户，离开当前会话 | 2.5.53 | — | 否 | 未实现 | 窗口最小化只触发 `OnWindowStateMinimize` |
| [`OnSessionReconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionReconnect) | 快速切回原先仍在运行的用户会话 | 2.5.53 | — | 否 | 未实现 | 还原窗口只触发 `OnWindowStateRestore` |
| [`OnCPULoadHigh`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCPULoadHigh) | CPU 负载持续约达 80% 时报告当前负载率 | 2.5.56 | — | 否 | 未实现 | — |
| [`OnCPULoadLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCPULoadLow) | CPU 高负载告警后降至 60% 以下 | 2.5.56 | — | 否 | 未实现 | — |
| [`OnMemoryLoadHigh`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMemoryLoadHigh) | 内存占用率持续约达 80% 时报告当前占用率 | 2.5.56 | — | 否 | 未实现 | — |
| [`OnMemoryLoadLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMemoryLoadLow) | 内存高占用告警后降至 60% 以下 | 2.5.56 | — | 否 | 未实现 | — |
| [`OnDisplayChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayChange) | 启动及主屏分辨率或色深变化时报告色深、宽、高 | 是 | CROW、Ninix | 否 | 未实现 | Windows 收到 `WM_DISPLAYCHANGE` 后重绘；屏幕宽高可供脚本读取，但不发送此事件 |
| [`OnDisplayHandover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayHandover) | 窗口初次定位及跨屏移动时报告角色和前后屏幕 | 2.4.09 | — | 否 | 未实现 | Linux 更新所在屏幕的边界，不上报每个角色的前后屏幕信息 |
| [`OnDisplayChangeEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayChangeEx) | 启动及显示配置变化时逐屏报告边界、色深和任务栏 | 2.4.09；任务栏 2.6.35 | — | 否 | 未实现 | 窗口传入的宽高与是否离屏不构成 `Reference1` 起的逐屏列表 |
| [`OnDisplayPowerStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayPowerStatus) | 显示器开关或笔记本合盖时报告电源状态 | 2.4 起 | — | 否 | 未实现 | 计时事件中的离屏标志表示窗口位置，不表示显示器断电 |
| [`OnBatteryNotify`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryNotify) | 启动及电池状态变化时报告电量、续航和供电状态 | 是 | — | 否 | 未实现 | — |
| [`OnBatteryLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryLow) | 电池进入低电量状态后追加通知，通常不高于三分之一 | 是 | — | 否 | 未实现 | — |
| [`OnBatteryCritical`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryCritical) | 电量降至 5% 或以下时追加危急通知 | 是 | — | 否 | 未实现 | — |
| [`OnBatteryChargingStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryChargingStart) | 电池开始充电时报告电池状态 | 是 | — | 否 | 未实现 | — |
| [`OnBatteryChargingStop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryChargingStop) | 电池停止充电时触发，不一定已充满 | 是 | — | 否 | 未实现 | — |
| [`OnDeviceArrival`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDeviceArrival) | 检测到新设备时报告类型、名称、厂商和设备文件名 | 是 | — | 否 | 未实现 | — |
| [`OnDeviceRemove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDeviceRemove) | 设备移除时报告类型、名称、厂商和设备文件名 | 是 | — | 否 | 未实现 | — |
| [`OnTabletMode`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTabletMode) | 启动及切换时报告系统是否处于平板模式 | 2.5.02 | — | 否 | 未实现 | — |
| [`OnDarkTheme`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDarkTheme) | 启动及主题切换时分别报告应用和系统的深色设置 | 2.5.02 | — | 否 | 未实现 | — |
| [`OnDesktopWallpaperChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDesktopWallpaperChange) | 启动及桌面壁纸或容器背景变化时报告背景和变化原因 | 2.8.86 | — | 否 | 未实现 | 拖入图片可触发文件拖放事件，但不订阅系统壁纸变更 |
| [`OnWindowModeChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowModeChange) | 启动及切换时报告桌面、共享容器或独立容器模式 | 2.8.93 | — | 否 | 未实现 | 窗口最小化和还原不属于容器模式切换 |
| [`OnOSUpdateInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOSUpdateInfo) | 启动及系统更新后报告检查时间、执行时间与更新历史 | 2.5.02 | — | 否 | 未实现 | — |
| [`OnRecycleBinEmpty`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinEmpty) | 脚本请求清空回收站后向发起方报告结果和数量变化 | 2.6.04；Ref4 2.6.35 | — | 否 | 未实现 | 命令表收录 `emptyrecyclebin`，播放器不执行清空操作 |
| [`OnRecycleBinEmptyFromOther`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinEmptyFromOther) | 向其他运行中的 Ghost 通知脚本清空回收站的结果 | 2.6.35 | — | 否 | 未实现 | — |
| [`OnRecycleBinStatusUpdate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinStatusUpdate) | 启动及回收站内容变化时报告文件数、总大小及增减量 | 2.6.04；Ref4 2.6.35 | — | 否 | 未实现 | — |

## 区域选择

代码：[player](../src/player.zig)、[session](../src/session.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSelectModeBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeBegin) | 执行 `enter,selectrect` 后进入矩形框选模式 | 是 | — | 否 | 未实现 | 播放器没有矩形框选模式，普通窗口拖动不启动框选 |
| [`OnSelectModeCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeCancel) | 退出矩形框选时未选择或选区为空 | 是 | — | 否 | 未实现 | — |
| [`OnSelectModeComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeComplete) | 退出框选时返回选区的左、上、右、下坐标 | 是 | — | 否 | 未实现 | — |
| [`OnSelectModeMouseDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeMouseDown) | 矩形框选期间按下鼠标键，报告指针坐标 | 是 | — | 否 | 未实现 | — |
| [`OnSelectModeMouseUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeMouseUp) | 矩形框选期间松开鼠标键，报告指针坐标 | 是 | — | 否 | 未实现 | — |

## 语音

代码：[stage](../src/stage.zig)、[session](../src/session.zig)、[shiori/reply](../src/shiori/reply.zig)、[lifecycle](../src/lifecycle.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnSpeechSynthesisStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSpeechSynthesisStatus) | 启动及语音合成开关切换时报告是否启用 | 2.4.01 | — | 否 | 未实现 | 气泡文字驱动说话动画，不表示已启用语音合成 |
| [`OnVoiceRecognitionStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVoiceRecognitionStatus) | 启动及语音识别开关切换时报告是否启用 | 2.4.01 | — | 否 | 未实现 | 可识别听写菜单资源名，不提供语音识别开关通知 |
| [`OnVoiceRecognitionWord`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVoiceRecognitionWord) | 识别到语音词汇时报告角色编号和识别出的词 | 2.4 | — | 否 | 未实现 | — |

## 其他事件

[播放器设置与验证](compatibility.md#播放器通知) · [原生事件](../src/media.zig) · [MPRIS](../src/media/linux.zig) · [GSMTC](../src/media/windows.zig)

代码：[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)、[desktop](../src/desktop.zig)、[session](../src/session.zig)、[interaction](../src/interaction.zig)、[translate](../src/translate.zig)、[router](../src/router.zig)、[player](../src/player.zig)、[app](../src/app.zig)、[runtime_properties](../src/runtime_properties.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`OnKeyPress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnKeyPress) | 角色窗口激活时按键 | 是 | Materia、CROW、Ninix | **是** | 支持 | 发送键名、虚拟键码、重复次数、焦点角色和修饰键；菜单、输入框和保留快捷键优先处理 |
| [`OnRecommendsiteChoice`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecommendsiteChoice) | 在菜单中选择推荐或门户网站 | 是 | Materia、CROW、Ninix | **是** | 未实现 | — |
| [`OnTranslate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTranslate) | 将展开变量后的脚本交回 SHIORI 翻译 | 是 | Materia、CROW、Ninix | **是** | 支持 | 附来源标志、原事件 ID 和参数，不递归；`notranslate` 生效时跳过，不发送 `owned` 标志 |
| [`OnAITalk`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAITalk) | 执行 `\a` 等操作请求随机对话 | 是 | — | 否 | 支持 | 播放到 `\a` 时触发 |
| [`OnOtherGhostTalk`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostTalk) | 开启监听后收到其他 Ghost 的发言 | 是 | Ninix | 否 | 部分 | 可监听同一实例管理的 Ghost 发言前或发言后；Reference2 缺 `owned` 和插件标志，外部来源统一标作 `remote` |
| [`OnEmbryoExist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnEmbryoExist) | 启动时发现 Materia 已运行 | 是 | — | 否 | 未实现 | — |
| [`OnNekodorifExist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNekodorifExist) | 启动时发现猫どりふ已运行 | 是 | — | 否 | 未实现 | — |
| [`OnSoundStop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundStop) | 声音播放结束或播放窗口关闭 | 是 | — | 否 | 未实现 | — |
| [`OnSoundLoop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundLoop) | 循环播放即将进入下一轮 | 2.7.93 | — | 否 | 未实现 | — |
| [`OnSoundSpectrum`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundSpectrum) | 播放时定期通知音量、频谱和进度 | 2.9.18 | — | 否 | 未实现 | — |
| [`OnSoundError`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundError) | 声音播放失败时报告错误 | 是 | — | 否 | 未实现 | — |
| [`OnMusicPlayEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlayEx) | 通知播放器的曲名、艺人及扩展信息 | 2.7.55 | — | 否 | 部分 | 开启后监听 Linux MPRIS / Windows GSMTC；按可用字段附加专辑、专辑艺人、副标题、来源、时长和流派，无封面 |
| [`OnVideoPlayEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVideoPlayEx) | 通知播放器或浏览器正在播放的视频信息 | 2.7.59 | — | 否 | 部分 | 可单独开启。识别到的视频和浏览器播放只发此事件，来源不明时无法可靠分类 |
| [`OnMusicPlay`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlay) | 扩展音乐事件无响应时通知曲名和艺人 | 2.7.55 | — | 否 | 支持 | 原生 `OnMusicPlayEx` 返回 `204` 后传标题与艺人，无艺人时保留空项；另有独立 SSTP `GIVE Song` 映射 |
| [`OnTextDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextDrop) | 将文本拖放到角色上 | 是 | — | 否 | 未实现 | 拖放只处理文件和安装包 |
| [`OnShellScaling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellScaling) | 调整外壳缩放比例后通知新旧倍率 | 是 | — | 否 | 未实现 | 调整倍率时不发事件 |
| [`OnBalloonScaling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonScaling) | 调整气泡缩放比例后通知新旧倍率 | 2.5 | — | 否 | 未实现 | 调整倍率时不发事件 |
| [`OnLanguageChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnLanguageChange) | 启动时或语言设置改变时通知语言信息 | 2.5 | — | 否 | 部分 | 3.0 启动时 `NOTIFY`，切换实际语言时 `GET`；传显示名称、语言代码与可用的外部文件目录，帮助 URL 留空 |
| [`OnResetWindowPos`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnResetWindowPos) | 菜单重置外壳位置前允许 Ghost 接管 | 2.7 RC1 | — | 否 | 未实现 | 直接重置位置，不先询问 Ghost |
| [`OnExtractArchiveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExtractArchiveComplete) | 脚本解压成功后通知文件数及大小 | 2.7.23 | — | 否 | 未实现 | — |
| [`OnExtractArchiveFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExtractArchiveFailure) | 脚本解压失败后报告原因 | 2.7.23 | — | 否 | 未实现 | — |
| [`OnCompressArchiveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCompressArchiveComplete) | 脚本压缩成功后通知文件数及大小 | 2.7.23 | — | 否 | 未实现 | — |
| [`OnCompressArchiveFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCompressArchiveFailure) | 脚本压缩失败后报告原因 | 2.7.23 | — | 否 | 未实现 | — |
| [`OnInternalSaoriComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInternalSaoriComplete) | 异步调用内置 SAORI 模块成功后返回结果 | 2.9.13 | — | 否 | 未实现 | — |
| [`OnInternalSaoriFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInternalSaoriFailure) | 异步调用内置 SAORI 模块失败后报告原因 | 2.9.13 | — | 否 | 未实现 | — |
| [`property.get`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#property.get) | 读取指定运行中 Ghost 的扩展属性 | 2.7.85 | — | 否 | 部分 | 仅查询当前 Ghost 的 `ext.*`，以 `200` 响应的 `Value` 填入回调，不跨 Ghost 查询 |
| [`property.set`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#property.set) | 写入指定运行中 Ghost 的扩展属性 | 2.7.85 | — | 否 | 部分 | 仅向当前 Ghost 发送属性名和值，不跨 Ghost 写入，也不区分返回状态 |

## 启动与状态通知

代码：[lifecycle](../src/lifecycle.zig)、[session](../src/session.zig)、[preview/win32](../src/preview/win32.zig)、[desktop](../src/desktop.zig)、[app](../src/app.zig)、[router](../src/router.zig)、[events](../src/events.zig)、[library](../src/library.zig)、[stage](../src/stage.zig)、[wardrobe](../src/wardrobe.zig)。

| 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | :---: | --- | --- |
| [`basewareversion`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#basewareversion) | 通知基座版本、名称和详细版本号 | 是 | CROW、Ninix | 否 | 支持 | 启动时依次发送版本、`YASSP` 和数字版本号，例如 `0.3.0`、`YASSP`、`300` |
| [`hwnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#hwnd) | 按角色通知外壳和气泡的窗口句柄 | 是 | Materia | 否 | 部分 | Windows 桌面窗口创建及新增角色时发送；Reference0 是外壳句柄，Reference1 是气球句柄，按角色编号以 SOH 分隔，空缺保留空槽。编号大于 65535 的角色不列入通知 |
| [`uniqueid`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#uniqueid) | 通知运行中 Ghost 的唯一标识 | 是 | Materia | 否 | 支持 | 每次启动生成随机 ID；通知该 ID 不代表支持 Owned SSTP |
| [`capability`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#capability) | 逐项通知支持的 SHIORI 扩展头 | 是 | — | 否 | 支持 | 声明请求头 `SenderType`、`SecurityLevel`、`Status`、`BaseID` 和响应头 `ValueNotify` |
| [`ownerghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#ownerghostname) | 通知当前 Ghost 名称 | 是 | Materia、CROW | 否 | 支持 | 启动时发送，旧版 SHIORI 也会收到 |
| [`otherghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#otherghostname) | 通知其他运行中的主角名和双方表面编号 | 是 | Materia、CROW | 否 | 支持 | 同一管理进程内按 Ghost 列出；启动、退出或表面变化时更新，可发空列表 |
| [`installedsakuraname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedsakuraname) | 在 Ghost 名单前通知已安装的主角名 | 2.6.47 | — | 否 | 支持 | 与 Ghost 名单同序；缺少 `sakura.name` 时使用 Ghost 名 |
| [`installedkeroname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedkeroname) | 在 Ghost 名单前通知已安装的搭档名 | 2.6.47 | — | 否 | 支持 | 与 Ghost 名单同序；没有搭档名时保留空项 |
| [`installedghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedghostname) | 通知已安装的 Ghost 名单 | 是 | Materia、CROW、Ninix | **是** | 支持 | 启动及安装刷新时发送当前配置目录中的名单 |
| [`installedshellname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedshellname) | 通知已安装的外壳名称 | 是 | CROW、Ninix | 否 | 支持 | 启动及安装刷新时列出当前 Ghost 的外壳 |
| [`installedballoonname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedballoonname) | 通知已安装的气泡名称 | 是 | CROW、Ninix | 否 | 支持 | 启动及安装刷新时列出当前配置目录中的气泡 |
| [`installedheadlinename`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedheadlinename) | 通知已安装的 RSS 或新闻源名称 | 是 | — | 否 | 未实现 | — |
| [`installedcalendarskinname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedcalendarskinname) | 通知已安装的日历皮肤名称 | 2.8.93 | — | 否 | 未实现 | — |
| [`installedcalendarpluginname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedcalendarpluginname) | 通知已安装的日历插件名称 | 2.8.93 | — | 否 | 未实现 | — |
| [`installedplugin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedplugin) | 通知已安装插件的名称和 ID | 是 | — | 否 | 未实现 | 调用插件时不会向 Ghost 发送已安装插件清单 |
| [`configuredbiffname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#configuredbiffname) | 通知已配置的邮件检查账户名 | 2.5 | — | 否 | 未实现 | — |
| [`ghostpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#ghostpathlist) | 通知 Ghost 存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`balloonpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#balloonpathlist) | 通知气泡存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`headlinepathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#headlinepathlist) | 通知新闻源存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`pluginpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#pluginpathlist) | 通知插件存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`calendarskinpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#calendarskinpathlist) | 通知日历皮肤存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`calendarpluginpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#calendarpluginpathlist) | 通知日历插件存放目录的绝对路径 | 是 | — | 否 | 未实现 | — |
| [`rateofusegraph`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#rateofusegraph) | 通知各 Ghost 的使用统计及周报、月报 | 是 | — | 否 | 未实现 | — |
| [`enable_log`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#enable_log) | 通知 SHIORI 内部日志开关状态 | 是 | — | 否 | 未实现 | — |
| [`enable_debug`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#enable_debug) | 通知 SHIORI 调试模式开关状态 | 是 | — | 否 | 未实现 | — |
| [`OnNotifySelfInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifySelfInfo) | 通知自身、角色、当前外壳和气泡信息 | 是 | CROW | 否 | 支持 | 启动和换外壳时发送 Reference0–6；使用内置气泡时路径为空 |
| [`OnNotifyBalloonInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyBalloonInfo) | 通知当前气泡名称、路径和各角色表面编号 | 是 | — | 否 | 部分 | 启动和换气泡时只发名称与路径，缺 Reference2 的分角色表面列表 |
| [`OnNotifyShellInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyShellInfo) | 通知当前外壳名称、路径和表面编号 | 是 | — | 否 | 部分 | 启动和换外壳时只发名称与路径，缺 Reference2 的表面列表 |
| [`OnNotifyDressupInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyDressupInfo) | 启动时及换装后通知所有部件的状态 | 是 | — | 否 | 支持 | 启动用 `NOTIFY`，换装后用 `GET`；逐项含角色、类别、部件、选项、开关和缩略图路径 |
| [`OnNotifyUserInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyUserInfo) | 启动或资料更新时通知称呼、姓名、生日及性别 | 是 | — | 否 | 未实现 | 启动时只向 SHIORI 查询 `username`，不发送用户资料 |
| [`OnNotifyHolidayInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyHolidayInfo) | 启动时若当天有节日则通知节日名、日期和国家 | 2.9.11 | — | 否 | 未实现 | — |
| [`OnNotifyOSInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyOSInfo) | 通知操作系统、处理器、内存和开机时长 | 是 | — | 否 | 未实现 | — |
| [`OnNotifyFontInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyFontInfo) | 通知系统已安装的字体名称 | 是 | — | 否 | 未实现 | — |
| [`OnNotifyInternationalInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyInternationalInfo) | 通知时区偏移、夏令时、国家和语言 | 是 | — | 否 | 未实现 | — |
