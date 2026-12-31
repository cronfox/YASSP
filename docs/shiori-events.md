# SHIORI 事件对照

[功能总表](compatibility.md) · [SHIORI/3.0 请求与响应](shiori3.md) · [UKADOC 事件原表](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html) · [四类历史对照](ssp-2025.md)

**先找事件，再看触发条件。** 例如 `OnGhostChanged` 来自一次切换，而 `OnGhostCalled` 来自呼叫。下面列出的支持不包括手工发送同名事件。

| 范围 | ID 数 | 支持 | 部分 | 仅转发 | 未实现 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 2025 年末原表 | 269 | 213 | 51 | 0 | 5 |
| 2025 年末标注 SSP | 268 | 213 | 51 | 0 | 4 |
| 四方交集 | 42 | 36 | 6 | 0 | 0 |
| 仓库参考表（含后续追加） | 325 | 214 | 61 | 0 | 50 |
| 参考表标注 SSP 且未废止 | 322 | 214 | 59 | 0 | 49 |

各行有重叠，不能相加。统计单位是事件 ID，不是参数数量、功能权重或测试通过率。

## 如何读表

- **2025**：`E` 编号对应 [2025-12-25 的事件目录](https://github.com/ukatech/ukadoc/blob/a9fe21acdd197b208015becdc7b2680a4696e5ce/manual/list_shiori_event.html)，按原表顺序编号。“—”表示不在当年目录中，保留这些较新条目以便查阅。两项日历投稿事件按当年功能单独说明。
- **SSP**：“是”表示 UKADOC 标注支持；数字沿用原表的版本说明。`Ref` 指 `Reference` 参数。标注 SSP 的 324 项包括两项已废止的日历投稿事件；`OnSSTPBlacklisting` 仅标注 Materia。“旧版”表示旧接口，不表示已废止。
- **其他本体**：逐项列出有标记的 Materia、CROW、Ninix。未列出或“—”仅表示没有标记。**核心**要求这三者和 SSP 都有标记，按 ID 求交，不要求各实现的所有参数相同，也不代表本版必做。例如 `OnBoot` 是核心，但 `Reference6`、`Reference7` 只标注 Materia 和 SSP。
- **YASSP**：“支持”指常驻会话能在对应场景触发主要行为；“部分”指已触发，但条件、参数或平台有限；“仅转发”指只实现了来自其他协议的专用映射；“未实现”指没有对应事件源。普通 `raise`、手工 `request`、原样转发外部 ID 或仅能解析命令均不计入。“实现边界”中的“—”表示没有额外说明。
- **范围**：按 [UKADOC project](https://github.com/ukatech/ukadoc-spec/tree/0e2b9c21e44d641d9b6483c37d2e0fb72f291307) 的[事件目录](https://github.com/ukatech/ukadoc-spec/tree/0e2b9c21e44d641d9b6483c37d2e0fb72f291307/list/shiori-event)整理并翻译（[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)）。事件 ID 链接至在线说明；仓库的 `docs/ref/ukadoc-spec` 子模块固定在 `0e2b9c21e44d`。原表包含 SHIORI/3.0 与 SSP 扩展事件；不含另列的资源 ID 和外部事件。YASSP 一栏依据本仓库实现，不是对每种本体逐一做过实机测试。

分组：[启动与切换](#启动与切换) · [输入框](#输入框) · [对话框](#对话框) · [时钟](#时钟) · [消灭](#消灭) · [选项与锚点](#选项与锚点) · [表面](#表面) · [鼠标](#鼠标) · [手柄](#手柄) · [气球](#气球) · [托盘通知](#托盘通知) · [安装](#安装) · [文件拖放](#文件拖放) · [网址拖放](#网址拖放) · [网络更新](#网络更新) · [网络校时](#网络校时) · [邮箱](#邮箱) · [新闻订阅](#新闻订阅) · [日历](#日历) · [SSTP](#sstp) · [其他通信](#其他通信) · [投递失败](#投递失败) · [重叠与离屏](#重叠与离屏) · [系统状态](#系统状态) · [区域选择](#区域选择) · [语音](#语音) · [其他事件](#其他事件) · [启动与状态通知](#启动与状态通知)

## 启动与切换

代码：[app](../src/app.zig)、[library](../src/library.zig)、[lifecycle](../src/shiori/lifecycle.zig)、[session](../src/session.zig)、[wardrobe](../src/stage/wardrobe.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E1 | [`OnFirstBoot`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFirstBoot) | 首次启动 Ghost | 是 | Materia、CROW、Ninix | **是** | 支持 | 以启动记录判断首次运行，Reference0 为同名 Ghost 已成功消灭的次数；204 转 `OnBoot` |
| E2 | [`OnBoot`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBoot) | 正常启动或特殊启动事件返回 204 | 是 | Materia、CROW、Ninix | **是** | 部分 | 支持特殊启动无应答的回退、当前 Shell 及控制器观察到的异常结束信息；不能检测整机突然断电 |
| E3 | [`OnClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnClose) | 关闭当前 Ghost 或在切出、全部退出时回退 | 是 | Materia、CROW、Ninix | **是** | 支持 | 来源区分 `user`、`system`；分别保留菜单所属角色和操作窗口 |
| E4 | [`OnCloseAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCloseAll) | 全部退出、关闭最后一个 Ghost 或系统关机 | 是 | Ninix | 否 | 支持 | 全部退出、退出最后一个和系统停止；204 或 400 时回退 `OnClose` |
| E5 | [`OnGhostChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostChanged) | 从另一个 Ghost 切入当前 Ghost | 是 | Materia、CROW、Ninix | **是** | 支持 | 带前一主角名、可公开的切换台词、包名、路径和新 Shell；首次启动优先，204 转 `OnBoot` |
| E6 | [`OnGhostChanging`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostChanging) | 当前 Ghost 即将切换到另一方 | 是 | Materia、CROW、Ninix | **是** | 支持 | 菜单或 `--option=raise-event` 时发送本体名、操作方式、目标名与路径；204 时转 `OnClose` |
| E7 | [`OnGhostCalled`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCalled) | 被另一个 Ghost 呼叫启动 | 是 | — | 否 | 支持 | 带发起者本体名、可公开的呼叫脚本、包名、路径和被叫 Shell；已运行实例只激活 |
| E8 | [`OnGhostCalling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCalling) | 呼叫方发起对另一 Ghost 的呼叫 | 是 | Ninix | 否 | 支持 | 菜单或显式 `--option=raise-event` 触发；普通脚本呼叫不额外通知 |
| E9 | [`OnGhostCallComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostCallComplete) | 被呼叫方播完启动脚本后通知呼叫方 | 是 | — | 否 | 支持 | 被叫启动脚本真正结束后才回送调用方；翻页等待或中断不算结束 |
| E10 | [`OnOtherGhostBooted`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostBooted) | 被呼叫方启动完毕后通知旁观的 Ghost | 是 | Ninix | 否 | 支持 | 在呼叫完成时通知其余运行中的 Ghost，不向调用方重复发送 |
| E11 | [`OnOtherGhostChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostChanged) | 其他两个 Ghost 之间发生切换 | 是 | Ninix | 否 | 支持 | 保留原、新双方本体名、可公开的脚本、包名及两侧 Shell 名（Ref14、15） |
| E12 | [`OnOtherGhostClosed`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostClosed) | 同时运行的另一个 Ghost 退出 | 是 | Ninix | 否 | 支持 | 在退出结束时附上最后可公开台词；不会转发私密输入 |
| E13 | [`OnShellChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellChanged) | 切换到新 Shell 后通知 | 是 | Materia、CROW、Ninix | **是** | 支持 | 带新 Shell 名、当前 Ghost 名和新 Shell 路径 |
| E14 | [`OnShellChanging`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellChanging) | 切换到新 Shell 前通知 | 是 | Materia、CROW、Ninix | **是** | 支持 | 菜单或 `--option=raise-event` 请求切换，依次传新名称、旧名称和新路径，支持等待及中断 |
| E15 | [`OnDressupChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDressupChanged) | 通知换装部件的启用或停用 | 是 | Ninix | 否 | 支持 | 区分菜单和脚本；多项变化仅末项用 GET，满 100 项改发完整清单，`bind-noevent` 不通知 |
| E16 | [`OnBalloonChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonChange) | 切换气泡样式后通知 | 是 | Ninix | 否 | 支持 | 带新气球名和路径 |
| E17 | [`OnWindowStateRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowStateRestore) | 窗口从最小化状态恢复 | 是 | Materia、CROW、Ninix | **是** | 部分 | 区分脚本和系统原因；无 Sakura API 来源。普通最小化不执行回复脚本 |
| E18 | [`OnWindowStateMinimize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowStateMinimize) | 窗口收到最小化指令 | 是 | Materia、CROW、Ninix | **是** | 部分 | 区分脚本和系统原因；无 Sakura API 来源。普通最小化不执行回复脚本 |
| E19 | [`OnFullScreenAppMinimize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFullScreenAppMinimize) | 因全屏应用启动而最小化 | 是 | — | 否 | 部分 | 监测可识别的全屏窗口切换并支持 204 回退；Wayland 无全局窗口接口时不猜测 |
| E20 | [`OnFullScreenAppRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFullScreenAppRestore) | 全屏应用结束后恢复窗口 | 是 | — | 否 | 部分 | 监测可识别的全屏窗口切换并支持 204 回退；Wayland 无全局窗口接口时不猜测 |
| E21 | [`OnVirtualDesktopChanged`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVirtualDesktopChanged) | 切换虚拟桌面并报告可见状态和桌面 ID | 是 | — | 否 | 部分 | 依赖 Windows 虚拟桌面或 X11 的 EWMH；Wayland 未暴露时无事件 |
| E22 | [`OnCacheSuspend`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCacheSuspend) | Ghost 进入缓存时挂起 | 是 | — | 否 | 支持 | `shiori.cache,1` 且进入切换缓存时发送；只缓存一个会话 |
| E23 | [`OnCacheRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCacheRestore) | Ghost 离开缓存时恢复 | 是 | — | 否 | 支持 | 恢复仍有效的缓存时发送；后端丢失改为重新启动 |
| E24 | [`OnInitialize`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInitialize) | 启动或重载时通知初始化 | 是 | — | 否 | 支持 | 重载时 Reference0 为 `reload`，普通启动不传该项 |
| E25 | [`OnDestroy`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDestroy) | 退出或重载时通知销毁 | 是 | Ninix | 否 | 支持 | 正常结束会话时通知，重载时 Reference0 为 `reload` |
| E26 | [`OnSysResume`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSysResume) | 系统从睡眠或休眠中恢复 | 是 | — | 否 | 部分 | 桌面会话使用 Windows 电源广播或可用的 Linux 会话总线，不由失焦推断 |
| E27 | [`OnSysSuspend`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSysSuspend) | 系统即将进入睡眠或休眠 | 是 | — | 否 | 部分 | 桌面会话使用 Windows 电源广播或可用的 Linux 会话总线，不由失焦推断 |
| E28 | [`OnBasewareUpdating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBasewareUpdating) | SSP 下载更新后、替换文件前通知旧版本 | 是 | — | 否 | 部分 | 由用户确认已准备好新版时交接，未应答转 OnCloseAll、OnClose；不自动下载安装本体 |
| E29 | [`OnBasewareUpdated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBasewareUpdated) | SSP 更新后启动 Ghost 时通知新版本 | 是 | — | 否 | 支持 | 实际启动的版本高于该 Ghost 上次成功使用的版本时发送；无脚本转 OnBoot，不把只打开发布页当成升级成功 |

## 输入框

代码：[player](../src/player.zig)、[session](../src/session.zig)、[prompt](../src/prompt.zig)、[app](../src/app.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E30 | [`OnTeachStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeachStart) | 打开教学输入框 | 是 | Materia、Ninix | 否 | 支持 | 打开 `teachbox` 时触发 |
| E31 | [`OnTeachInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeachInputCancel) | 取消教学输入 | 是 | Ninix | 否 | 支持 | 按 Esc 或超时时 Reference0 为空、Reference1 为 `cancel` |
| E32 | [`OnTeach`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTeach) | 提交教学词语及此前的输入历史 | 是 | Ninix | 否 | 支持 | 按提交顺序传词；311 保留本次输入并继续，312 重试当前词 |
| E33 | [`OnCommunicate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCommunicate) | 收到用户对话输入或其他 Ghost 的脚本 | 是 | Materia、Ninix | 否 | 支持 | 用户输入标记为 `user`；运行中的 Ghost 可按名称通信；本地信使只向指定实例投递，不连接外部 IM |
| E34 | [`OnCommunicateInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCommunicateInputCancel) | 取消对话框输入 | 是 | Ninix | 否 | 支持 | 按 Esc 或超时时 Reference0 为空、Reference1 为 `cancel` |
| E35 | [`OnUserInput`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUserInput) | 确认提交输入框内容 | 是 | Materia、CROW、Ninix | **是** | 支持 | 单行、密码、日期、时间、IPv4 和滑块；支持 On 开头的目标、滑块范围和扩展引用 |
| E36 | [`OnUserInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUserInputCancel) | 输入框关闭或超时 | 是 | Ninix | 否 | 支持 | 区分 `close` 与 `timeout`，保留范围和附加参数；超时未应答回退 `OnUserInput` |
| — | [`OnTextAreaInput`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextAreaInput) | 提交多行输入框内容 | 2.9.10 | — | 否 | 未实现 | — |
| — | [`OnTextAreaInputCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextAreaInputCancel) | 关闭多行输入框或超时并返回草稿 | 2.9.10 | — | 否 | 未实现 | — |
| E37 | [`inputbox.autocomplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#inputbox.autocomplete) | 打开输入框时索取自动补全候选列表 | 是 | — | 否 | 支持 | 打开普通输入、沟通及教学框时请求 SOH 分隔候选；密码输入不请求 |

## 对话框

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E38 | [`OnSystemDialog`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSystemDialog) | 确认文件、目录或颜色选择对话框 | 是 | — | 否 | 支持 | 附类型、ID 和路径或 RGB；可改用 On 开头的 ID。Wine SHIORI 收到带盘符的文件路径或以反斜杠结尾的目录。本地自定义回调保留本地来源，不公开选择内容 |
| E39 | [`OnSystemDialogCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSystemDialogCancel) | 取消文件、目录或颜色选择对话框 | 是 | — | 否 | 支持 | 用户取消、按 ID 或全关时报告类型和 ID；不读写选择的文件 |
| E40 | [`OnConfigurationDialogHelp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnConfigurationDialogHelp) | 在设置对话框中查询某项的帮助 | 是 | — | 否 | 部分 | 向调用方发送实际设置页、标题、项目和内容；只覆盖 YASSP 可用的页面 |
| E41 | [`OnGhostTermsAccept`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostTermsAccept) | 点击 Ghost 使用条款对话框的接受按钮 | 2.5.33 | — | 否 | 支持 | 本地脚本打开当前 Ghost 条款并由用户明确接受；不等同于安装授权 |
| E42 | [`OnGhostTermsDecline`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGhostTermsDecline) | 点击 Ghost 使用条款对话框的拒绝按钮 | 2.5.33 | — | 否 | 支持 | 明确拒绝才发，关闭窗口不等于选择拒绝 |

## 时钟

代码：[session](../src/session.zig)、[lifecycle](../src/shiori/lifecycle.zig)、[live_types](../src/live_types.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E43 | [`OnSecondChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSecondChange) | 每秒报告运行时间和对话状态 | 是 | Materia、CROW、Ninix | **是** | 部分 | 含离屏、重叠、可说话和空闲秒数；忙时 NOTIFY。Wayland 或缺少 XScreenSaver 时使用本会话空闲时间 |
| E44 | [`OnMinuteChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMinuteChange) | 每分钟报告运行时间和对话状态 | 是 | Materia、CROW、Ninix | **是** | 部分 | 含离屏、重叠、可说话和空闲秒数；忙时 NOTIFY。Wayland 或缺少 XScreenSaver 时使用本会话空闲时间 |
| E45 | [`OnHourTimeSignal`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHourTimeSignal) | 整点报时，忙时等到可以说话再触发 | 是 | — | 否 | 部分 | 按本地时间跨整点，忙时延后；没有全局空闲时钟的桌面使用本会话空闲时间 |

## 消灭

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E46 | [`OnVanishSelecting`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishSelecting) | 用户发起消灭 Ghost 操作 | 是 | Materia、CROW、Ninix | **是** | 支持 | 通过菜单或本地请求开始消灭流程；必须由用户确认，不能静默删除 |
| E47 | [`OnVanishSelected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishSelected) | 在确认框中同意消灭 Ghost | 是 | Materia、CROW、Ninix | **是** | 支持 | 明确确认后播放；正常卸载并成功结束后才移入回收站 |
| E48 | [`OnVanishCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishCancel) | 在确认框中取消消灭 Ghost | 是 | Materia、CROW、Ninix | **是** | 支持 | 用户取消时通知，保留目录和运行实例 |
| E49 | [`OnVanishButtonHold`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanishButtonHold) | 消灭过程中双击中断并报告脚本位置 | 是 | Materia、CROW、Ninix | **是** | 支持 | 告别脚本播放中双击可取消，附脚本、角色与字符位置 |
| E50 | [`OnVanished`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVanished) | 前一 Ghost 消灭后切入，或旁观者事件无应答 | 是 | Materia、CROW、Ninix | **是** | 支持 | 消灭后切入的新 Ghost 未响应时回退 `OnBoot`；旁观者回退到此事件时不再转 `OnBoot` |
| E51 | [`OnOtherGhostVanished`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostVanished) | 同时运行的另一 Ghost 被消灭 | 是 | — | 否 | 支持 | 其他常驻 Ghost 在成功回收后收到，未应答时转 `OnVanished` |

## 选项与锚点

代码：[interaction](../src/input/interaction.zig)、[session](../src/session.zig)、[player](../src/player.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E52 | [`OnChoiceSelect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceSelect) | 选中普通选项后报告选项 ID | 是 | Materia、CROW、Ninix | **是** | 支持 | `OnChoiceSelectEx` 未返回脚本时仅传 ID |
| E53 | [`OnChoiceSelectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceSelectEx) | 选中选项时优先报告标签、ID 和扩展参数 | 是 | — | 否 | 支持 | 普通选项先发此事件；直接事件和 `script:` 选项另行处理 |
| E54 | [`OnChoiceEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceEnter) | 鼠标移入或移出选项 | 是 | Materia、CROW、Ninix | **是** | 支持 | 移入带标签、ID 和扩展参数，移出不带参数 |
| E55 | [`OnChoiceTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceTimeout) | 等待用户选择超时 | 是 | Materia、CROW、Ninix | **是** | 支持 | 从问题实际显示完毕起计时；可调、可停，超时带原脚本；被动模式暂停，诱导模式照常 |
| E56 | [`OnChoiceHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnChoiceHover) | 鼠标在选项上静止 | 是 | — | 否 | 支持 | 静止 500 毫秒后发送标签、ID 和扩展参数 |
| E57 | [`OnAnchorSelect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorSelect) | 点击锚点后报告锚点 ID | 是 | Materia、CROW、Ninix | **是** | 支持 | `OnAnchorSelectEx` 未返回脚本时仅传 ID |
| E58 | [`OnAnchorSelectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorSelectEx) | 点击锚点时优先报告文本、ID 和扩展参数 | 是 | — | 否 | 支持 | 普通锚点先发此事件；`On` 开头的 ID 直接作为事件名 |
| E59 | [`OnAnchorEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorEnter) | 鼠标移入或移出锚点 | 是 | — | 否 | 支持 | 移入带文本、ID 和扩展参数，移出不带参数 |
| E60 | [`OnAnchorHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAnchorHover) | 鼠标在锚点上静止 | 是 | — | 否 | 支持 | 静止 500 毫秒后发送文本、ID 和扩展参数 |

## 表面

代码：[session](../src/session.zig)、[lifecycle](../src/shiori/lifecycle.zig)、[stage](../src/stage.zig)、[player](../src/player.zig)、[app](../src/app.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E61 | [`OnSurfaceChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSurfaceChange) | 角色的 Surface 改变时通知 | 是 | CROW、Ninix | 否 | 支持 | 带主副角色当前编号；Reference2 含变更角色、Surface 编号和未缩放宽高 |
| E62 | [`OnSurfaceRestore`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSurfaceRestore) | 对话超时后再过 15 秒请求恢复表情 | 是 | Materia、CROW、Ninix | **是** | 支持 | 在对话超时后 15 秒发一次；全局超时为 0 时保留气球到恢复，等待校时授权期间推迟恢复，单纯表面回复不重复安排 |
| E63 | [`OnOtherSurfaceChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherSurfaceChange) | 订阅其他 Ghost 的 Surface 变化 | 是 | Ninix | 否 | 支持 | 启用 `othersurfacechange` 后转发窗口 ID、新旧表面与 `0,0,宽,高` 边界 |
| — | [`OnMoveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMoveComplete) | 带事件 ID 的同步或异步移动结束或被中断 | 2.9.45 | — | 否 | 部分 | 本地 `move` 用 NOTIFY，`moveasync` 用 GET；通知 ID、角色、结果、位置、剩余距离和用时。`On` 开头的 ID 用作事件名；不支持外部 `EXECUTE MoveAsync` |

## 鼠标

代码：[session](../src/session.zig)、[interaction](../src/input/interaction.zig)、[desktop](../src/desktop.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)、[scene](../src/scene.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E64 | [`OnMouseClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseClick) | 松开后 `OnMouseUp` 未响应时单击 | 是 | Materia、CROW、Ninix | **是** | 支持 | 未拖动且松开未处理时通知；中键在 Ex 无脚本后回退，区分鼠标和可识别的触屏输入 |
| E65 | [`OnMouseClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseClickEx) | 中键或侧键松开后 `OnMouseUpEx` 未响应 | 是 | Ninix | 否 | 支持 | 中键与两侧键分别报告 `middle`、`xbutton1`、`xbutton2`；UpEx 已处理则不再发 ClickEx |
| E66 | [`OnMouseDoubleClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDoubleClick) | 鼠标左键或右键双击 | 是 | Materia、CROW、Ninix | **是** | 支持 | 原生双击回报按键与输入来源，连续点击未处理时也可回退 |
| E67 | [`OnMouseDoubleClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDoubleClickEx) | 鼠标中键或侧键双击 | 是 | Ninix | 否 | 支持 | 中键或侧键双击，带按键名与输入来源 |
| E68 | [`OnMouseMultipleClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMultipleClick) | 左右键连续点击至少三次，报告次数 | 是 | — | 否 | 支持 | 同角色、同按键连续 3 次起，Ref7 报次数；无应答回退单击或双击 |
| E69 | [`OnMouseMultipleClickEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMultipleClickEx) | 中键或侧键连续点击至少三次，报告次数 | 是 | — | 否 | 支持 | 中键或侧键连续点击，Ref5 为键名，Ref7 为次数 |
| E70 | [`OnMouseUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseUp) | 松开鼠标左键或右键 | 是 | Ninix | 否 | 支持 | 普通松开先于 Click，捕获出界时也结束按压，不误触点击 |
| E71 | [`OnMouseUpEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseUpEx) | 松开鼠标中键或侧键 | 是 | Ninix | 否 | 支持 | 中键和侧键松开；中键无脚本才尝试普通松开 |
| E72 | [`OnMouseDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDown) | 按下鼠标左键或右键 | 是 | Ninix | 否 | 支持 | 左右键及中键的普通兼容分支，Ref6 区分鼠标与可识别的触屏输入 |
| E73 | [`OnMouseDownEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDownEx) | 按下鼠标中键或侧键 | 是 | Ninix | 否 | 支持 | 中键和侧键先走 Ex；侧键不会冒充普通按钮 |
| E74 | [`OnMouseMove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseMove) | 指针在角色上移动 | 是 | Materia、CROW、Ninix | **是** | 支持 | 按缩放前局部坐标、角色、判定区、输入来源上报；遵守禁用移动通知的区域 |
| E75 | [`OnMouseWheel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseWheel) | 滚轮转动，或竖向触屏手势未获响应 | 是 | Materia、CROW、Ninix | **是** | 支持 | 带符号的滚动格数；触屏竖向手势返回 204 时按方向和位移补发，气球滚动另行处理 |
| E76 | [`OnMouseEnterAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseEnterAll) | 指针进入角色窗口 | 是 | Ninix | 否 | 支持 | 按角色图层的非透明像素判定，切换角色时也触发；先于进入判定区 |
| E77 | [`OnMouseLeaveAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseLeaveAll) | 指针离开角色窗口 | 是 | Ninix | 否 | 支持 | 离开角色图层、切换角色或失焦时，使用上次命中的角色和坐标 |
| E78 | [`OnMouseEnter`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseEnter) | 指针进入角色的碰撞判定区 | 是 | Ninix | 否 | 支持 | 切换角色或判定区名称时触发，Reference4 为新区域名 |
| E79 | [`OnMouseLeave`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseLeave) | 指针离开角色的碰撞判定区 | 是 | Ninix | 否 | 支持 | 使用上次命中的坐标和区域名；跨区时先发离开，再发进入 |
| E80 | [`OnMouseDragStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDragStart) | 开始拖动角色，被动模式下不通知 | 是 | Ninix | 否 | 支持 | 移动角色或可识别的触屏拖动；遵守 `nodrag`，右键手势不额外触发窗口拖动 |
| E81 | [`OnMouseDragEnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseDragEnd) | 结束拖动角色，被动模式下不通知 | 是 | Ninix | 否 | 支持 | 跟随捕获结束，移出轮廓仍按开始时的角色报告；不把气球拖动当外壳拖动 |
| E82 | [`OnMouseHover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseHover) | 鼠标指针停留不动 | 是 | — | 否 | 支持 | 角色上静止 500 毫秒后发一次；离开、失焦、拖动或最小化会撤销等待 |
| E83 | [`OnMouseGesture`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMouseGesture) | 右键或中键拖动，报告手势方向和角度 | 是 | — | 否 | 支持 | 鼠标连续同向移动只报一次，允许划出角色轮廓；松开时先发抬键事件，再发 `end`。触屏划动保留滚轮回退 |

## 手柄

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| — | [`OnGamepadButtonDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadButtonDown) | 实体或键盘模拟手柄的按钮刚按下 | 2.7.54 | — | 否 | 部分 | [键盘模拟](usage.md#键盘模拟手柄)的 4 号手柄，按住不重复；不接收实体手柄 |
| — | [`OnGamepadButtonUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadButtonUp) | 实体或键盘模拟手柄的按钮松开 | 2.7.54 | — | 否 | 部分 | 仅键盘；同一按钮的最后一个键松开、取消绑定或失焦时释放 |
| — | [`OnGamepadAxisMove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadAxisMove) | 手柄摇杆或扳机明显变动或回中 | 2.7.54 | — | 否 | 部分 | 仅键盘；摇杆为 −32767、0 或 32767，扳机为 0 或 255，同时给出归一化值 |
| — | [`OnGamepadConnected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadConnected) | 手柄已连接、新接入或首次绑定模拟按键 | 2.7.54 | — | 否 | 部分 | 仅首次有效键盘绑定后，Ref0 为 `4`，Ref1 为 `keyboard` |
| — | [`OnGamepadDisconnected`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnGamepadDisconnected) | 手柄断开或解除最后一个模拟按键绑定 | 2.7.54 | — | 否 | 部分 | 仅解除最后一个键盘绑定时通知；卸载 SHIORI 时直接丢弃映射 |

## 气球

代码：[session](../src/session.zig)、[player](../src/player.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E84 | [`OnBalloonBreak`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonBreak) | 非 SSTP 操作中断气泡脚本 | 是 | Ninix | 否 | 支持 | 手动打断播放，带当时脚本、角色和包含标签的 Unicode 字符位置；SSTP 另行处理 |
| E85 | [`OnBalloonClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonClose) | 关闭气泡时报告原脚本 | 是 | Ninix | 否 | 支持 | 手动关闭已结束对话的气球，Reference0 保留原脚本 |
| E86 | [`OnBalloonTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonTimeout) | 未显示选项的气泡超时 | 是 | Ninix | 否 | 支持 | 脚本播放结束后按 `balloontimeout` 计时，传原脚本和剩余时间 `0`；有选项时改发 `OnChoiceTimeout` |

## 托盘通知

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E87 | [`OnTrayBalloonClick`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTrayBalloonClick) | 点击托盘气泡或弹出中的通知 | 是 | — | 否 | 支持 | 由系统反馈真实点击，附原通知的标题和正文；通知替换或关闭后不投给新实例 |
| E88 | [`OnTrayBalloonTimeout`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTrayBalloonTimeout) | 托盘气泡或弹出通知超时、被关闭 | 是 | — | 否 | 支持 | 由系统反馈关闭或到达已设置的超时时间触发；引用与点击时相同 |

## 安装

代码：[app](../src/app.zig)、[nar](../src/nar.zig)、[session](../src/session.zig)、[nar/events](../src/nar/events.zig)、[nar/target](../src/nar/target.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E89 | [`OnInstallBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallBegin) | 开始安装压缩包 | 是 | Materia、CROW | 否 | 支持 | 常驻会话在写入前发送一次，不传路径；早期失败先补发，单纯预览条款不发 |
| E90 | [`OnInstallComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallComplete) | 安装成功，旧接口最多报告前两项 | 是 | Materia、CROW、Ninix | **是** | 支持 | Ex 返回 `204` 或 `400` 时回退；传首项类型、名称及可选的第二项名称 |
| E91 | [`OnInstallCompleteEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallCompleteEx) | 安装成功，报告各项类型、名称及安装位置 | 是 | Ninix | 否 | 支持 | 每包先发 Ex；同捆项目的三列分别用 `0x01` 连接，顺序一致 |
| E92 | [`OnInstallCompleteAll`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallCompleteAll) | 同批安装包全部成功后汇总通知 | 2.9.00 | Ninix | 否 | 支持 | 整批成功后按最终接收实例分别汇总；改派不重复，单包也汇总，有失败不发。离线安装不唤起 Ghost |
| E93 | [`OnInstallFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallFailure) | 安装失败时报告原因 | 是 | Materia、CROW、Ninix | **是** | 支持 | Reference0 区分包格式、解压、密码、取消等；其余归为 `unsupported`，目标不匹配另报拒绝 |
| E94 | [`OnInstallRefuse`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallRefuse) | 安装包通过 `accept` 指定了其他 Ghost | Ref1 起 2.4.85 | Materia、CROW、Ninix | **是** | 支持 | 外壳或补充包找不到匹配接收方且未改派时，传指定名、类型及项目名 |
| E95 | [`OnInstallReroute`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInstallReroute) | 安装包指定另一运行中的 Ghost，后续事件转交给它 | 2.4；Ref1 起 2.4.85 | — | 否 | 支持 | 唯一匹配且另一个目标正在运行时改派，后续安装反馈和成功汇总送到实际接收方 |

## 文件拖放

代码：[session](../src/session.zig)、[nar](../src/nar.zig)、[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E96 | [`OnFileDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropping) | 拖着文件移入角色上方，尚未松手 | 是 | CROW | 否 | 支持 | 原生文件拖入时，报告路径与接收角色；Windows 退回 WM_DROPFILES 时无悬停阶段 |
| E97 | [`OnFileDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropped) | 放下文件后通知路径、角色及 MIME（旧接口） | 旧版 | CROW | 否 | 支持 | 普通文件的最后兼容回退，按文件报告路径和角色 |
| E102 | [`OnFileDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDrop) | 放下文件后通知单个文件信息（旧接口） | 旧版 | CROW | 否 | 支持 | 批量接口未处理后逐文件发送路径和 scope，无脚本时转 `OnFileDropped` |
| E104 | [`OnFileDropEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDropEx) | 放下多个文件或目录，批量通知（旧接口） | 旧版 | — | 否 | 支持 | 先分流本地安装包；普通文件带 SOH 连接的路径和接收角色，未处理时转 `OnFileDrop2` |
| E103 | [`OnFileDrop2`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnFileDrop2) | 放下文件或目录，若响应则跳过默认打开操作 | 是 | Materia、CROW、Ninix | **是** | 支持 | `OnFileDropEx` 未响应时发送 SOH 连接的文件列表和接收角色 |
| — | [`OnMediaPlayerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMediaPlayerOpen) | 拖放文件后由默认处理打开媒体播放器 | 2.8.51 | — | 否 | 未实现 | — |
| — | [`OnPictureViewerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPictureViewerOpen) | 拖放文件后由默认处理打开图片查看器 | 2.8.51 | — | 否 | 未实现 | — |
| — | [`OnArchiveViewerOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnArchiveViewerOpen) | 拖放文件后由默认处理打开压缩包查看器 | 2.8.57 | — | 否 | 未实现 | — |
| E98 | [`OnOtherObjectDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherObjectDropping) | 拖着非文件对象移入角色上方 | 2.6.41 | — | 否 | 部分 | Windows OLE 可提供虚拟对象名称和标识；仅有 WM_DROPFILES 时不可用 |
| E99 | [`OnOtherObjectDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherObjectDropped) | 将非文件对象放到角色上，如回收站 | 2.6.41 | — | 否 | 部分 | Windows OLE 可提供虚拟对象名称和标识；仅有 WM_DROPFILES 时不可用 |
| E100 | [`OnDirectoryDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDirectoryDrop) | 将目录拖放到角色上 | 是 | CROW | 否 | 支持 | 目录按类型识别，扩展名为 `.nar` 的目录仍按目录处理 |
| E101 | [`OnWallpaperChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWallpaperChange) | 通过拖放图片更换桌面壁纸 | 是 | Materia、CROW | 否 | 部分 | Windows 或 GNOME 确认并成功应用所拖图片后通知；路径无法在当前字符集表示时不发送 |
| E105 | [`OnUpdatedataCreating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdatedataCreating) | 拖放 Ghost 目录，开始生成更新清单 | 是 | Materia、CROW | 否 | 支持 | 开始生成更新清单时向发起者发送，无引用参数 |
| E106 | [`OnUpdatedataCreated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdatedataCreated) | 生成 `updates2.dau` 更新清单后通知 | 是 | Materia、CROW | 否 | 支持 | 实际生成更新清单后才发送，失败不报告成功 |
| E107 | [`OnNarCreating`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNarCreating) | 拖放含 `install.txt` 的目录，开始打包 NAR | 是 | Materia、CROW | 否 | 支持 | 开始制作 NAR 前报告名称、输出绝对路径和安装类型 |
| E108 | [`OnNarCreated`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNarCreated) | 生成 NAR 后报告名称、绝对路径及类型 | 是 | Materia、CROW | 否 | 支持 | 发布 NAR 成功后按同一顺序通知；仅生成 ZIP 不发 |

## 网址拖放

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E109 | [`OnURLDragDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDragDropping) | 拖着可接受的 URL 移入角色上方 | 2.6.37 | — | 否 | 支持 | 可接受的 HTTP(S) 链接拖入角色时报告网址和 scope；不发探测请求 |
| E110 | [`OnURLDropping`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropping) | 放下 URL 后即将开始下载，不含订阅或主页安装 | Ref1 2.6.36 | Materia、CROW | 否 | 支持 | 已授权的拖放包开始下载时通知，不把脚本安装当作 URL 拖放 |
| E111 | [`OnURLDropped`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropped) | 拖入的 URL 下载完成，即将安装 NAR | Ref1,2 2.6.36 | Materia、CROW | 否 | 支持 | 实际下载得到临时文件后、安装之前通知 |
| E112 | [`OnURLDropFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLDropFailure) | 拖入 URL 后接收失败或取消安装包下载 | Ref2,3 2.6.36 | Materia、CROW | 否 | 支持 | 拒绝或传输失败时通知；写入过部分内容才提供暂存路径 |
| E113 | [`OnURLQuery`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnURLQuery) | 放下 URL 时询问是否接管，返回脚本则取消默认下载 | Ref3 2.6.35 | — | 否 | 部分 | 按 URL、角色和推断类型询问，脚本应答接管；同意前不预取 MIME 信息 |
| E114 | [`OnXUkagakaLinkOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnXUkagakaLinkOpen) | 打开或拖入事件链接，向指定 Ghost 发送外部通知 | 是 | — | 否 | 部分 | 只路由明确提供的事件链接，目标必须唯一且已运行；不注册全局协议或自动启动 Ghost |

## 网络更新

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E115 | [`OnUpdateProcessExec`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateProcessExec) | 收到更新指令，可返回脚本接管默认流程 | 2.6.23 | — | 否 | 支持 | 管理器手动检查或更新时向所属 Ghost 询问；返回脚本即接管，不再开始默认更新 |
| E116 | [`OnUpdateBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateBegin) | 开始网络更新，报告目标名称与路径 | 是 | Materia、CROW、Ninix | **是** | 支持 | 更新任务开始时报告所属 Ghost、包路径、类型和执行原因；与本地 NAR 安装无关 |
| E117 | [`OnUpdateReady`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateReady) | 确认待更新文件，报告末项序号与文件列表 | 是 | Materia、CROW、Ninix | **是** | 支持 | 待发布清单非空时报告末序号与文件列表，包含已核验的删除项 |
| E118 | [`OnUpdateComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateComplete) | 网络更新成功，报告结果及已更新文件 | 是 | Materia、CROW、Ninix | **是** | 支持 | 提交成功或确认没有变化后才发送；附成功原因和变更文件名 |
| E119 | [`OnUpdateFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateFailure) | 网络更新失败，报告原因及失败文件名 | 是 | Materia、CROW、Ninix | **是** | 支持 | 报告实际失败原因、可定位的文件名、类型和执行原因 |
| E120 | [`OnUpdate.OnDownloadBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnDownloadBegin) | 开始下载单个更新文件，报告文件名与进度序号 | 是 | Materia、CROW、Ninix | **是** | 支持 | 每次下载前报告名称、当前位置和末序号；不把仅本地删除的条目计入传输总数 |
| E121 | [`OnUpdate.OnMD5CompareBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareBegin) | 开始比对更新文件的预期与实际 MD5 值 | 是 | Materia、CROW、Ninix | **是** | 支持 | 下载内容校验前报告文件名、清单值和实际摘要 |
| E122 | [`OnUpdate.OnMD5CompareComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareComplete) | 更新文件的 MD5 值匹配 | 是 | Materia、CROW、Ninix | **是** | 支持 | 摘要相符时通知；非 Ghost 更新按规范保留 Ref0 空位 |
| E123 | [`OnUpdate.OnMD5CompareFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdate.OnMD5CompareFailure) | 更新文件的 MD5 值不匹配 | 是 | Materia、CROW、Ninix | **是** | 支持 | 摘要不符时报告并阻止发布；非 Ghost 更新保留 Ref0 空位 |
| E124 | [`OnUpdateOtherBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherBegin) | 开始更新 Ghost 以外的组件 | 是 | — | 否 | 支持 | 更新任务开始时报告所属 Ghost、包路径、类型和执行原因；与本地 NAR 安装无关 |
| E125 | [`OnUpdateOtherReady`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherReady) | 确认其他组件的待更新文件列表与末项序号 | 是 | — | 否 | 支持 | 待发布清单非空时报告末序号与文件列表，包含已核验的删除项 |
| E126 | [`OnUpdateOtherComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherComplete) | 其他组件网络更新成功，报告已更新文件 | 是 | — | 否 | 支持 | 提交成功或确认没有变化后才发送；附成功原因和变更文件名 |
| E127 | [`OnUpdateOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOtherFailure) | 其他组件网络更新失败，报告原因及文件列表 | 是 | — | 否 | 支持 | 报告实际失败原因、可定位的文件名、类型和执行原因 |
| E128 | [`OnUpdateOther.OnDownloadBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnDownloadBegin) | 开始下载其他组件的单个更新文件 | 是 | — | 否 | 支持 | 每次下载前报告名称、当前位置和末序号；不把仅本地删除的条目计入传输总数 |
| E129 | [`OnUpdateOther.OnMD5CompareBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareBegin) | 开始比对其他组件更新文件的 MD5 值 | 是 | — | 否 | 支持 | 下载内容校验前报告文件名、清单值和实际摘要 |
| E130 | [`OnUpdateOther.OnMD5CompareComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareComplete) | 其他组件更新文件的 MD5 值匹配 | 是 | — | 否 | 支持 | 摘要相符时通知；非 Ghost 更新按规范保留 Ref0 空位 |
| E131 | [`OnUpdateOther.OnMD5CompareFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateOther.OnMD5CompareFailure) | 其他组件更新文件的 MD5 值不匹配 | 是 | — | 否 | 支持 | 摘要不符时报告并阻止发布；非 Ghost 更新保留 Ref0 空位 |
| E132 | [`OnUpdateCheckComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckComplete) | 脚本检查更新成功，报告文件总数或 `none` | 是 | — | 否 | 支持 | 只检查不写入，报告更新有无及对应文件 |
| E133 | [`OnUpdateCheckFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckFailure) | 脚本检查更新失败，报告原因 | 是 | — | 否 | 支持 | 只检查流程失败时报告原因 |
| E134 | [`OnUpdateResult`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResult) | 按执行顺序汇总各类组件的更新结果 | 是 | — | 否 | 支持 | 按执行顺序汇总类型、结果和文件数或失败信息 |
| E135 | [`OnUpdateResultEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResultEx) | 汇总更新结果，并列出各目标名称 | 是 | — | 否 | 支持 | 名称和类型分别传递，失败可附具体文件 |
| E136 | [`OnUpdateCheckResult`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckResult) | 选择仅检查更新后，汇总各目标的检查结果 | 是 | — | 否 | 支持 | 只检查的结束汇总，保留每项结果 |
| E137 | [`OnUpdateCheckResultEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateCheckResultEx) | 汇总仅检查更新的结果，并列出各目标名称 | 是 | — | 否 | 支持 | 带名称的只检查汇总 |
| E138 | [`OnUpdateResultExplorer`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnUpdateResultExplorer) | 汇总从 Ghost 管理器发起的网络更新结果 | 是 | — | 否 | 支持 | 完整更新结束后按所选项顺序回送失败原因及可定位的文件名；仅检查不触发 |

## 网络校时

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E139 | [`OnSNTPBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPBegin) | 开始网络校时，报告服务器名 | 是 | Materia、CROW | 否 | 支持 | 用户选择时间服务并开始校对后，报告当前服务器 |
| E140 | [`OnSNTPCompareEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCompareEx) | 连接后报告双方时间及带正负号的高精度时差 | 2.5.66 | — | 否 | 支持 | 返回服务地址、服务端和本地时刻及带符号时差，精确到毫秒；无脚本转旧接口 |
| E141 | [`OnSNTPCompare`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCompare) | 连接后报告双方时间及时差绝对值 | 是 | Materia、CROW | 否 | 支持 | 精度为秒的旧接口；仍须在收到的比较回复中明确请求校时 |
| E142 | [`OnSNTPCorrectEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCorrectEx) | 执行 `\6` 后报告高精度时差及是否实际调钟 | 2.5.66 | — | 否 | 部分 | Reference0–4 对应本次比时来源和带符号时差。Reference5 为 0 表示交给系统对时，不代表已同步；1 表示回退后本体直接调钟成功 |
| E143 | [`OnSNTPCorrect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPCorrect) | 执行 `\6` 后报告整秒时差及是否实际调钟 | 是 | Materia、CROW | 否 | 部分 | 仅在 Ex 未返回脚本时触发。保留带符号时差，Reference5 与 Ex 相同 |
| E144 | [`OnSNTPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSNTPFailure) | 网络校时失败，报告服务器名 | 是 | Materia、CROW | 否 | 支持 | 拒绝、报文错误、超时或系统权限不足时报告已知的原服务地址，不报告已校时 |

## 邮箱

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E145 | [`OnBIFFBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFBegin) | 开始检查邮件，报告账户名 | 是 | Materia、CROW | 否 | 支持 | 主动按已授权别名查询本地邮件摘要，名称在 Ref2 |
| E146 | [`OnBIFFComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFComplete) | 邮件检查成功，报告邮件总量、新增数及邮件头 | 是 | Materia、CROW | 否 | 部分 | 只读取获授权提供方的数量、大小和新增数，不发送邮件正文、原始邮件头和 UID 列表 |
| E147 | [`OnBIFF2Complete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFF2Complete) | 邮件数增加且 `OnBIFFComplete` 未返回脚本 | 是 | Materia | 否 | 部分 | 原回调未处理且有新增时回退，不附原始邮件头 |
| E148 | [`OnBIFFFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBIFFFailure) | 邮件检查失败，报告原因及账户名 | 是 | Materia、CROW | 否 | 支持 | 已授权的提供方快照缺失或无效时通知，不读系统邮箱 |

## 新闻订阅

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E149 | [`OnHeadlinesenseBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseBegin) | 开始获取新闻标题，报告站点名和网址 | 是 | Materia | 否 | 支持 | 管理器或本地脚本发起，经用户确认后报告站点和网址 |
| E150 | [`OnHeadlinesense.OnFind`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesense.OnFind) | 找到可朗读的新闻标题，报告朗读阶段与内容 | 是 | Materia | 否 | 支持 | 依次投递标题和链接，未响应时用经过转义的标题分页显示 |
| E151 | [`OnHeadlinesenseComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseComplete) | 新闻标题获取成功但没有更新 | 是 | Materia | 否 | 支持 | `no update` |
| E152 | [`OnHeadlinesenseFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnHeadlinesenseFailure) | 新闻标题获取失败，报告原因 | 是 | Materia | 否 | 支持 | 区分下载与解析失败 |
| E153 | [`OnRSSBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSBegin) | 开始获取 RSS，未响应则改用新闻标题开始事件 | 是 | — | 否 | 支持 | 手动执行 RSS 订阅的开始信号；无应答回退到新闻标题流程 |
| E154 | [`OnRSSComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSComplete) | 返回 RSS 条目或 `no update`，未响应则转新闻标题流程 | 作者与内容 2.4.10 | — | 否 | 支持 | RSS 和 Atom 数据按外部来源处理，204 回退新闻标题流程 |
| E155 | [`OnRSSFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRSSFailure) | 获取 RSS 失败，未响应则改用新闻标题失败事件 | 是 | — | 否 | 支持 | 204 回退到 `OnHeadlinesenseFailure` |

## 日历

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| — | [`OnScheduleTodayNotify`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScheduleTodayNotify) | 今日日程有变时向所有运行中的 Ghost 广播新列表 | 2.8.90 | — | 否 | 未实现 | 只读日历可查看订阅，不广播日程 |
| E156 | [`OnSchedule5MinutesToGo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedule5MinutesToGo) | 日历中的日程开始前五分钟提醒 | 是 | — | 否 | 部分 | 已打开或手动读取的日程到点前五分钟提醒，不重复播报；不展开重复规则与未知时区 |
| E157 | [`OnScheduleRead`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScheduleRead) | 鼠标悬停在日历图标上，准备朗读日程 | 是 | — | 否 | 支持 | 在日历的标记日期上悬停，向所属 Ghost 逐条发送非私密日程；不会将字段当脚本执行 |
| E158 | [`OnSchedulesenseBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseBegin) | 仅在手动刷新日程订阅时广播连接开始通知 | 是 | — | 否 | 支持 | 手动读取日程提供方时发送；不在后台自动联网 |
| E159 | [`OnSchedulesenseComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseComplete) | 手动刷新日程订阅成功时广播条数，无变化也通知 | 是 | — | 否 | 支持 | 日程提供方成功刷新后发送；过期的待播提醒不再投递 |
| E160 | [`OnSchedulesenseFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulesenseFailure) | 手动或定时刷新日程订阅失败时广播原因及订阅名 | 是 | — | 否 | 支持 | 下载或解析失败时发送，不以旧缓存冒充本次成功 |
| E161 | [`OnSchedulepostBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulepostBegin) | 旧版开始提交日程；现行 SSP 已取消投稿功能 | 已废止 | — | 否 | 部分 | 用户在日历明确提交到配置的本地 PIM 收件目录；开始或实际交付后传提供方名。不是旧版网络投稿插件，不代表客户端已导入 |
| E162 | [`OnSchedulepostComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSchedulepostComplete) | 旧版日程提交完成；现行 SSP 已取消投稿功能 | 已废止 | — | 否 | 部分 | 用户在日历明确提交到配置的本地 PIM 收件目录；开始或实际交付后传提供方名。不是旧版网络投稿插件，不代表客户端已导入 |

## SSTP

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E163 | [`OnSSTPBreak`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSSTPBreak) | SSTP 播放被中断，报告脚本、气球作用域与字符位置 | 是 | Materia | 否 | 支持 | 中断 SSTP 播放时报告原脚本与打断位置，不重复发送普通气球打断 |
| E164 | [`OnSSTPBlacklisting`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSSTPBlacklisting) | 仅 Materia：将最近的 SSTP 客户端列入黑名单 | 未标 | Materia | 否 | 未实现 | 2025 年仅标注 Materia，没有对应的自动封禁客户端操作 |

## 其他通信

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E165 | [`OnExecuteHTTPComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPComplete) | HTTP 请求成功，返回正文或文件路径及响应头 | 是 | Ninix | 否 | 部分 | 按[程序与联网权限](usage.md#ghost-启动程序)请求。本地 Ghost 的 HTTP 回调使用 `internal` / `local`，返回脚本仍受限；不转交 Cookie 和敏感响应头 |
| E166 | [`OnExecuteHTTPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPFailure) | HTTP 请求失败，返回原因或状态码 | 是 | Ninix | 否 | 部分 | 报告被拒绝、超时、传输或写入失败，受支持的参数范围小于 SSP |
| E167 | [`OnExecuteHTTPProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPProgress) | 指定 `--progress-notify` 时报告 HTTP 进度 | 2.6.44 | — | 否 | 支持 | 授权传输的进度按顺序交付，文件在完成后原子发布 |
| — | [`OnExecuteHTTPStreaming`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPStreaming) | 指定 `--streaming` 时分段返回 HTTP 数据 | 2.8.14 | — | 否 | 未实现 | — |
| E168 | [`OnExecuteHTTPSSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPSSLInfo) | 报告最终 HTTPS 连接的 TLS 和证书信息 | 是 | — | 否 | 部分 | 可报告协商协议和密码套件，缺少证书主题、颁发者等字段 |
| — | [`OnExecuteHTTPInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteHTTPInfo) | 指定 `--info` 时在 HTTP 结果前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| — | [`OnExecuteICalComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalComplete) | iCalendar 获取并解析成功，返回日历和日程 | 2.8.90 | — | 否 | 未实现 | — |
| — | [`OnExecuteICalFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalFailure) | iCalendar 获取或解析失败 | 2.8.90 | — | 否 | 未实现 | — |
| — | [`OnExecuteICalProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICalProgress) | 指定 `--progress-notify` 时报告日历下载进度 | 2.8.90 | — | 否 | 未实现 | — |
| — | [`OnExecuteICal_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICal_SSLInfo) | 报告获取 iCalendar 时的 TLS 连接信息 | 2.8.90 | — | 否 | 未实现 | — |
| — | [`OnExecuteICal_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteICal_Info) | 指定 `--info` 时在日历解析前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| E169 | [`OnExecuteRSSComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSSComplete) | RSS 获取成功，逐条返回筛选出的订阅内容 | 作者与内容 2.4.10 | — | 否 | 支持 | 授权读取 RSS，回调保留请求标识并对返回内容使用外部权限 |
| E170 | [`OnExecuteRSSFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSSFailure) | RSS 获取或解析失败 | 是 | — | 否 | 支持 | 失败时报告请求标识和原因；自定义 On 前缀使用相应失败事件 |
| E171 | [`OnExecuteRSS_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSS_SSLInfo) | 报告获取 RSS 时的 TLS 连接信息 | 是 | — | 否 | 部分 | 可报告协商协议和密码套件，缺少证书主题、颁发者等字段 |
| — | [`OnExecuteRSS_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRSS_Info) | 指定 `--info` 时在 RSS 解析前报告传输信息 | 2.9.47 | — | 否 | 未实现 | — |
| — | [`OnExecuteWhoisComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWhoisComplete) | WHOIS 查询成功，返回结果及所经服务器 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteWhoisFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWhoisFailure) | WHOIS 查询失败，返回失败原因 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteRDAPComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPComplete) | RDAP 查询成功，返回 JSON 或文件路径 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteRDAPFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPFailure) | RDAP 查询失败，返回原因或 HTTP 状态码 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteRDAPProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAPProgress) | 指定 `--progress-notify` 时报告 RDAP 进度 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteRDAP_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAP_SSLInfo) | 报告 RDAP 查询服务器的 TLS 信息，不含引导查询 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteRDAP_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteRDAP_Info) | 指定 `--info` 且已尝试请求时报告 RDAP 传输信息 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteNetworkComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteNetworkComplete) | 按网络配置连接或断开成功，含已处于目标状态 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteNetworkFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteNetworkFailure) | 网络连接或断开失败，返回原因及系统错误码 | 2.9.53 | — | 否 | 未实现 | — |
| — | [`OnExecuteScheduleComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleComplete) | 添加或删除 Ghost 日程成功，返回操作和日程 UID | 2.8.91 | — | 否 | 未实现 | — |
| — | [`OnExecuteScheduleFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleFailure) | 添加或删除 Ghost 日程失败，返回原因和指定的 UID | 2.8.91 | — | 否 | 未实现 | — |
| — | [`OnExecuteScheduleGetComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteScheduleGetComplete) | 读取 Ghost 专用日程表，不含用户日程 | 2.8.91 | — | 否 | 未实现 | — |
| — | [`OnExecuteFileWatchChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteFileWatchChange) | 监视的文件或目录发生变化，合并短时间内的变更 | 2.8.91 | — | 否 | 未实现 | — |
| — | [`OnExecuteFileWatchFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteFileWatchFailure) | 文件或目录监视无法启动或继续，解除该项监视 | 2.8.91 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocketOpen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketOpen) | WebSocket 首次握手成功，不含重连 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocketReceive`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketReceive) | 收到完整的 WebSocket 文本或二进制消息 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocketReconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketReconnect) | WebSocket 异常断开后自动重连成功 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocketClose`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketClose) | WebSocket 正常关闭或强制中断，不含连接失败 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocketFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocketFailure) | WebSocket 首次握手失败或五次自动重连均失败 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocket_SSLInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocket_SSLInfo) | 首次 WSS 连接建立 TLS 后报告证书信息，无论升级成败 | 2.8.05 | — | 否 | 未实现 | — |
| — | [`OnExecuteWebSocket_Info`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExecuteWebSocket_Info) | 指定 `--info` 时报告首次 WebSocket 握手信息 | 2.9.47 | — | 否 | 未实现 | — |
| E172 | [`OnPingComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPingComplete) | 完成指定次数的 Ping，返回统计和逐次结果 | 是 | — | 否 | 未实现 | 不允许 Ghost 指定主机主动发出 ICMP 探测 |
| E173 | [`OnPingProgress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnPingProgress) | Ping 期间报告累计统计及已发送各次的结果 | 是 | — | 否 | 未实现 | 不允许 Ghost 指定主机主动发出 ICMP 探测 |
| E174 | [`OnNSLookupComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNSLookupComplete) | DNS 正向或反向查询成功，返回地址、主机名或记录 | 是 | — | 否 | 未实现 | 不提供由 Ghost 控制的独立 DNS 查询；普通 HTTP 的域名解析不触发该事件 |
| E175 | [`OnNSLookupFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNSLookupFailure) | DNS 查询失败，直接查询时附失败原因 | 是 | — | 否 | 未实现 | 不提供由 Ghost 控制的独立 DNS 查询；普通 HTTP 的域名解析不触发该事件 |

## 投递失败

代码：[app](../src/app.zig)、[session](../src/session.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E176 | [`OnRaisePluginFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRaisePluginFailure) | `raiseplugin` 向插件发起事件失败 | 是 | — | 否 | 支持 | 返回失败原因、插件标识、事件 ID 及原始引用；区分不存在、禁用和响应状态 |
| E177 | [`OnNotifyPluginFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyPluginFailure) | `notifyplugin` 向插件发送通知失败 | 是 | — | 否 | 支持 | 通知失败时按同样顺序反馈，插件的 NOTIFY 回复不执行脚本 |
| E178 | [`OnRaiseOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRaiseOtherFailure) | `raiseother` 向其他 Ghost 发起事件失败 | 是 | — | 否 | 支持 | 向发起方报告失败原因、目标、事件和原参数；多目标只列失败项 |
| E179 | [`OnNotifyOtherFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyOtherFailure) | `notifyother` 向其他 Ghost 发送通知失败 | 是 | — | 否 | 支持 | 通知投递失败时保留位置和原参数，区分不可达、交互受限和实际响应码 |

## 重叠与离屏

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E180 | [`OnOverlap`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOverlap) | 本 Ghost 的角色窗口重叠或解除重叠 | 是 | Ninix | 否 | 支持 | 本 Ghost 可见 Shell 矩形重叠关系改变时报告当前和旧的角色对列表 |
| E181 | [`OnOtherOverlap`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherOverlap) | 所有运行中 Ghost 的角色窗口重叠状态变化，含自身 | 是 | Ninix | 否 | 部分 | 仅同一控制器下可比较的窗口与坐标系；不探测独立进程管理的其他桌面宠物 |
| E182 | [`OnOffscreen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOffscreen) | 本 Ghost 的角色窗口越出工作区或返回 | 是 | Ninix | 否 | 支持 | 按角色报告被工作区截断的集合和上次集合，含完全恢复时的空集合 |
| E183 | [`OnOtherOffscreen`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherOffscreen) | 所有运行中 Ghost 的角色窗口越界状态变化，含自身 | 是 | Ninix | 否 | 部分 | 仅同一控制器下可比较的窗口与坐标系；不探测独立进程管理的其他桌面宠物 |

## 系统状态

代码：[app](../src/app.zig)、[lifecycle](../src/shiori/lifecycle.zig)、[session](../src/session.zig)、[live_types](../src/live_types.zig)、[preview/win32](../src/preview/win32.zig)、[translate](../src/sakura/translate.zig)、[preview/gtk](../src/preview/gtk.zig)、[desktop](../src/desktop.zig)、[player](../src/player.zig)、[sakura/catalog](../src/sakura/catalog.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E184 | [`OnNetworkHeavy`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkHeavy) | 远端服务器响应超时，报告超时限值和已用秒数 | 是 | Materia、CROW | 否 | 支持 | 脚本 HTTP/RSS 响应超时时先发超时事件，再发请求失败事件 |
| E185 | [`OnNetworkStatusChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkStatusChange) | 启动及联网状态变化时报告地址、类型、速率和计费方式 | 是 | — | 否 | 部分 | 基于本地接口变化，启动 NOTIFY；速度、计费状态等字段取决于平台 |
| — | [`OnNetworkAdapterChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNetworkAdapterChange) | 启动后网卡或连接配置状态变化时逐项通知 | 2.9.53 | — | 否 | 未实现 | — |
| E186 | [`OnScreenSaverStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScreenSaverStart) | 屏幕保护程序启动时发送通知 | 是 | — | 否 | 部分 | 依赖实际屏保服务，部分平台没有可执行文件路径和超时时间 |
| E187 | [`OnScreenSaverEnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnScreenSaverEnd) | 屏幕保护程序退出时报告名称、路径和等待时间 | 是 | — | 否 | 部分 | 依赖实际屏保服务，部分平台没有可执行文件路径和超时时间 |
| E188 | [`OnSessionLock`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionLock) | 登录会话锁定或快速切换用户时触发 | 2.5.50 | — | 否 | 支持 | 依赖 Windows WTS 或可用的 Linux 登录会话服务；普通窗口失焦不触发 |
| E189 | [`OnSessionUnlock`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionUnlock) | 从锁屏返回正常操作时触发 | 2.5.50 | — | 否 | 支持 | 依赖 Windows WTS 或可用的 Linux 登录会话服务；普通窗口失焦不触发 |
| E190 | [`OnSessionDisconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionDisconnect) | 快速切换至其他用户，离开当前会话 | 2.5.53 | — | 否 | 支持 | 由实际会话连接事件驱动，不从最小化状态猜测 |
| E191 | [`OnSessionReconnect`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSessionReconnect) | 快速切回原先仍在运行的用户会话 | 2.5.53 | — | 否 | 支持 | 由实际会话连接事件驱动，不从最小化状态猜测 |
| E192 | [`OnCPULoadHigh`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCPULoadHigh) | CPU 负载持续约达 80% 时报告当前负载率 | 2.5.56 | — | 否 | 支持 | 连续两次采样达到 80% 后通知；繁忙时延后并在投递前再检查 |
| E193 | [`OnCPULoadLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCPULoadLow) | CPU 高负载告警后降至 60% 以下 | 2.5.56 | — | 否 | 支持 | 曾报告高负载且采样低于 60% 时通知一次；反弹不误报低负载 |
| E194 | [`OnMemoryLoadHigh`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMemoryLoadHigh) | 内存占用率持续约达 80% 时报告当前占用率 | 2.5.56 | — | 否 | 支持 | 连续两次采样达到 80% 后通知；繁忙时延后并在投递前再检查 |
| E195 | [`OnMemoryLoadLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMemoryLoadLow) | 内存高占用告警后降至 60% 以下 | 2.5.56 | — | 否 | 支持 | 曾报告高负载且采样低于 60% 时通知一次；反弹不误报低负载 |
| E196 | [`OnDisplayChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayChange) | 启动及主屏分辨率或色深变化时报告色深、宽、高 | 是 | CROW、Ninix | 否 | 支持 | 桌面初次观测 NOTIFY，主显示器分辨率或色深变化后 GET |
| E197 | [`OnDisplayHandover`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayHandover) | 窗口初次定位及跨屏移动时报告角色和前后屏幕 | 2.4.09 | — | 否 | 支持 | 每个实际定位的角色报告初始显示器和跨屏前后位置 |
| E198 | [`OnDisplayChangeEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayChangeEx) | 启动及显示配置变化时逐屏报告边界、色深和任务栏 | 2.4.09；任务栏 2.6.35 | — | 否 | 部分 | 按显示器上报几何与可得的工作区；无法定位面板时不猜测边缘 |
| E199 | [`OnDisplayPowerStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDisplayPowerStatus) | 显示器开关或笔记本合盖时报告电源状态 | 2.4 起 | — | 否 | 部分 | 按系统可提供的显示器、合盖或电源事件上报；不是窗口是否离屏 |
| E200 | [`OnBatteryNotify`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryNotify) | 启动及电池状态变化时报告电量、续航和供电状态 | 是 | — | 否 | 支持 | 启动 NOTIFY，其后按状态变化 GET；电量、剩余时间与充电标志分别处理未知值 |
| E201 | [`OnBatteryLow`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryLow) | 电池进入低电量状态后追加通知，通常不高于三分之一 | 是 | — | 否 | 支持 | 进入低电量区间时追加通知，不在每次采样重复发送 |
| E202 | [`OnBatteryCritical`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryCritical) | 电量降至 5% 或以下时追加危急通知 | 是 | — | 否 | 支持 | 首次进入不高于 5% 的临界区间后通知 |
| E203 | [`OnBatteryChargingStart`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryChargingStart) | 电池开始充电时报告电池状态 | 是 | — | 否 | 支持 | 仅真实充电状态边沿触发；未知读数不等于停止充电 |
| E204 | [`OnBatteryChargingStop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBatteryChargingStop) | 电池停止充电时触发，不一定已充满 | 是 | — | 否 | 支持 | 仅真实充电状态边沿触发；未知读数不等于停止充电 |
| E205 | [`OnDeviceArrival`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDeviceArrival) | 检测到新设备时报告类型、名称、厂商和设备文件名 | 是 | — | 否 | 部分 | 限系统可见的可移除设备；不报告设备序列号等隐私信息 |
| E206 | [`OnDeviceRemove`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDeviceRemove) | 设备移除时报告类型、名称、厂商和设备文件名 | 是 | — | 否 | 部分 | 限系统可见的可移除设备；不报告设备序列号等隐私信息 |
| E207 | [`OnTabletMode`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTabletMode) | 启动及切换时报告系统是否处于平板模式 | 2.5.02 | — | 否 | 部分 | Windows 或提供平板模式状态的 KWin 桌面可用；不从是否有触屏推断 |
| E208 | [`OnDarkTheme`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDarkTheme) | 启动及主题切换时分别报告应用和系统的深色设置 | 2.5.02 | — | 否 | 支持 | 通过可用的系统主题服务分别报告应用和系统主题，启动 NOTIFY、变化 GET |
| — | [`OnDesktopWallpaperChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnDesktopWallpaperChange) | 启动及桌面壁纸或容器背景变化时报告背景和变化原因 | 2.8.86 | — | 否 | 未实现 | 拖入图片可触发文件拖放事件，但不订阅系统壁纸变更 |
| — | [`OnWindowModeChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnWindowModeChange) | 启动及切换时报告桌面、共享容器或独立容器模式 | 2.8.93 | — | 否 | 未实现 | 窗口最小化和还原不属于容器模式切换 |
| E209 | [`OnOSUpdateInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOSUpdateInfo) | 启动及系统更新后报告检查时间、执行时间与更新历史 | 2.5.02 | — | 否 | 部分 | Windows 本地历史，仅最近 8 条，SHIORI/2.x 最多 6 条；首次 NOTIFY，此后按实际执行更新时 GET，不联网查找更新 |
| E210 | [`OnRecycleBinEmpty`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinEmpty) | 脚本请求清空回收站后向发起方报告结果和数量变化 | 2.6.04；Ref4 2.6.35 | — | 否 | 部分 | Windows 仅允许经单次启动参数授权并两次确认的用户操作；同一控制器区分发起方和其他 Ghost。不可用或拒绝时反馈失败 |
| E211 | [`OnRecycleBinEmptyFromOther`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinEmptyFromOther) | 向其他运行中的 Ghost 通知脚本清空回收站的结果 | 2.6.35 | — | 否 | 部分 | Windows 仅允许经单次启动参数授权并两次确认的用户操作；同一控制器区分发起方和其他 Ghost。不可用或拒绝时反馈失败 |
| E212 | [`OnRecycleBinStatusUpdate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecycleBinStatusUpdate) | 启动及回收站内容变化时报告文件数、总大小及增减量 | 2.6.04；Ref4 2.6.35 | — | 否 | 部分 | 按实例在启动 NOTIFY，随后每三秒采样变化；Linux 只统计用户主目录回收站，相邻操作可能合并 |

## 区域选择

代码：[player](../src/player.zig)、[session](../src/session.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E213 | [`OnSelectModeBegin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeBegin) | 执行 `enter,selectrect` 后进入矩形框选模式 | 是 | — | 否 | 支持 | 进入矩形框选后，按角色报告 `rect` 模式 |
| E214 | [`OnSelectModeCancel`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeCancel) | 退出矩形框选时未选择或选区为空 | 是 | — | 否 | 支持 | 没有有效矩形时退出，报告角色和模式 |
| E215 | [`OnSelectModeComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeComplete) | 退出框选时返回选区的左、上、右、下坐标 | 是 | — | 否 | 支持 | 有效框选完成后返回 `左,上,右,下`，按逻辑坐标处理反向拖动 |
| E216 | [`OnSelectModeMouseDown`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeMouseDown) | 矩形框选期间按下鼠标键，报告指针坐标 | 是 | — | 否 | 支持 | 选择模式按下时报告角色、模式和局部坐标 |
| E217 | [`OnSelectModeMouseUp`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSelectModeMouseUp) | 矩形框选期间松开鼠标键，报告指针坐标 | 是 | — | 否 | 支持 | 选择模式释放时报告角色、模式和局部坐标 |

## 语音

代码：[stage](../src/stage.zig)、[session](../src/session.zig)、[shiori/reply](../src/shiori/reply.zig)、[lifecycle](../src/shiori/lifecycle.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E218 | [`OnSpeechSynthesisStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSpeechSynthesisStatus) | 启动及语音合成开关切换时报告是否启用 | 2.4.01 | — | 否 | 支持 | 启动时 NOTIFY；用户明确开启或关闭本地朗读时 GET |
| E219 | [`OnVoiceRecognitionStatus`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVoiceRecognitionStatus) | 启动及语音识别开关切换时报告是否启用 | 2.4.01 | — | 否 | 支持 | 启动时 NOTIFY；用户明确开始或结束单次本地识别时 GET |
| E220 | [`OnVoiceRecognitionWord`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVoiceRecognitionWord) | 识别到语音词汇时报告角色编号和识别出的词 | 2.4 | — | 否 | 部分 | 用户主动选择本地 WAV，由已安装的语音提供方离线识别并向当前 Ghost 返回；不常驻录音 |

## 其他事件

[播放器设置与验证](compatibility.md#播放器通知) · [原生事件](../src/media.zig) · [MPRIS](../src/media/linux.zig) · [GSMTC](../src/media/windows.zig)

代码：[preview/gtk](../src/preview/gtk.zig)、[preview/win32](../src/preview/win32.zig)、[desktop](../src/desktop.zig)、[session](../src/session.zig)、[interaction](../src/input/interaction.zig)、[translate](../src/sakura/translate.zig)、[router](../src/sstp/router.zig)、[player](../src/player.zig)、[app](../src/app.zig)、[runtime_properties](../src/session/properties.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E221 | [`OnKeyPress`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnKeyPress) | 角色窗口激活时按键 | 是 | Materia、CROW、Ninix | **是** | 支持 | 发送键名、虚拟键码、重复次数、焦点角色和修饰键；菜单、输入框和保留快捷键优先处理 |
| E222 | [`OnRecommendsiteChoice`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnRecommendsiteChoice) | 在菜单中选择推荐或门户网站 | 是 | Materia、CROW、Ninix | **是** | 支持 | 选择链接时发送名称、目标、横幅、类型、角色类别和从 0 开始的索引。无链接文字和分隔线计入索引，但不触发事件 |
| E223 | [`OnTranslate`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTranslate) | 将展开变量后的脚本交回 SHIORI 翻译 | 是 | Materia、CROW、Ninix | **是** | 部分 | 附原事件、引用及可得的发送者标志；不递归翻译，不将外部自报 `Owned` 当作已认证身份 |
| E224 | [`OnAITalk`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnAITalk) | 执行 `\a` 等操作请求随机对话 | 是 | — | 否 | 支持 | 脚本 `\a` 请求对话；旧规格辅助模式可由本体在空闲时请求，忙时不打断 |
| E225 | [`OnOtherGhostTalk`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnOtherGhostTalk) | 开启监听后收到其他 Ghost 的发言 | 是 | Ninix | 否 | 部分 | 按请求在发言前或后通知同一控制器的其他 Ghost，保留中断、通信、插件和外部来源；不转发私密会话，不自行认定 Owned SSTP |
| E226 | [`OnEmbryoExist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnEmbryoExist) | 启动时发现 Materia 已运行 | 是 | — | 否 | 部分 | Windows 初次启动时通过公开标识判断同机存在，不根据进程名猜测身份，不用于授权 |
| E227 | [`OnNekodorifExist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNekodorifExist) | 启动时发现猫どりふ已运行 | 是 | — | 否 | 部分 | Windows 初次启动时通过公开标识判断同机存在，不根据进程名猜测身份，不用于授权 |
| E228 | [`OnSoundStop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundStop) | 声音播放结束或播放窗口关闭 | 是 | — | 否 | 支持 | 本地音效自然结束或关闭播放窗口，传文件名与 `end` 或 `close`；普通 stop 不伪造自然结束 |
| — | [`OnSoundLoop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundLoop) | 循环播放即将进入下一轮 | 2.7.93 | — | 否 | 未实现 | — |
| — | [`OnSoundSpectrum`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundSpectrum) | 播放时定期通知音量、频谱和进度 | 2.9.18 | — | 否 | 未实现 | — |
| E229 | [`OnSoundError`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnSoundError) | 声音播放失败时报告错误 | 是 | — | 否 | 支持 | 本地音频解码或播放失败时报告操作、错误码、文件名和错误说明；用户选择的路径只回传给当前 Ghost |
| — | [`OnMusicPlayEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlayEx) | 通知播放器的曲名、艺人及扩展信息 | 2.7.55 | — | 否 | 部分 | 开启后监听 Linux MPRIS / Windows GSMTC；按可用字段附加专辑、专辑艺人、副标题、来源、时长和流派，无封面 |
| — | [`OnVideoPlayEx`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnVideoPlayEx) | 通知播放器或浏览器正在播放的视频信息 | 2.7.59 | — | 否 | 部分 | 可单独开启。识别到的视频和浏览器播放只发此事件，来源不明时无法可靠分类 |
| — | [`OnMusicPlay`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnMusicPlay) | 扩展音乐事件无响应时通知曲名和艺人 | 2.7.55 | — | 否 | 支持 | 原生 `OnMusicPlayEx` 返回 `204` 后传标题与艺人，无艺人时保留空项；另有独立 SSTP `GIVE Song` 映射 |
| E230 | [`OnTextDrop`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnTextDrop) | 将文本拖放到角色上 | 是 | — | 否 | 支持 | 文本投递到接收角色，换行转换为 SOH，按外部、私密数据处理 |
| E231 | [`OnShellScaling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnShellScaling) | 调整外壳缩放比例后通知新旧倍率 | 是 | — | 否 | 支持 | 倍率变化时发横向新旧、纵向新旧百分比；动画以目标值通知，不逐帧报告 |
| E232 | [`OnBalloonScaling`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnBalloonScaling) | 调整气泡缩放比例后通知新旧倍率 | 2.5 | — | 否 | 支持 | 气球用户倍率实际变化时通知，独立于 Shell 倍率 |
| E233 | [`OnLanguageChange`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnLanguageChange) | 启动时或语言设置改变时通知语言信息 | 2.5 | — | 否 | 部分 | 3.0 启动时 `NOTIFY`，切换实际语言时 `GET`；传显示名称、语言代码与可用的外部文件目录，帮助 URL 留空 |
| E234 | [`OnResetWindowPos`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnResetWindowPos) | 菜单重置外壳位置前允许 Ghost 接管 | 2.7 RC1 | — | 否 | 支持 | 菜单重置时先问 Ghost；无脚本才做默认重置，脚本重置不会递归 |
| E235 | [`OnExtractArchiveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExtractArchiveComplete) | 脚本解压成功后通知文件数及大小 | 2.7.23 | — | 否 | 支持 | 带异步标识时返回名称、文件数、ZIP 字节数和解压后字节数；On 开头的标识改用自定义回调 |
| E236 | [`OnExtractArchiveFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnExtractArchiveFailure) | 脚本解压失败后报告原因 | 2.7.23 | — | 否 | 支持 | 返回异步标识和错误原因；On 开头的标识使用对应 Failure 事件 |
| E237 | [`OnCompressArchiveComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCompressArchiveComplete) | 脚本压缩成功后通知文件数及大小 | 2.7.23 | — | 否 | 支持 | 带异步标识时返回名称、文件数、ZIP 字节数和解压后字节数；On 开头的标识改用自定义回调 |
| E238 | [`OnCompressArchiveFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnCompressArchiveFailure) | 脚本压缩失败后报告原因 | 2.7.23 | — | 否 | 支持 | 返回异步标识和错误原因；On 开头的标识使用对应 Failure 事件 |
| — | [`OnInternalSaoriComplete`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInternalSaoriComplete) | 异步调用内置 SAORI 模块成功后返回结果 | 2.9.13 | — | 否 | 未实现 | — |
| — | [`OnInternalSaoriFailure`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnInternalSaoriFailure) | 异步调用内置 SAORI 模块失败后报告原因 | 2.9.13 | — | 否 | 未实现 | — |
| — | [`property.get`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#property.get) | 读取指定运行中 Ghost 的扩展属性 | 2.7.85 | — | 否 | 部分 | 仅查询当前 Ghost 的 `ext.*`，以 `200` 响应的 `Value` 填入回调，不跨 Ghost 查询 |
| — | [`property.set`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#property.set) | 写入指定运行中 Ghost 的扩展属性 | 2.7.85 | — | 否 | 部分 | 仅向当前 Ghost 发送属性名和值，不跨 Ghost 写入，也不区分返回状态 |

## 启动与状态通知

代码：[lifecycle](../src/shiori/lifecycle.zig)、[session](../src/session.zig)、[preview/win32](../src/preview/win32.zig)、[desktop](../src/desktop.zig)、[app](../src/app.zig)、[router](../src/sstp/router.zig)、[events](../src/shiori/events.zig)、[library](../src/library.zig)、[stage](../src/stage.zig)、[wardrobe](../src/stage/wardrobe.zig)。

| 2025 | 事件 ID | 触发条件或用途 | SSP | 其他本体 | 核心 | YASSP | 实现边界 |
| --- | --- | --- | --- | --- | :---: | --- | --- |
| E239 | [`basewareversion`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#basewareversion) | 通知基座版本、名称和详细版本号 | 是 | CROW、Ninix | 否 | 支持 | 启动时依次发送版本、`YASSP` 和数字版本号，例如 `0.5.0`、`YASSP`、`500` |
| E240 | [`hwnd`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#hwnd) | 按角色通知外壳和气泡的窗口句柄 | 是 | Materia | 否 | 部分 | Windows 桌面窗口创建及新增角色时发送；Reference0 是外壳句柄，Reference1 是气球句柄，按角色编号以 SOH 分隔，空缺保留空槽。编号大于 65535 的角色不列入通知 |
| E241 | [`uniqueid`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#uniqueid) | 通知运行中 Ghost 的唯一标识 | 是 | Materia | 否 | 支持 | 每次启动生成随机 ID；通知该 ID 不代表支持 Owned SSTP |
| E242 | [`capability`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#capability) | 逐项通知支持的 SHIORI 扩展头 | 是 | — | 否 | 支持 | 声明请求头 `SenderType`、`SecurityLevel`、`Status`、`BaseID` 和响应头 `ValueNotify` |
| E243 | [`ownerghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#ownerghostname) | 通知当前 Ghost 名称 | 是 | Materia、CROW | 否 | 支持 | 启动时按引擎字符集发送，保留空位；不会为了一个不可编码的名称覆盖 Ghost 明确指定的 SHIORI 编码 |
| E244 | [`otherghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#otherghostname) | 通知其他运行中的主角名和双方表面编号 | 是 | Materia、CROW | 否 | 支持 | 同一管理进程内按 Ghost 列出；启动、退出或表面变化时更新，可发空列表 |
| E245 | [`installedsakuraname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedsakuraname) | 在 Ghost 名单前通知已安装的主角名 | 2.6.47 | — | 否 | 支持 | 与 Ghost 名单同序；缺少 `sakura.name` 时使用 Ghost 名 |
| E246 | [`installedkeroname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedkeroname) | 在 Ghost 名单前通知已安装的搭档名 | 2.6.47 | — | 否 | 支持 | 与 Ghost 名单同序；没有搭档名时保留空项 |
| E247 | [`installedghostname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedghostname) | 通知已安装的 Ghost 名单 | 是 | Materia、CROW、Ninix | **是** | 支持 | 启动及安装刷新时发送当前配置目录中的名单 |
| E248 | [`installedshellname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedshellname) | 通知已安装的外壳名称 | 是 | CROW、Ninix | 否 | 支持 | 启动及安装刷新时列出当前 Ghost 的外壳 |
| E249 | [`installedballoonname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedballoonname) | 通知已安装的气泡名称 | 是 | CROW、Ninix | 否 | 支持 | 启动及安装刷新时列出当前配置目录中的气球 |
| E250 | [`installedheadlinename`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedheadlinename) | 通知已安装的 RSS 或新闻源名称 | 是 | — | 否 | 支持 | 启动与资源刷新时列出已安装的 Headline 与 RSS 名称 |
| — | [`installedcalendarskinname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedcalendarskinname) | 通知已安装的日历皮肤名称 | 2.8.93 | — | 否 | 未实现 | — |
| — | [`installedcalendarpluginname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedcalendarpluginname) | 通知已安装的日历插件名称 | 2.8.93 | — | 否 | 未实现 | — |
| E251 | [`installedplugin`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#installedplugin) | 通知已安装插件的名称和 ID | 是 | — | 否 | 支持 | 每个引用为插件名、SOH、插件 ID；不为生成清单而加载插件 |
| E252 | [`configuredbiffname`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#configuredbiffname) | 通知已配置的邮件检查账户名 | 2.5 | — | 否 | 支持 | 只发送当前 Ghost 获准使用的本地摘要账户别名，未授权时为空清单 |
| E253 | [`ghostpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#ghostpathlist) | 通知 Ghost 存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E254 | [`balloonpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#balloonpathlist) | 通知气泡存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E255 | [`headlinepathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#headlinepathlist) | 通知新闻源存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E256 | [`pluginpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#pluginpathlist) | 通知插件存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E257 | [`calendarskinpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#calendarskinpathlist) | 通知日历皮肤存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E258 | [`calendarpluginpathlist`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#calendarpluginpathlist) | 通知日历插件存放目录的绝对路径 | 是 | — | 否 | 支持 | 启动和清单刷新时按资源类别发送实际目录绝对路径，包含配置目录内分组 |
| E259 | [`rateofusegraph`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#rateofusegraph) | 通知各 Ghost 的使用统计及周报、月报 | 是 | — | 否 | 部分 | 按本地成功启动次数、分钟和时长占比发统计；无旧版未生成的周报和月报 |
| E260 | [`enable_log`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#enable_log) | 通知 SHIORI 内部日志开关状态 | 是 | — | 否 | 支持 | 用户在开发者工具切换 SHIORI 内部日志时发送 1 或 0，关闭工具时请求复原 |
| E261 | [`enable_debug`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#enable_debug) | 通知 SHIORI 调试模式开关状态 | 是 | — | 否 | 支持 | 开发者模式中显式切换 SHIORI 调试状态，关闭时请求复原 |
| E262 | [`OnNotifySelfInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifySelfInfo) | 通知自身、角色、当前外壳和气泡信息 | 是 | CROW | 否 | 支持 | 启动及更换 Shell 或气球时更新自身信息；内置气球名称与路径为空 |
| E263 | [`OnNotifyBalloonInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyBalloonInfo) | 通知当前气泡名称、路径和各角色表面编号 | 是 | — | 否 | 支持 | Ref2 按 `角色:编号,编号` 并以空格分组；无资源时为空 |
| E264 | [`OnNotifyShellInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyShellInfo) | 通知当前外壳名称、路径和表面编号 | 是 | — | 否 | 支持 | Ref2 列出可用的表面编号，以逗号分隔，无资源时为空 |
| E265 | [`OnNotifyDressupInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyDressupInfo) | 启动时及换装后通知所有部件的状态 | 是 | — | 否 | 支持 | 启动用 `NOTIFY`，换装后用 `GET`；逐项含角色、类别、部件、选项、开关和缩略图路径 |
| E266 | [`OnNotifyUserInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyUserInfo) | 启动或资料更新时通知称呼、姓名、生日及性别 | 是 | — | 否 | 支持 | 仅向当前获准的 Ghost 发送主动填写的称呼、全名、生日和性别，启动与修改时用 NOTIFY；撤销时清空，不读系统账号 |
| — | [`OnNotifyHolidayInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyHolidayInfo) | 启动时若当天有节日则通知节日名、日期和国家 | 2.9.11 | — | 否 | 未实现 | — |
| E267 | [`OnNotifyOSInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyOSInfo) | 通知操作系统、处理器、内存和开机时长 | 是 | — | 否 | 支持 | 启动前发送实际 OS、CPU、内存和运行时长；没有可靠数据的字段留空 |
| E268 | [`OnNotifyFontInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyFontInfo) | 通知系统已安装的字体名称 | 是 | — | 否 | 支持 | 启动时按接收方编码发送去重的可用字体族名，不传文件路径 |
| E269 | [`OnNotifyInternationalInfo`](https://ukatech.shillest.net/ukadoc-spec/list_shiori_event.html#OnNotifyInternationalInfo) | 通知时区偏移、夏令时、国家和语言 | 是 | — | 否 | 支持 | 按本地时间提供 UTC 反向分钟偏移、夏令时和可得的地区及语言 |
