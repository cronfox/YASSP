# YASSP 上手指南

本文适用于 [YASSP v0.5.1](https://github.com/cronfox/YASSP/releases/tag/v0.5.1)。Linux 可直接运行[单文件 AppImage](#linux-预编译包)。使用 `.tar.gz` 或 `.zip` 时请完整解压到新目录，保留可执行文件旁的界面库、包装器、`i18n/` 和 Linux 包中的 `data/`。版本差异见[更新日志](../CHANGELOGS.MD#051)。

**双击 `yassp` / `yassp.exe` 即启动桌面角色，不需要子命令。** 只看立绘用 `render` 或 `preview`，排入自己指定的文字用 [`balloon`](balloon.md)。这三个工具不启动 Ghost。`boot`、`request`、`snapshot` 是短时诊断，保留原始回复，不会播放对话。各项 SSP 兼容程度和验证方法见[兼容性说明](compatibility.md)。

## 准备桌面角色

可用[本地 NAR 安装](#安装-nar)，也可以手动解包。启动参数 `--profile 绝对路径` 可直接指定这次使用的数据根目录。未指定时按以下优先级选取**唯一**目录，不会合并不同目录中的包，也不会搜索启动时的工作目录：

1. 环境变量 `YASSP_HOME` 非空时直接使用该绝对路径，不再追加 `YASSP`。相对路径报 `InvalidDataRoot`。
2. 可执行文件旁有普通文件 `.portable` 时，使用可执行文件所在目录。它可以是空文件。
3. 安装模式：Linux 使用 `$XDG_DATA_HOME/YASSP`，变量为空或不是绝对路径时用 `$HOME/.local/share/YASSP`。Windows 使用 `%APPDATA%\YASSP`。macOS 目录约定为 `~/Library/Application Support/YASSP`，尚无 macOS 桌面后端。

```text
YASSP/
  ghost/
    my-ghost/
      ghost/master/descript.txt
      ghost/master/              引擎与辞书
      shell/master/              立绘
  balloon/
    my-balloon/descript.txt
    my-balloon/balloons0.png
```

没有安装 Balloon 时使用内置的简易文字气球。未安装 Ghost 时，桌面启动会打开[管理器](#管理器)，不自动联网安装。可执行文件不必放在数据目录中。每个数据目录有独立的实例锁 `.yassp.lock` 和启动记录 `.yassp-state`；锁由系统释放，不要删除锁文件来解决重复启动。重复启动唤起原实例，不重载 Ghost。普通启动优先使用上次成功运行且仍在目录中的 Ghost，找不到或启动失败时再尝试默认 Ghost 和其余已安装包。

手动解包的 Ghost 默认使用 `ghost/master/descript.txt`。没有 `master` 目录、包根也没有 `descript.txt` 时，若 `ghost/` 下只有一个子目录带有 `descript.txt`，且声明了 `type,ghost`，就使用这个目录。例如 `ghost/night/descript.txt` 中的 `icon,face.ico` 指向 `ghost/night/face.ico`。有多个候选时不自动选取，也不会从另一个目录补找缺失的引擎或图标。制作 NAR 时仍使用标准 `ghost/master` 布局。

启动引擎前会在 Ghost 描述文件所在目录下准备 `profile/` 存档目录，已有内容不清空。该目录属于这个 Ghost，不是整个 YASSP 的数据根。单行输入框保留同一个气球中的问题和选项，支持脚本以 `\![close,inputbox,ID]` 关闭指定输入框。

```sh
# 直接指定一个包。--trace 在标准错误显示 SHIORI 方法和事件 ID。
zig-out/bin/yassp --ghost /path/to/ghost --balloon /path/to/balloon --trace
# 独立配置，以下目录下直接放 ghost/ 和 balloon/
YASSP_HOME="$HOME/test-profile" zig-out/bin/yassp
```

`--ghost` 之后可以跟多个目录或已安装包的名称。双击角色触发 `OnMouseDoubleClick`，常见 Ghost 会在气球里给出自己的菜单。右键先交给 Ghost；没有脚本处理时，宿主菜单提供缩放、对话、换装、切换或呼叫其他 Ghost、关闭等操作。伙伴菜单较短。方向键和回车选择，Esc 关闭菜单。`Ctrl+W` 关闭当前 Ghost，`Ctrl+Q` 全部退出。点击选项或锚点可继续对话；点击等待中的气球继续 `\x`，输入框按回车提交或 Esc 取消。不要把静态 `preview` 的快捷键当成角色按键。

常驻模式自动发送初始化、启动、时钟和关闭事件。`OnFirstBoot` 返回 204 时转到 `OnBoot`；`\![raise,OnExample,A,,C]` 产生三个按位置编号的参数，非空新回复替换当前脚本。`embed` 在当前位置插入回复，`notify` 忽略普通 `Value`。事件指令按播放时刻执行，不会预先执行 `\e` 后的内容。秒、分钟事件在说话或等待选择时以 `NOTIFY` 发送。`--headless` 不创建窗口，仍运行同一事件循环。

`\![quicksection]` 或 `\![quicksection,true]` 开始即时显示，`false` 结束；也识别旧拼写 `quicksession`。即时显示只跳过逐字延迟，不会跳过脚本中的显式等待。

## 独立窗口和移动

常驻模式下，每个角色都有自己的外壳（Shell）窗口和气球（Balloon）窗口。双人 Ghost 的主角和搭档可以放在不同位置，不会随着对方的台词重新排队。

Linux 在休眠唤醒或切换显示器时，如果桌面暂时没有可用显示器，YASSP 会保留上次有效布局，等工作区恢复后重新定位。运行日志中的 `display.suspended` 和 `display.resumed` 分别表示等待和恢复，不代表 Ghost 已经退出。

- 没有保存位置时，角色默认站在工作区底边，避开任务栏或面板。向上拖离超过 16 个窗口坐标单位可自由摆放，拖回底边附近会重新吸附。「重置位置」也会恢复贴边。调整倍率时，已吸附的角色仍贴边。
- `descript.txt` 里的 `seriko.alignmenttodesktop` 可指定 `top`、`bottom`、`left`、`right` 或 `free`，也可加 `sakura.`、`kero.` 或 `charN.` 前缀。Shell 的设置优先于 Ghost。明确指定顶边或底边时，手动拖动沿该边移动；`free` 不吸附。脚本仍能主动移动角色。
- 拖动角色，它的气球跟随，粘连组中的其他角色也可一起移动。拖动气球的空白处，只调整这个气球相对角色的位置。松开鼠标不会跳过对话或选中链接。
- 松开鼠标后保存角色的手动位置或气球的相对偏移，重启时按角色恢复。右键主角 →「功能」→「重置位置」恢复角色布局并清除已保存的拖动偏移。
- 选项、锚点和 `nodrag` 区域不启动拖动。Ghost 可用 `\![lock,balloonmove]` / `\![unlock,balloonmove]` 管理当前角色的气球拖动；描述文件的 `balloon.dontmove` 限制仍有效。
- 右键按住角色划动可触发手势，不会拖走角色。例如「梵鐘2.0/MMOBPG」可按住右键向左再向右划动，松开时敲钟；也可以双击钟身，在菜单中选择「鳴らす」。

本地 Ghost 可以用下面的 SakuraScript 测试移动：

```text
\0\![move,--base=me,--X=100,--time=500]向右移动后说话。\e
\1\![moveasync,--base=me,--Y=-40,--time=600,--event=slide]边移动边说话。\e
\0\![set,balloonalign,top]\![set,balloonoffset,@0,@-20]把气球再往上移。\e
```

`move` 等待完成，`moveasync` 不等待；`\![moveasync,cancel]` 停止当前角色的移动。省略坐标表示该轴不动，`0` 则指向基准点。支持工作区、主屏工作区、全局坐标、自身和同一 Ghost 的其他角色作为基准。指定 `--event=` 才发送完成或中断事件，详见[事件表](shiori-events.md)。外部 SSTP 脚本不能直接控制窗口移动。

在支持自由定位的桌面，Ghost 可临时把角色锁在工作区上、下、左、右任一边，也可将多个角色分组一起移动。例如 `\![set,alignmenttodesktop,left]` 贴住左边，`\![set,alignmenttodesktop,free]` 解除吸附。每个 Shell 的「角色自由移动」可跟随 Ghost、强制自由或强制限制。气球仍是独立窗口；关闭拖动修正只影响气球的位置调整。

`balloonoffset` 的普通数值覆盖描述文件偏移，前缀 `@` 表示在原偏移上累加；两个方向都另外保留用户的拖动偏移。`\![set,balloonoffset]` 取消脚本偏移，`\![execute,resetballoonpos]` 清除所有气球的拖动偏移，`\![execute,resetwindowpos]` 只恢复角色位置。

Windows 和 X11 使用独立顶层窗口。原生 Wayland 在已安装 `gtk-layer-shell`（Ubuntu：`libgtk-layer-shell0`）且合成器支持 layer-shell v4 时可独立定位。启动 Ghost、弹出气球或重新显示角色时不会主动取得键盘焦点。要向 Ghost 输入文字或使用快捷键，先点击角色或气球。

没有相应库或协议时，Wayland 下每个角色使用一个普通顶层窗口，气球是跟随该角色的独立子表面。仍可分别拖动，但合成器决定新窗口的焦点、角色位置和任务切换器列表，无法保证不抢焦点、贴边或隐藏条目，脚本移动角色会得到取消结果。此模式不会自动切换到 XWayland。

静态 `balloon --shell … --preview` 和 PNG 导出仍是一张合成图，不能像常驻窗口那样分别拖动。

### 键盘模拟手柄

点击角色或气球使它获得焦点。本地 Ghost 可以在 `OnInitialize` 的 `ValueNotify` 或普通回复中发送：

```text
\![gamepad,keyassign,w,LeftStickY+]\![gamepad,keyassign,s,LeftStickY-]\![gamepad,keyassign,space,A]
```

按住空格只产生一次 `OnGamepadButtonDown`，松开产生 `OnGamepadButtonUp`。同时按住 W 和 S 时摇杆回中。虚拟手柄编号为 `4`，事件的最后一项 `Reference` 是 `keyboard`。`\![gamepad,keyunassign,space]` 解除一个键，`\![gamepad,keyclear]` 清空当前 Ghost 的映射。切换 Shell 不清空映射；重载 SHIORI 后需重新注册。

同一 YASSP 实例中，**所有绑定了该键的活跃 Ghost** 都能按自己的映射收到手柄事件。已绑定的键不重复发送 `OnKeyPress`。切换到其他应用时释放按住的键；不会读取其他应用或编辑框中的输入。不接收实体手柄。详见[手柄事件对照](shiori-events.md#手柄)。

## 管理器

右键主角 → **功能 → 管理器**，或在角色窗口按 `Ctrl+E`。一个数据目录只开一个管理器。标题栏显示它当前控制的 Ghost。换一个角色按 `Ctrl+E` 会切过去；该 Ghost 退出时，管理器转到其他仍在运行的角色。`yassp --explorer` 也可唤起同一窗口。

启动前挑选角色：运行 `yassp --explorer`，或在「本体设置 → 常规」打开启动时选择 Ghost。选中一个或多个 Ghost 后点「运行」；直接关闭就退出，选择前不会加载引擎。空列表可以先用「文件 → 安装」或拖入本地 NAR。`--ghost` 显式指定角色时跳过选择，`--headless` 不打开管理器。

| 操作 | 用法 |
| --- | --- |
| 查找 | `Ctrl+F` 输入名字、作者、路径、主角或搭档名。空格分词，须全部命中；忽略大小写、全半角和假名差异。回车回到列表，Esc 先清空搜索 |
| 整理列表 | 单击列头排序，右击列头选择可见列。Ctrl / Shift 多选，`Ctrl+A` 全选，`Ctrl+C` 复制第一项信息。`Ctrl+D` 切换收藏，外壳除外。列宽、列表偏好和窗口布局保存在 `.yassp-explorer.json` |
| 切换或调用 | 在「种类」中切换列表，双击、回车或 `Ctrl+H` 执行主操作。`Ctrl+G` 另行呼叫所选 Ghost。查看其他 Ghost 的外壳时不能直接切换。换装按角色和外壳区分 |
| 资源文件 | `F5` 重新扫描，`Ctrl+O` 打开目录，`Ctrl+J` 访问配布网站。右键查看纯文本说明或将包移到分组。空分组名表示主目录，其他组位于 `groups/<组名>/{ghost,balloon,headline,plugin}/` |
| 移除 | `Delete` 后须明确确认，使用系统回收站，不做永久删除。正在使用的资源、启用的插件、`master` 与最后一个外壳受保护。Linux 需要资源与用户回收站位于同一文件系统 |
| 默认项与快捷方式 | 可指定默认 Ghost、默认气球和未指定接收者时优先发言的 Ghost。再次选择同一默认项可清除。可按需创建桌面快捷方式或登录启动项，不覆盖已有文件。要取消自动启动，请在系统启动项中移除创建的快捷方式 |

本地 Ghost 可用 `\![open,ghostexplorer]`、`\![open,shellexplorer]`、`\![open,balloonexplorer]`、`\![open,dressupexplorer]`、`\![open,pluginexplorer]`、`\![open,headlinesensorexplorer]`、`\![open,calendarskinexplorer]`、`\![open,calendarpluginexplorer]` 打开相应列表。外部 SSTP 不能借这些指令打开窗口。`open,explorer` 指文件管理器，不是此窗口。

### 插件、订阅和日历

- 插件列表支持启用、停用和「设置／执行」。后者向选中插件发送 `OnMenuExec`，由插件决定如何响应。停用会卸载该插件，并阻止 Ghost 脚本再次调用。开发者模式下可单独记录调用。**只运行可信的本机模块**，进程隔离不是权限沙箱。
- 新闻列表选择站点后执行朗读。支持 HEADLINE/2.0 模块和 `type,rss` 的 RSS / Atom 源。RSS 描述文件用 `url` 指站点、`feed` 指订阅地址。订阅数据按外部内容处理；Ghost 没有提供台词时，以普通文字显示标题。
- 在角色窗口按 `Ctrl+D` 或用 `\![open,calendar]` 打开日历。选中日期按系统区域格式显示（Linux 的 `LC_TIME`、Windows 的短日期），不随 YASSP 界面语言改变。
- 在管理器的「日程传感器」中选择来源并确认联网；`calendar/plugin/<目录>/descript.txt` 可用 `name` 和 `url` 指向 iCalendar。日历视图列出缓存中的事件，支持切换皮肤的配色和一周起始日。通过「用日历应用打开」把 `.ics` 交给系统关联的 PIM 客户端。这里不直接修改外部客户端的日程，不展开周期规则，也不执行来自订阅的脚本。
- 语言列表支持 YASSP `.lang` 文件：同一代码按数据根 `i18n/`、已安装的 `data/language/<包>/`、可执行文件旁的 `i18n/`、内置翻译依次优先。仅含 SSP 语言资源的包不能直接切换。若本体设置中有未应用的草稿，先关闭设置窗口再用管理器切换语言。

### 邮箱和日历提供方

YASSP 不登录邮箱，也不读取信件。要让指定 Ghost 取得本地邮件统计，先在终端对**实际安装的包**生成一份授权配置：

```sh
./zig-out/bin/yassp biff-config /path/to/ghost/demo pim work 工作
```

参数依次是包根目录、提供方、账号 ID 和显示给 Ghost 的别名。命令只读安装信息，将 JSON 写到标准输出，不启动引擎，也不修改设置。核对输出中的 `ghost` 和 `ghost_name` 后，再将整份 JSON 以 UTF-8 保存为数据根目录下的 `.yassp-biff.json`。已有配置时，保留相同的 `provider`，只把新项加入 `accounts`，不要覆盖其他授权。

授权同时校验路径、名称、包 UUID（若有）及 `owner` 中的安装标识。替换目录或修改主描述文件后需要重新核对并生成授权；旧的仅路径配置不能沿用。**不要在启动脚本中自动重新授权。**

让邮件客户端或本地适配器在数据根目录写入 `.yassp-biff-pim.work.json`，建议以新文件原子替换旧文件：

```json
{"count":12,"bytes":43820,"new":2}
```

`count` 是邮件总数，`bytes` 是总字节数，`new` 不得大于 `count`。提供方名和 ID 限 1～64 个 ASCII 字母、数字、短横线或下划线。每个 Ghost 最多 32 个不同别名。选择「检查邮件」中的别名或全部账户，或由该 Ghost 发送 `\![biff,工作]`。没有可读快照会报告失败，不会把它当作零封新信。删除授权可停止后续查询；更新快照和撤销已交付的数据是两件事。

日历可显示本地缓存中的日程、在开始前五分钟提醒，悬停标记日期时通知 Ghost。要新建日程，先让外部 PIM 监看一个单独的本地收件目录。在日历中选择日期，填入提供方名称、该目录的绝对路径、标题和可选的本地时间，再勾选单次授权并提交。每次写入一份新的 `.ics`，不覆盖原有文件。“已交付”只表示文件已写入，不代表外部客户端已导入。订阅、双击日期、用外部应用打开文件都不等于提交。

### 更新和分发

需要代理时，在启动 YASSP 前用 `YASSP_HTTP_PROXY=http://127.0.0.1:8080` 指定自己的无凭据 HTTP 代理，再从「选项」勾选「资源管理器下载时使用代理」。默认关闭，本次运行有效。只影响之后由用户确认的管理器更新、新闻和日历下载，不改变系统代理、已开始的任务或 Ghost 自己的脚本请求。不支持用户名、密码、路径或查询参数。

右击有 `homeurl` 的 Ghost 可先「检查更新」，不会替换已安装文件。`Ctrl+U` 确认后手动更新；运行中或受保护的资源不能替换。支持 HTTP(S) 目录下的 `updates2.dau` 和 `updates.txt`。先下载到临时目录，验证清单、文件大小和摘要，再替换并保留旧目录到 `.yassp-backups/`。删除清单只移除能由旧清单和未改变的文件摘要确认的分发文件。**摘要只能检查一致性，不能证明发布者身份**。只更新可信来源，优先使用 HTTPS。

[开启开发者模式](#关于与开发者选项)后可在「功能」制作更新清单、NAR、两者或 ZIP + `updates.txt`。归档应保存到源包以外的新文件；ZIP 旁还需要空出的 `updates.txt` 文件名。为 Ghost 制作清单会同时写入包根和 `ghost/master/`。生成前请检查 `.narignore`、`.updateignore`、`.narinclude`、`.updateinclude`；支持常见通配符和 `include:`，不支持的规则会报错。内置过滤会排除 `profile` 等常用存档目录，分发前仍须自行检查私有数据。

## 本体设置

**右键主角 → 选项 → 本体设置…**，或在角色窗口按 `Ctrl+,`。即使 Ghost 接管右键，仍可用快捷键。如果输入法占用了 `Ctrl+,`，可在默认右键菜单中依次按 `N`、`P`。设置是主进程管理的独立窗口，不占用角色的气球。再次打开会唤起同一个窗口。不同数据根目录各自保存设置。 本次运行中重新打开设置会回到上次的页面。Ghost 可用 `\![open,configurationdialog,talk]` 直接打开「对话与气球」；没有对应选项的 SSP 页只显示说明。

右键菜单的「功能」包含对话、关闭气球和重置位置；「选项 → 总在最前」只切换当前 Ghost 的置顶状态。主菜单中的外壳缩放、气球缩放也只调整当前 Ghost。自定义菜单标题或隐藏项目的 Ghost 可能显示不同的名称和选项。

「门户网站」和「推荐网站」中没有网址的分组标题和致谢条目会显示为灰色，不能点击。即使列表里只有这类条目，也可以展开阅读。

菜单背景、选中行和左侧栏可分别使用 `menu.background.bitmap.filename`、`menu.foreground.bitmap.filename`、`menu.sidebar.bitmap.filename` 指定的本地 PNG。打开菜单时，SHIORI 返回的资源优先于当前 Shell 的 `descript.txt`，其次是 Ghost 的 `descript.txt`。SHIORI 图片从 Ghost 描述文件所在目录读取；描述文件指定的菜单图片先查当前 Shell，再查 Ghost 描述文件所在目录。关闭「使用 Ghost 指定的菜单标题和显示方式」可恢复系统菜单。

用鼠标或键盘在切换、呼叫、最近使用、外壳、气球和换装子菜单中选择条目，或把鼠标停在管理器的资源行上，可以在工作区右下角预览缩略图。Ghost 先在该 Ghost 的 `descript.txt` 所在目录找 `thumbnail.png`，再找 `thumbnail.pnr`；两者都没有时才按同样的顺序查包根目录。外壳和气球只查各自的目录，气球还支持 `thumbnail.jpg`、`thumbnail.jpeg` 以及名为 `thumbnail.png` 的 JPEG。气球的 PNR 缩略图按左上角像素的 RGB 取透明色。换装使用部件指定的缩略图。切换到无图条目或关闭菜单会收起预览。没有 layer-shell 的 Wayland 桌面将预览放在所属窗口右下角。

「信息 → 关于此气球」打开当前气球说明。气球选择、推荐 Ghost 警告、输入框快捷键和编码设置见[气球指南](balloon.md#选择说明与移除)。

**右键主角 → 选项 → Ghost 设置…** 可固定当前 Ghost 的置顶、外壳和气球倍率。在管理器中右击一行 Ghost 也能打开，包括启动前的选择窗口。勾选要单独设置的项，未勾选的项跟随本体默认值；「恢复默认」清除本窗口的覆盖，按「应用」或「确定」才保存。取消不撤销上一次已应用的修改。没有启动的 Ghost 在下次启动时生效。

手动选择按 Ghost 保存到数据根下的 `.yassp-ghosts.json`，包括置顶、外壳和气球倍率、外壳、气球、换装、拖动位置、对话与渲染偏好、默认编码、单独授权的资料及 Linux 的 Wine 前缀。脚本临时改变的状态不覆盖这些选择。再次启动时只恢复仍在当前目录清单里的资源；命令行 `--balloon` 仅在本次运行中优先。

- **常规**：在“界面语言”下拉框中选择语言，或点击“导入语言文件…”（`Ctrl+O`）。关闭 Ghost 菜单覆盖也能找回被隐藏的外壳和换装项，不影响 Ghost 的鼠标事件。
- **播放通知**：音乐、视频与浏览器分开设置，详情见[播放通知](#播放通知)。
- **显示**：默认置顶、外壳倍率和气球倍率（分别为 25%～300%）。修改其中一项并应用，没有固定该项的 Ghost 同步这一项，替换以前的右键快捷调整。已在 Ghost 设置中固定的值保持不变。
- **显示 → 在任务栏和 Alt+Tab 显示主角色**：默认关闭，角色和气球都不单列，设置和管理器不受影响。开启后每个 Ghost 有一个主角色入口。原生 Wayland 的 layer-shell 窗口本身不参与切换，选中入口后可直接用 `F2` 等快捷键操作角色。
- **对话与气球**：文字间隔为每字 0～200 毫秒，默认 40 毫秒。设为 0 时文字立即显示，仍遵守脚本中的等待指令。对话和选择项超时分别默认为 15 秒和 30 秒，可设为 0～120 秒，0 表示不自动关闭。应用后从下一段新对话开始使用，脚本明确指定的速度和超时优先。
- **应用**（`Ctrl+Enter`）立即生效并保持窗口打开；**确定**保存并关闭；**取消**、Esc 或标题栏关闭只丢弃尚未应用的修改。可用方向键切换左栏，用 Tab 移动焦点，空格勾选。保存位置是数据根下的 `.yassp-settings.json`。Linux 用当前用户私有权限写入，不接受其他用户拥有或组内、其他用户可写的设置文件。

### 运行中控制

右键主角 →「功能」中的地址栏只接受用户输入的 HTTP(S) 包地址；需要确认下载及安装。可释放先前切换时保留的 Ghost，或重新扫描安装目录。启用 DirectSSTP 时，「更新本体信息（FMO）」仅重新发布当前实例的连接信息，不启动已关闭的监听器。

「最近使用」按实际使用记录提供切换、呼叫、气球、新闻和插件入口；同名包不会仅凭显示名称替代原目标。选择临时呼叫后，离开输入、菜单和对话并连续可见空闲一分钟，临时 Ghost 会走正常关闭流程。要让它继续运行，在「功能」中选择「保留这个临时启动的 Ghost」并确认。外部 SSTP 不能借此自动启动其他 Ghost。

「选项」可按 Ghost 设置说话时前置、更新时除外或不前置，还可在说完后退到后面；不会主动抢键盘焦点。已置顶时优先尊重置顶。Shell 缩放的「其他倍率」接受 25～300 的整数。「恢复默认显示设置」只撤销当前 Ghost 的置顶与缩放覆盖，不撤销资料授权、语言、Wine 前缀和其他 Shell 的选择。

系统提供通知区域时，同一实例可从任务栏或托盘找回。托盘左键激活该 Ghost，右键可打开设置、管理器、日历，或关闭当前实例。Linux 面板若将左键用于弹出菜单，可用菜单首项或中键激活。没有可用入口时不提供无法还原的最小化。

Linux 上没有传统托盘时（包括原生 Wayland），YASSP 通过 Ayatana AppIndicator 把菜单交给支持 StatusNotifierItem 的桌面面板。[AppImage](#linux-预编译包) 已含 Ayatana 和 D-Bus 菜单库，无需另装。压缩包和源码构建需要系统提供 `libayatana-appindicator3.so.1`（Arch：`libayatana-appindicator`；Ubuntu：`libayatana-appindicator3-1`）。每个运行中的 Ghost 对应一个托盘图标，仅打开启动管理器时不显示。面板恢复时会重新注册各 Ghost 的图标。

最小化时，托盘优先显示 Ghost 的 [`icon.minimize`](https://ukatech.shillest.net/ukadoc-spec/descript_ghost.html#icon.minimize)。未指定、文件缺失或无法读取时，继续显示正常图标；正常图标也不可用时显示本体默认图标。还原后恢复正常图标，包括脚本设置的图标和连号动画。

日语界面的本体图标为 `¥e`，其他语言为 `\e`。默认托盘图标在 16×16 时使用手绘像素图，高分屏使用矢量图。支持符号图标的面板（如 KDE Plasma 6.3 及以上）可按面板前景色绘制；其他托盘按 GTK 或 Windows 系统主题切换黑白。Ghost 自带或脚本设置的图标保持原色。

Windows 和 X11 的窗口图标随界面语言和主题切换。原生 Wayland 下，GTK 3 通过应用 ID `yassp` 匹配桌面入口。直接运行未集成到桌面的 AppImage 时，任务栏可能仍显示通用图标；这不影响托盘。启动器和文件管理器使用桌面环境的语言与图标主题。

`descript.txt` 中的 `icon` 和 `icon.minimize` 都使用相对于该文件所在目录的 ICO 路径。例如 `ghost/master/descript.txt` 中的 `icon.minimize,./img/ico/away.ico` 指向 `ghost/master/img/ico/away.ico`，不使用包根目录下的同名图标。脚本 `\![set,tasktrayicon,face.ico]` 则先查包根目录，找不到再查描述文件所在目录。

### Ghost 私有设置和本地消息

- **个人资料**：右键目标角色 →「Ghost 设置」→「个人资料」。确认窗口中的接收方后勾选「仅与此 Ghost 分享」，可填称呼、全名、生日（`YYYY-MM-DD`）和性别，按「应用」。资料默认关闭，不读取系统账户。编码无法表示的姓名字段留空；发送给旧引擎的内容依其协议而定。
- **撤销**：取消勾选并应用。替换安装目录或更改 Ghost 描述后需要重新授权。本地偏好文件不是加密保险箱；已经收到资料的第三方引擎可能自行留存，撤销无法收回副本。
- **本地消息**：在菜单中打开「本地消息」，选中本进程中正在运行的 Ghost，再发送单行内容。目标退出或换成同名实例时需重新选择。YASSP 不保存正文；这不是网络聊天或自动转发服务。
- **旧版兼容**：「此 Ghost 的默认编码」下次启动生效。定义文件先按首行 `charset` 解码；声明不支持或解码失败时，先自动检测，再用默认编码兜底。没有声明和 BOM 时仍优先使用已选的默认编码。切换 `Language` 改的是本体界面语言。发言辅助不会改写 Ghost 声明的 SHIORI 版本。

### 关于与开发者选项

「关于」显示构建时的版本和 Git 提交号前 8 位。正式版示例为 `YASSP v0.5.1+0123abcd`，测试构建（Zig `debug`）为 `YASSP v0.5.1-dev+0123abcd`。第二行依次显示目标、编译配置和 Zig 版本，例如 `x86_64-linux-gnu-safe-Zig 0.17.1`。

提交或切换版本后重新运行 `zig build` 即可刷新提交号，无需清理缓存。从不含 Git 信息的源码包构建时显示 `+unknown`。运行时不需要 Git。

「复制诊断信息」还会复制完整提交号（可用时）和 wxWidgets 窗口后端，复制成功时在提示中显示后端。不包含数据路径、Ghost 名称或正在播放的内容。「项目主页」「最新版本」「第三方许可」在系统浏览器中打开对应的 GitHub 页面，不自动检查或安装更新。

在「关于」连续点击 **YASSP 版本号 7 次**，或用 Tab 聚焦版本按钮后按 7 次空格。前 3 次没有提示，第 4 至 6 次显示剩余次数，第 7 次在「关于」上方显示「开发者选项」。没有限时。离开页面或关闭窗口会清空未完成的计数；已经启用时再次点击不会关闭。

- 启用和「关闭开发者模式」立即保存到当前数据目录，不会提交尚未应用的语言、菜单或播放通知更改。取消设置也不会撤回这两项操作。
- 解锁不会改变 Ghost 权限，也不会自动捕获报文或写入日志文件。勾选「跟踪 SHIORI 方法和事件 ID」并应用，仅在本次运行期间向标准错误输出方法和事件 ID，不输出请求参数或响应正文。
- 取消勾选后应用，或关闭开发者模式，即停止从界面开启的跟踪。启动时显式传入的 `--trace` 不受此开关影响。

启用开发者模式后，在角色上按 `Ctrl+Shift+I` 打开 SHIORI 工具。可查看引擎信息、预览立绘、发送手工请求和查看最近的本地脚本。手工请求按文本显示回复，不把回复当作新脚本播放。只有主动选择读取日志时才会打开当前 Ghost 包内的普通文本文件；日志可能含有 Ghost 自行记录的私人内容。

### 运行日志

启用开发者模式后，聚焦角色按 `Ctrl+L`，或右键主角 →「功能」→「运行日志」。同一数据目录的 Ghost 共用一个窗口。与 [SSP 日志窗格](https://ukatech.shillest.net/ukadoc-ssp/dev/scriptlog/)一样，最新记录在上方，点列标题可改变排序。`Ctrl+F` 搜索，选择一行查看完整摘要，`Ctrl+C` 复制该行。可按 Ghost、类别和级别筛选，选中记录后勾选「同一流程」追踪相关处理。流程号和调用号只在各自的 Ghost 实例中有效。

- **普通记录**：开发者模式下在内存中保留启动、输入、SHIORI 状态和耗时、可公开的本地脚本、网络、更新和错误等信息。失败时先按类别或错误级别筛选。最近最多保留 2048 条、8 MiB 数据，达到任一限制就淘汰旧记录。「暂停显示」不暂停采集。
- **Verbose**：额外记录内部派发、脚本指令、等待与恢复、快照、绘制及声音输出等步骤。可随时切换，不改变原有 `--trace` 的含义。
- **原始 SHIORI 报文**：默认关闭。勾选后重现问题，右键选择「查看原始 SHIORI 报文」，也可双击记录或选中后按 `Ctrl+O`。左右对照实际请求与响应，可切换十六进制核对编码、重复头和换行。关联脚本和音效也可回看原调用。仅捕获开启后的调用；单次请求和响应合计超过 256 KiB 时只留摘要，不截断伪装成完整报文。外部来源、私密输入及其受保护的回调不保留报文。
- **清理与导出**：关闭捕获会移除已捕获的报文，清空、关闭窗口或退出开发者模式会清除该窗口的记录。CSV（带 BOM 的 UTF-8）和 JSONL 只保存当前筛选出的摘要，不包含原始报文。摘要也可能包含脚本、路径和 Ghost 自行输出的信息，分享前请检查。

从启动开始排查，先在要使用的数据目录开启开发者模式，然后完全退出旧进程，再用 `zig-out/bin/yassp --log-window --verbose` 启动。需要从启动时捕获报文时，把 `--log-window` 换成 `--log-shiori`。`--verbose` 也可单独用于无界面模式；它在标准错误输出逐行 JSON 记录，不输出原始报文或脚本正文。普通警告也会写入标准错误。若读取过慢或单行超过 4096 字节，控制台会跳过整条记录，在下一条可输出的记录中用 `dropped` 报告数量，不暂停播放。

## 界面语言

内置[简体中文](../i18n/zh-CN.lang)、[日本語](../i18n/ja.lang)和 [English](../i18n/en.lang)。默认跟随系统：Linux 依次参考 `LC_ALL`、`LC_MESSAGES`、`LANG`，Windows 读取用户界面语言。未匹配时使用英语。

修改现有翻译时，在数据根目录创建 `i18n/zh-CN.lang`，只写要覆盖的键。例如：

```ini
# 使用 UTF-8 保存
settings_title=YASSP - 我的设置
menu_settings=设置(&N)
menu_preferences=本体偏好(&P)…
playback=媒体通知
```

添加语言时，将 UTF-8 文件命名为 `fr.lang` 这样的语言代码，填写 `name=Français` 及翻译。代码限 1–31 个英文字母、数字、`-` 或 `_`。选择**导入语言文件…**后，YASSP 将有效文件复制到当前数据根的 `i18n/`，并在下拉框中选中它。点击**应用**或**确定**后，界面和运行中的 Ghost 切换语言，无需重启。Linux 也可将文件拖到设置窗口。

- 取消文件选择不做任何改动。导入成功后取消设置不会切换语言，但已复制的文件会保留，之后仍可选。
- 若数据目录已有同代码文件，内容相同则直接复用，内容不同则拒绝覆盖（包括仅大小写不同的文件名）。要修改已安装的翻译，请直接编辑后重启。

同一语言逐项覆盖：**数据根的 `i18n/` → 可执行文件旁的 `i18n/` → 内置翻译**。便携模式下前两处可为同一目录。自定义语言的缺项沿用英语；找不到原已选语言时退到英语。不从当前工作目录读翻译。

- 每行 `键=值`，只按第一个 `=` 切分，忽略两侧空白。支持 UTF-8 BOM、CRLF 和以 `#`、`;` 开头的整行注释，后一个有效值优先。菜单中的 `&` 指定快捷键，`&&` 显示字面量 `&`。不执行脚本或格式表达式。
- 最多发现 64 个自定义语言，单文件上限 256 KiB。忽略链接、未知键、空值、非法 UTF-8、控制字符和超过 4096 字节的单项。安装包自带的条款正文、Ghost 台词和协议标识不做翻译。
- 语言包能改变界面提示和按钮文字，只安装可信的翻译。手工编辑后应退出并重启本体。选用中日文时需要相应字体。

## 播放通知

在**本体设置 → 播放通知**中分别勾选音乐、视频与浏览器播放通知。两个开关默认都关，应用后作用于同一数据目录中运行的所有 Ghost。

- `yassp --media` 本次打开两项，`yassp --no-media` 本次关闭两项；`--headless` 也适用。命令行本身不改保存值。第二次启动只激活现有实例，不能用它修改运行中实例的设置。
- Linux 通过会话 D-Bus 的 [MPRIS](https://specifications.freedesktop.org/mpris-spec/latest/Player_Interface.html) 读取播放状态，需要 `libsystemd.so.0` 提供的 sd-bus。Windows 10 1809 及以上使用 [GSMTC](https://learn.microsoft.com/en-us/uwp/api/windows.media.control.globalsystemmediatransportcontrolssessionmanager)。播放器须向系统发布元数据；没有可用接口时不发事件，其他功能不依赖该接口。
- **隐私**：开启后，所有运行中的 Ghost 都能收到对应类别的标题、艺人、播放器标识及可用的专辑等信息。浏览器中的音乐也按视频处理；分类依赖系统类型和可识别的应用名。两项都关闭时不启动监听。YASSP 不控制播放、不下载封面，设置文件不保存曲目信息；第三方 Ghost 可能自行记录收到的内容。
- 音乐先发 `OnMusicPlayEx`，返回 `204` 时再发 `OnMusicPlay`；视频和可识别浏览器只发 `OnVideoPlayEx`。外部 SSTP 的 `GIVE Song` 是另一条事件通道，不受本设置控制。

### Ghost 音效和本地音乐

「关闭 Ghost 音效」只静音当前 Ghost。有些 Ghost 还有自己的静音开关，例如「茶兔＆茶鹿」的「設定 → 靜音」。播放本地文件不需要开启上面的播放器通知。

`play` 开始播放后，脚本会继续执行。台词结束、右键关闭气球或按 Esc 打断对话，都不会停止已经开始的音效或音乐。`sound,wait` 只让当前脚本等待；打断脚本会取消这次等待。`\![sound,pause]` 保留播放位置，`\![sound,resume]` 从暂停处继续。要停止播放，请用 `\![sound,stop]` 或「关闭 Ghost 音效」。

排查无声时，打开[运行日志](#运行日志)，勾选 `Verbose`，按 `sound` 筛选并再次触发。`command.skipped` 表示本体跳过指令；`asset.open`、`codec.ready`、`decode.frames` 分别表示文件已打开、解码器已就绪、已读到的帧数。Linux 的 `alsa.open` 显示实际 PCM 类型。`pcm.write`、`pcm.close` 中的 `peak` 是混音后的采样峰值，`written` 包括收尾静音，`played` 根据设备返回的延迟估算；这些数值不能证明扬声器已发声。若峰值非零且正常结束，请再检查系统音量和应用的输出路由。

- `\![sound,play,voice/ka4.mp3]` 和 `\_v[voice/ka4.mp3]` 都从当前 Ghost 的 `ghost/master` 查找 `voice/ka4.mp3`，不从辞书目录或程序启动目录查找。也可用包内绝对路径。`/` 和 `\` 都能分隔目录，`..` 可以返回上级目录，但不能越过当前 Ghost 的包根目录。
- 普通 PCM WAV 由 YASSP 解码。其他格式按文件内容识别：Linux 优先使用 GStreamer，缺少相应插件时可用系统已有的 `/usr/bin/ffmpeg`（需支持 `fd:` 输入，`ffprobe` 可提供时长）；Windows 使用 Media Foundation。MP3、M4A、FLAC、Ogg、WMA 等能否播放取决于本机的容器和解码支持，不要求另装播放器。视频只取音轨。
- 长音频边读边播，不再要求整个文件和解码后的音频都小于 8 MiB。最多同时播放或预载 8 路。进度定位需要解码器能提供时长并支持定位。
- 默认 `ssp` 模式下，本地 Ghost 可以直接播放包外的本机绝对路径，包括自己保存的歌单中的曲目。Linux 上的 `/home/me/音乐/track 1.mp3`、Wine 的 `Z:\home\me\音乐\track 1.mp3` 和旧歌单中的 `\home\me\音乐\track 1.mp3` 指向同一文件。其他盘符按当前 Wine 前缀的映射查找。回调保留播放时传入的名称，不改写歌单。
- 若不希望 Ghost 自行指定包外文件，请使用[受限模式](#ghost-脚本权限)。在 Ghost 的「打开文件」或「选择文件夹」中选择，或拖放到角色上。选文件只允许该文件；选目录包括其子目录。每个 Ghost 只在当前会话中保留最近 256 项授权，重载或重新启动后需要重新选择。
- 两种模式都只打开单个本地普通文件，不跟随网络地址、文件链接或播放列表中的引用。歌单由 Ghost 读取。其他 Ghost 和 SSTP 不能借用当前 Ghost 的包外播放权限。

“播放通知”中的本地音频 CD 选项是另一项独立授权，默认关闭。仅在本机确有可用光驱并信任将运行的 Ghost 时启用；Linux 需要 `/dev/sr0` 和相应的 GStreamer、ALSA 支持，Windows 使用系统 MCI。正在播放时忽略新的 CD 曲目，停止后才能换曲。

### 离线朗读和识别

「功能」中的「朗读（eSpeak NG）」和「识别一次 WAV（Vosk）」均默认关闭。由用户自行安装可信的本地库和对应语言数据。Linux 使用系统的 `libespeak-ng.so.1`、`libvosk.so` 与 `/usr/share/vosk/model`；Windows 将 `libespeak-ng.dll`、`libvosk.dll` 和 `vosk-model` 目录放在 YASSP 可执行文件旁。

- 朗读只在授权的会话内生效。再次选择或按 `Ctrl+Shift+M` 停止。Ghost 可用 `\__v[alternate,读音]` 指定不同读音，或用 `\__v[disable]` 跳过不想朗读的部分；不改变屏幕文字。
- 识别一次只处理用户指定的本地 WAV 绝对路径（16 kHz、单声道、16 位有符号 PCM，最长 10 秒），不使用麦克风。识别文字送给发起方 Ghost。再次选择同一命令可取消；未识别到文字不会虚构识别结果。

### Ghost 脚本权限

新配置的脚本权限默认 `ssp`。**只运行你信任的 Ghost。** 本地 Ghost 以当前用户身份运行，脚本可以检查和安装更新、安装包、打开受支持的文件或网页、设置壁纸、导出立绘和生成更新清单。HTTP/RSS 请求还受下方的程序与联网权限控制。无界面也能执行不需要窗口的操作。包内条款、保存位置选择、文件格式与路径校验、已禁用的插件和个人资料分享设置仍有效。

退出 YASSP 后可在数据根的 `.yassp-settings.json` 里设置 `"permission_mode":"restricted"`，下次启动生效。受限模式保留逐次询问、开发者开关和嵌套调用限制；需要确认时，无界面模式拒绝执行。在 `.yassp-ghosts.json` 对应安装路径的 `choices` 中可单独设 `"permission_mode":"ssp"` 或 `"permission_mode":"restricted"`，不填或 `null` 则继承全局设置。不要覆盖同一记录的其他字段。无法读取权限配置时采取受限策略。

这只控制本体代办的操作，**不是原生引擎沙箱**。SHIORI、SAORI 和插件本身仍能使用当前用户的权限。任何模式都不自动提权。

### Ghost 启动程序

「本体设置 → 常规 → Ghost 启动程序与联网」的 `program_mode` 同时控制 `\![open,file,文件名]` 启动程序和 Ghost 脚本的 HTTP/RSS 请求。相对路径从 `ghost/master` 起算，也可用本机绝对路径。普通文件和目录直接交给系统默认应用（Linux 使用 `xdg-open`），不需要允许启动任意程序。可执行文件、脚本和桌面启动器不能借文档关联绕过检查。

| 权限 | 允许的程序 | 本地 Ghost 的 HTTP/RSS 请求 |
| --- | --- | --- |
| GhostPath（默认） | 当前 Ghost 目录内的程序及启用的 Linux 系统工具映射 | 每个 Ghost 首次访问一个站点时询问，记住允许的决定 |
| SSP | 也允许目录外的程序和按名称搜索可执行文件 | 无需询问。只在信任所运行的 Ghost 时使用 |
| 受限（Restricted） | 不直接启动程序，也不使用系统工具映射 | 禁止，不弹出确认框 |

如果该 Ghost 的有效脚本权限 `permission_mode` 是 `restricted`，以上各档都禁止 HTTP/RSS。这里不改变管理器下载、SSTP 接收或原生 DLL 自己的网络行为。

GhostPath 按安装实例和站点授权。例如允许 `http://ms.shillest.net` 后，「梵鐘」可以查看累计次数，也可以在钟声播放完毕后向同一站点上报。授权覆盖该站点的所有路径和请求方法，不包含其他协议、子域名或不同端口。拒绝或关闭对话框不会记为允许；无界面模式只能使用已有授权。要撤销，在退出本体后从 `.yassp-ghosts.json` 中删除对应安装记录的 `choices.web_origins`，或只移除其中 `origins` 数组里的指定站点。

本地 Ghost 指定 `--file=文件名` 时，成功下载后可更新 `ghost/master/var` 中的同名普通文件，不跟随链接。未指定文件名时不会覆盖已有文件。HTTP 回调进入本地 SHIORI 事件，返回的脚本仍受外部内容限制。

Linux 默认启用「允许 Ghost 打开 Windows 系统程序时拉起等效 Linux 程序」。关闭映射不会额外授予运行 Wine 程序的权限。

- `explorer.exe` 使用 XDG 默认文件管理器。可直接指定目录，`/e,` 忽略资源管理器的布局要求，`/select,` 请求选中目标。桌面不支持选中时只打开父目录，不执行目标文件。
- `notepad.exe` 使用 `text/plain` 的默认应用编辑已有文本，即使 `.ini` 或 `.dic` 关联了别的程序。不带文件名时启动空白编辑器，不创建临时文件。
- `mspaint.exe` 可直接打开已有的 PNG、JPEG、GIF、WebP、BMP 或 TIFF 图片。优先使用轻量画图工具，找不到时依次尝试 GIMP 和 Krita，不会打开默认看图软件。
- 音量控制、计算器等没有通用默认关联的工具按桌面环境和已安装的软件选择。

文件参数支持 POSIX 路径、Wine 盘符和相对于 `ghost/master` 的路径。参数里的逗号可用 SakuraScript 双引号包住。例如：

```text
\![open,file,explorer.exe,"/e,D:\Music"]
\![open,file,explorer.exe,/select,"D:\Music\Disc 1\曲, 2.mp3"]
\![open,file,notepad.exe,config.ini]
\![open,file,notepad.exe,"Z:\home\me\My Ghost\notes.dic"]
\![open,file,mspaint.exe,images\drawing.png]
```

Linux 映射不会把未知 Windows 选项转交给本机应用。GhostPath 拒绝这类请求，SSP 模式交给 Wine 运行原程序并保留参数，受限模式禁用程序启动和映射。选择 SSP 并不代表 Wine 一定支持该程序或选项。

### 时间比较和系统操作

要允许一个 Ghost 请求比时，在数据根创建 `.yassp-sntp.json`，用实际的包根路径和**可信的时间服务器 IP** 替换示例值。示例地址仅作说明。

```json
{"ghost":"/home/me/.local/share/YASSP/ghost/demo","server":"192.0.2.123","port":123,"allow_correction":false}
```

「功能 → 校对时间」、`\7` 和 `\![executesntp]` 只与指定服务器比时，不修改系统时间。SNTP 不验证服务器身份。只有在比时回复中执行 `\6` 才能请求校时，且须设置 `"allow_correction":true`，结果未满 30 秒，时差不超过一天。受限模式分别确认联网和校时。

YASSP 先请求系统按**系统配置的时间源**对时，不更改自动对时开关：

- Windows：运行系统目录中的 `w32tm.exe /resync`。
- Linux：通过本机控制套接字执行 `chronyc burst 1/2`。若不可用或失败，仅对正在运行的 `systemd-timesyncd` 执行 `systemctl --no-ask-password try-restart`，不会启动未运行的服务。

系统受理后，YASSP 不再叠加比时所得的时差。命令不可用或明确失败时，YASSP 重新检查授权、结果时效和本机时钟，仍有效才尝试按原时差直接校时。请求超时（最多 8 秒）、应答丢失等情况下无法确认系统是否已受理，为避免重复调整，YASSP 报告失败，不再尝试改钟。两种方式都不会申请提权；不要为了校时以管理员或 root 身份启动 YASSP。

检查本体更新只引导用户前往官方发行页，下载、安装由用户或包管理器负责。Windows 清空回收站保留系统确认；受限模式还要求本次启动显式传入 `--allow-empty-recycle-bin-once`，并通过本体确认。Linux 只读取统计。

## 安装 NAR

[NAR](https://ukatech.shillest.net/ukadoc-spec/manual/install.md) 是带有 [install.txt](https://ukatech.shillest.net/ukadoc-spec/descript/install/install-txt/index.md) 的 ZIP 包。请只装可信来源的包，尤其是 Ghost、插件与补丁。**安装不会自动运行新引擎**。启动本体或从右键菜单切换到它才会执行代码。

```sh
git submodule update --init --recursive -- vendor
zig build
Y=./zig-out/bin/yassp
"$Y" --install /path/to/ghost.nar
"$Y" /path/to/balloon.nar
"$Y" --install /path/to/extra-shell.nar --ghost my-ghost
"$Y"
```

Windows 可用 `.\zig-out\bin\yassp.exe --install "C:\Downloads\ghost.nar"`，或把文件拖到可执行文件上。桌面运行时，也可把包拖到角色，或在主角右键菜单选择安装。另一进程的 `--install` 会交给正在管理该目录的实例，成功后刷新菜单。`--ghost` 在安装命令中指定接收追加内容的目标，不启动角色。**重装 Ghost 或安装补充包前请先关闭目标 Ghost**，以免引擎继续把存档写入旧目录。只更换 Shell 或 Balloon 无需先关闭。

安装命令按目录名、Ghost 名、主角名依次匹配。如果同一优先级有多个匹配项，安装会返回 `AmbiguousTarget`。改用 `--ghost` 指定已安装 Ghost 的绝对目录路径，尤其是不同分组中有同名目录时。

若包内有 `terms.txt` 或 `terms.md`，桌面安装会在写入前以纯文本显示条款，默认取消。`--install` 不弹窗：先输出条款与 `--accept-terms` 后需要的摘要，返回 `TermsRequired`，不写入包。阅读并同意后，用 `yassp --install --accept-terms 摘要 文件.nar` 安装这一个包；条款变动需重新确认。摘要标识显示的条款，不验证作者身份或包的来源。

- 支持本地 `.nar` / `.zip` 的未加密存储、DEFLATE 和 ZIP-LZMA（方法 14，有或无结束标记）条目。接受单一包装目录及同级 `.nar_icon`。解包检查路径、文件类型、展开大小和 CRC；拒绝外部路径、链接或重名冲突，不从 URL 自动下载。
- 可安装 Ghost、Balloon、Shell、补充包、插件、新闻模块、语言和日历资源，含 `type,package` 多包与随附气球。能安装资源不代表所有附属功能都已实现。`accept` 按 `sakura.name` 或 `install.accept` 匹配；无 `accept` 的补充包请明确指定目标。补充包默认合并到目标 Ghost 根目录，`directory,ghost/master` 则合并到该 Ghost 的 `ghost/master` 下。
- 默认把新内容合并进旧目录。`refresh,1` 会移除未列入保留范围的旧文件；`refreshundeletemask` 指定的文件名与既有 `profile` 内容会保留。替换前的目录留在数据根下的 `.yassp-backups`。恢复前先关闭相应 Ghost，检查备份和存档，再手动恢复。备份会占用磁盘空间。
- 每个归档独立处理，先解到同一数据目录中的临时位置，准备好全部对象后再发布。单个归档内的多对象发布失败时尝试回滚；不要把此机制当作断电恢复或同其他写入程序之间的事务。

## wxWidgets 桌面依赖

设置窗口、右键菜单、文件选择、安装条款、错误提示和 Wine 前缀选择统一使用 wxWidgets。原有 `.lang` 和 `.yassp-settings.json` 无需迁移。Linux 跟随 GTK 主题和缩放，Windows 使用 wxMSW 的系统外观。角色和气球仍在按像素决定鼠标穿透的透明窗口中显示。

### 本机构建

普通桌面构建需要 Zig 0.17.1、CMake 3.18 以上、C++17 编译器和支持 PNG、SVG 的 wxWidgets 开发包。`zig build` 自动构建并安装界面库。不要只复制 `yassp` 或 `yassp.exe`：同目录的 `libyassp-wx.so` 或 `yassp-wx.dll` 必须匹配主程序。

- **Arch Linux**：`sudo pacman -S --needed base-devel cmake wxwidgets-gtk3`
- **Ubuntu**：`sudo apt install build-essential cmake pkg-config libgtk-3-dev libwxgtk3.2-dev`
- **Windows**：安装 C++ 编译器和同架构的 wxMSW 3.4 Unicode Release SDK。将环境变量 `wxWidgets_ROOT_DIR` 指向含 `include/wx` 的目录，`wxWidgets_LIB_DIR` 指向含 `mswu/wx/setup.h`、导入库和运行时 DLL 的目录。不要混用不同编译器或不同架构的库。

**Linux 发行版打包**使用默认的 `zig build` 或 `zig build wine`，动态链接系统 wxGTK 3.2 或更新版本，运行时依赖由发行版包管理器提供。`-Doptimize=ReleaseSafe` 不改变链接方式。用 `wx-config --version` 和 `wx-config --static=no --selected-config` 检查 SDK。使用桌面门户选择文件时，推荐 wxGTK 3.4；较早版本使用 GTK 文件选择窗口。

只需要命令行诊断、`--install` 或 `--headless` 时，可在独立目录执行 `zig build host -p zig-out/host`，无需 wxWidgets SDK 或 CMake。Linux 如还要通过 Wine 运行 x86 DLL，使用 `zig build host wine-wrapper -p zig-out/host`。`zig build test` 也不构建桌面库。此构建方式不会替你安装图形界面，不能用来启动常驻桌面。

### Linux 预编译包

**AppImage** 适用于 x86-64（`x86_64`）和 ARM64（`aarch64`），已包含 GTK 3.24、PangoCairo、Cairo、GLib、GdkPixbuf 等运行库。下载对应架构的文件后，在下载目录执行：

```sh
image="./YASSP-v0.5.1-linux-$(uname -m).AppImage"
chmod +x "$image"
"$image"
```

系统无法挂载 FUSE 时，改用 `"$image" --appimage-extract-and-run`。普通参数可继续追加，例如 `--profile "$HOME/test-profile" --explorer`。镜像内容只读，数据仍保存在[用户数据目录](#准备桌面角色)。不要在 AppImage 旁放 `.portable`，需要指定可写目录时请用 `--profile` 或 `YASSP_HOME`。

**`.tar.gz` 压缩包**更小，需完整解压，使用系统 GTK 3.24 和 PangoCairo。两种格式都将 wxGTK 3.4 静态链接进 `libyassp-wx.so`。桌面使用系统字体和 X11 或 Wayland；AppImage 使用自带的 Fontconfig 默认规则，仍可用 `FONTCONFIG_FILE` 或 `FONTCONFIG_PATH` 自行指定配置。系统需提供常规的 GNU 运行库（glibc、libgcc、libstdc++），显卡驱动与可选的 Wayland 组件也由系统提供。

**两种格式均不含 Wine**。运行原生 Linux 引擎不需要 Wine；运行 Windows x86 SHIORI DLL 时，随包的 `yassp-wrapper-i386.exe` 需要系统另装支持 x86 的 Wine。

第三方许可见压缩包的 `share/licenses/yassp/` 或 AppImage 内的 `usr/share/licenses/yassp/`。可用 `"$image" --appimage-extract` 解到 `squashfs-root/`，其中 `usr/share/licenses/yassp/appimage/` 列出运行时许可及 Ubuntu 依赖的源包名和版本。Linux 预编译桥接库包含 PCRE2、NanoSVG 和 JPEG 支持。This software is based in part on the work of the Independent JPEG Group.

#### 构建官方 Linux 包

`vendor/wxWidgets` 锁定到具体提交。`.github/dependabot.yml` 配置为每周检查上游 `3.4` 维护分支，通过独立 PR 提议更新。合并后才切换版本，不在编译时追踪分支最新提交。

官方包的目标为 glibc 2.35 及以上，不适用于纯 musl 环境。应在 Ubuntu 22.04 或等效的目标架构构建环境中编译整个包：只给 Zig 指定较低的 glibc 版本，不能降低 C++ 编译器和系统头文件引入的 ABI 要求。以下命令使用原生 x86-64 或 ARM64 的 GCC，无需安装 `libwxgtk*-dev`。

```sh
sudo apt install git build-essential cmake pkg-config libgtk-3-dev libpng-dev zlib1g-dev libexpat1-dev python3
git submodule update --init --recursive -- vendor/7zip vendor/encoding
target="$(uname -m)-linux-gnu"
zig build wine -Dtarget="$target.2.35" -Doptimize=ReleaseSafe -Dwx-static=true -p zig-out/portable
python3 .github/package.py "$target" --prefix zig-out/portable
```

只需压缩包时到此为止。要同时生成 AppImage，在同一个干净的 Ubuntu 22.04 环境中给打包命令传入对应架构的 [Type 2 运行时](https://github.com/AppImage/type2-runtime/releases/tag/20251108)。脚本校验 SHA-256，输出到 `dist/`。`zig build wine` 仅额外构建 YASSP 的包装器，不安装或打包 Wine。

```sh
sudo apt install curl squashfs-tools pax-utils patchelf desktop-file-utils librsvg2-common librsvg2-bin \
  adwaita-icon-theme shared-mime-info gsettings-desktop-schemas libglib2.0-bin libayatana-appindicator3-1
runtime="runtime-$(uname -m)"
curl -fsSL "https://github.com/AppImage/type2-runtime/releases/download/20251108/$runtime" -o "zig-out/$runtime"
python3 .github/package.py "$target" --prefix zig-out/portable --appimage-runtime "zig-out/$runtime"
```

普通构建跳过 `vendor/wxWidgets`。在 Git 工作区，`-Dwx-static=true` 自动将 wxWidgets 和它的 `src/jpeg`、`3rdparty/pcre`、`3rdparty/nanosvg` 同步到仓库锁定的提交。首次构建或缺少目标提交时需要联网；本地已有目标提交时可离线重建。子模块有未提交的源码修改时先自行保存，构建不会强制覆盖。没有 `.git` 的源码包需预先带齐这些源码。

`-Dwx-static=true` 不能和 `-Dwx-bridge` 混用。构建静态库默认最多并行编译 4 个文件，可通过 `CMAKE_BUILD_PARALLEL_LEVEL` 调整。发布脚本检查二进制依赖和 glibc 版本；它不用于生成发行版的软件包。

验收时在没有安装 wxWidgets 的系统上安装 `xvfb xauth xdotool x11-utils fonts-dejavu-core python3-gi gir1.2-gdkpixbuf-2.0 librsvg2-common`，解压单个目标的压缩包，实际打开并关闭启动管理器并检查窗口图标。AppImage 的托盘测试另需 `dbus-daemon python3-dbus xsettingsd librsvg2-bin`，会在独立会话中启动多个测试 Ghost，检查语言、缩放、主题切换、最小化图标与回退、菜单、激活和面板重启：

```sh
mkdir extracted
tar -xzf dist/YASSP-v*-linux-"$(uname -m)".tar.gz -C extracted
xvfb-run -a python3 tests/linux_release_smoke.py extracted/YASSP-*
# AppImage 另验文字渲染和 GTK、PangoCairo 等库的实际加载路径，不需要 FUSE
xvfb-run -a python3 tests/linux_release_smoke.py dist/YASSP-v*-linux-"$(uname -m)".AppImage
```

### 交叉构建

跨系统或跨架构打包时，先用目标工具链编译 `src/ui`，再用 `-Dwx-bridge` 指定产物；这是提供同一套界面库的另一种构建方式，不是切换后端。以 Linux 构建 Windows x86-64 为例，`WX` 指向已解压的 [wxMSW 3.4.0 MinGW SDK](https://github.com/wxWidgets/wxWidgets/releases/tag/v3.4.0)，包括 Headers、Dev 和 ReleaseDLL：

```sh
cmake -S src/ui -B zig-out/wx-msw -DCMAKE_SYSTEM_NAME=Windows \
  -DCMAKE_CXX_COMPILER=x86_64-w64-mingw32-g++ -DCMAKE_BUILD_TYPE=Release \
  -DwxWidgets_ROOT_DIR="$WX" -DwxWidgets_LIB_DIR="$WX/lib/gcc1620_x64_dll"
cmake --build zig-out/wx-msw --config Release
zig build -Dtarget=x86_64-windows-gnu -p zig-out/win \
  -Dwx-bridge="$PWD/zig-out/wx-msw/yassp-wx.dll" \
  -Dwx-runtime-dir="$WX/lib/gcc1620_x64_dll"
```

Windows 便携包需保留匹配的 wxMSW core、wxBase 和 `yassp-wrapper-i386.exe`。用 MSVC 构建的版本需要与目标架构匹配的 [Microsoft Visual C++ v14 运行库](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist)。检查 DLL 依赖时，构建环境需要提供 `dumpbin` 或 `objdump`。MinGW 的 `libgcc_s_seh-1.dll`、`libstdc++-6.dll`、`libwinpthread-1.dll` 应在工具链的 `bin/`、`PATH` 或指定的运行库目录中。

## 构建与获取示例

使用 Zig 0.17.1，在仓库根目录执行。首次构建前运行 `git submodule update --init --recursive -- vendor` 获取固定的源码。除 PowerShell 段落外，示例用 Linux 的 shell，按顺序在同一终端操作。

- [Zig 包清单](../build.zig.zon)将 `vendor/encoding` 声明为本地路径依赖；[构建脚本](../build.zig)通过 `b.dependency` 按目标导入 [baskingspot/encoding](https://github.com/baskingspot/encoding)。首次构建时 Zig 获取上游锁定的 `utf` 和 `arch`，可先用 `zig build --fetch` 缓存。各平台共用纯 Zig 转码，不需要另装 `iconv`。采用 WHATWG 字符映射，保留 Ghost 常用别名、严格报错与往返检查，避免把日元符误作脚本反斜杠。厂商私用字不保证双向映射。
- `vendor/7zip` 使用上游[公共领域 LZMA SDK](https://www.7-zip.org/sdk.html)，只编译解码器，不需要另装 `7z` 命令。Linux 源码构建使用系统 GTK 3.24、PangoCairo 和可选的 sd-bus、OpenGL 驱动；无界面操作不要求启动 GTK。
- 只看离线规格时可另运行 `git submodule update --init docs/ref/ukadoc-spec`。该子模块不参与构建。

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

- `zig build` 默认安装到 `zig-out/bin/`；也可用 `zig build run -- --help`。Linux、Windows 的 GNU 目标均有 `x86_64`、`aarch64` 构建配置。交叉构建桌面包时还需[目标界面库](#交叉构建)；只编译宿主可用 `zig build host -Dtarget=x86_64-windows-gnu`。交叉编译不代表已验证目标桌面。
- `zig build test fuzz-test` 运行单元测试和输入语料测试；`zig build fuzz -- 10000 12345` 用指定轮次和种子运行。`zig build fixtures` 单独生成示例动态库。Linux 另有 `zig build wine`，用途见下文。
- 普通构建和单元测试不下载示例。可选脚本需要 Python 3.9+。默认获取两套 [Shell](../tests/examples.json) 和四套 [Balloon](../tests/balloons.json)，也可指定单个名称。只提取 GitHub 固定提交归档中的清单文件，逐文件校验 SHA-256，复用通过校验的 `zig-out/examples/` 缓存。Shell 旁生成的 `ghost/master/descript.txt` 供 SSP 离线导出使用，**不含可启动的引擎或词典**。素材授权见 [仓库 README](https://github.com/cronfox/YASSP#shell-credits) 和 [Balloon 指南](balloon.md)。Linux 画文字需要 PangoCairo 和系统字体。

### 伺かDOOM 实测

手动启动时，Ghost 可能按本体版本提示「SSP 2.9.45 未満」。这是 Ghost 的版本判断，YASSP 不伪报 SSP 版本。按 Esc 关闭提示，双击标题画面选择显示方式、章节和难度。点击游戏窗口获得焦点，按 Esc 暂停或继续。

[可选压测脚本](../tests/doom_bench.py)使用你提供的 **SSP_DOOM 1.4 NAR**。Linux 需要 `bwrap`、`Xvfb`，以及装有 NumPy、psutil、python-xlib 的 `/usr/bin/python3`。运行原版 SSP 或包内 DLL 还需要能执行 x86 程序的 Wine。只使用可信的安装包和程序，测试会实际运行它们。

```sh
zig build wine -Doptimize=ReleaseFast
python3 tests/doom_bench.py zig-out/bin/yassp /path/to/SSP_DOOM.nar \
  --ssp-zip /path/to/ssp_2_9_53d.zip --seconds 6 --output /tmp/yassp-doom-results
```

在 Linux 上横向对比时，可另外提供已经构建好的 [ninix-kagari](https://github.com/Tatakinov/ninix-kagari) 和 [ninixw](https://github.com/Tatakinov/ninixw) **安装目录**，可只选其中一个。需要 `xcompmgr` 和系统 Python 的 `pycairo`。以各自上游布局安装，前者需含 `bin/ninix`、`lib/yaya/libaya5.so`，后者需含 `bin/ninixw`、`libexec/`、`lib/libaya5.so` 和指向它的 `lib/yaya.dll`。运行依赖也要在安装目录或系统 `/usr` 内可用，不会读取日用环境中的 Ruby、Go 配置。

```sh
python3 tests/doom_bench.py zig-out/bin/yassp /path/to/SSP_DOOM.nar \
  --native-yaya /path/to/libaya5.so \
  --ninix-kagari /opt/ninix-kagari --ninixw /opt/ninixw \
  --ssp-zip /path/to/ssp_2_9_53d.zip --output /tmp/doom-linux
```

- `--native-yaya` 也可单独用于 YASSP。对比 Ninix 时必填，建议用与 Ghost 自带 DLL 同版本的 [YAYA Tc608-11](https://github.com/YAYA-shiori/yaya-shiori/tree/Tc608-11)（带子模块构建 `make -f makefile.linux libaya5.so`）。三个 Linux 本体在沙箱内只读挂载同一份库，计分前检查进程实际映射的文件，结果记录指定库的 SHA-256。可选 `--ssp-zip` 始终使用 Wine 和 Ghost 自带 DLL，不能视作同一原生运行时的开销。
- 默认逐个测试 `tiles`、`tiles256`、`tiles320`、`tiles320_256`、`balloon` 和 `balloon320`，可用 `--mode balloon320` 单测一种。每次独立创建无网络的 X11 显示、配置目录和 Wine 前缀，不提取音频，不操作当前桌面或写入原安装目录。
- 仅测 YASSP 或与 SSP 对比时，检查 8×7 个瓦片窗口或气球与主窗口、状态栏是否对齐。加入 Ninix 后，**所有参测本体**都使用相同的 Xvfb + xcompmgr，以实际画面的状态栏纹理、弹药数字和上方视口定位，不要求窗口数量相同。两种环境的成绩不宜直接混比。
- 进入 E1M1 后先采样静止画面，再按住 D 转向，松开后按 Esc 检查暂停面板。`--output` 必须指向新目录，保存 `results.jsonl`、本体输出和分阶段 PPM 截图；开局失败时保留桌面截图。省略则只输出 JSON 行。未进入游戏、转向不持续或暂停失败的组合记录 `error`，不报 FPS；继续测完其余组合后返回 2。
- `fps` 是 **56 个区域中较低中位数的每秒可见变化次数**，不是游戏逻辑帧率、完整帧率或 SHIORI 请求数。约每 2 毫秒采样一次，每 4 像素取一点；单区至少 5% 的采样点变色才记一次，12 毫秒内去重。清黑后重现同一画面不计数。`coverage` 是非黑采样点的比例，深色场景也会影响它。
- `median_ms` 和 `p95_ms` 汇总各区域的变化间隔，`first_ms` 为按下 D 后各有变化区域第一次变色的中位时间。`cpu_cores` 只计两次采样都存在的进程，`process_churn` 标出进出数量；`endpoint_rss_mib` 是结束时进程 RSS 之和，含 Wine 辅助进程，可能重复计算共享页，不是峰值。Xvfb 数据不能外推为原生 Windows 或 Wayland 性能。

## 预览、换装与比图

`SHELL` 指解包后含 `descript.txt`、`surfaces*.txt` 和 PNG/PNA 资源的目录，而非整个包。第二个参数是 surface 编号，例如狐風味的 `1` 是另一种表情，`10` 是兔子。

```sh
"$Y" preview "$K" 1
"$Y" render "$K" 10 --scope 1 -o rabbit.png
"$Y" render "$K" 0 --unbind 100 --frame 0:0 -o blink.png
"$Y" render "$K" 0 --base --bind 100 -o ears.png
"$Y" render "$K" 0 --unbind 100 --compare kitsune.png -o no-ears.png
```

Linux 的透明角色窗口和 `preview` 使用 GTK 3.24（`libgtk-3.so.0`，AppImage 已内置），可用 `GDK_BACKEND=wayland` 或 `GDK_BACKEND=x11` 选择后端；Windows 使用分层窗口。普通控件由 wxWidgets 显示，不绘入角色画布。静态预览中，拖动角色移动，滚轮或 `+` / `-` 缩放，`0` 复位，Esc 退出。

### 位图渲染与 GPU

常驻窗口可以用 OpenGL 4.3 计算着色器分别缩放 Shell 和 Balloon；各窗口由系统合成，每个窗口独立按透明度决定穿透区域。PNG 解码、SERIKO、文字排版、字形栅格化及静态图片导出仍在 CPU 上完成。Linux 需支持无窗口 EGL，Windows 使用 WGL。

- `YASSP_RENDERER=auto`：按画面大小决定是否启用，避免小图来回传输的开销。
- `YASSP_RENDERER=cpu`：不加载图形计算后端，适合比较显示差异。
- `YASSP_RENDERER=gpu`：小图也尝试使用 GPU。驱动不支持、初始化或计算失败时回到 CPU。`zig build test-gpu` 是单独的像素对照命令，需要可用的 OpenGL 4.3 驱动，不在默认单测中运行。

### Shell Extension（草案）

[草案头文件](../draft/shell_extension.h)只约定外部渲染器如何接收角色、表面、换装和动画状态，交还带原点的 RGBA 帧、下一帧时间及命中区域。它不是 UKADOC 标准，也不是稳定 ABI。Live2D、Inochi2D 等模型解析和动画均由独立第三方扩展负责，不由 YASSP 实现。

默认不编译、不测试该接口，也不扫描或加载扩展。仅当显式执行 `zig build -Dshell-extension=true` 时，才会在 `zig-out/include/yassp/draft/` 导出 C 头文件和 Zig 接口声明，用于讨论和独立开发。按此方式构建也不会启用模型播放。

### render 与 preview 的选择参数

两条命令输出的都是静态画面，不按时钟播放 SERIKO，不触发随机动作，也不解码 APNG 动画。

`--frame` 选中 SERIKO 的 `scaling` 帧时，会对合成后的整张立绘按横、纵倍率缩放。常驻模式下，动画倍率与用户倍率、脚本倍率相乘；「忽略 SERIKO Move」同时停用动画位移和动画缩放，不影响脚本设置的倍率。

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

常驻模式默认使用 SHIORI/3.0。已知是旧引擎时，可在 `ghost/master/descript.txt` 中指定 `shiori.version,2.2`（或实际 2.x 版本），编码默认 Shift_JIS，可另写 `shiori.encoding,UTF-8`。这与下面的原始报文检查是两条路径。

实验性 1.x **不在默认构建中**。`zig build -Dshiori1=true` 额外生成独立的 `yassp-shiori1-i386.exe`，目标始终为 Windows i386。它只适用于符合[旧接口说明](https://usada.sakura.vg/contents/shiori.html)的多导出 DLL，不是把 3.0 报文改成 1.0。要试用，将该程序和 `shiori.dll` 一起放进 `ghost/master`，在 `descript.txt` 写 `shiori,yassp-shiori1-i386.exe` 和 `shiori.transport,shiori-exe`，本体侧保持 3.0 UTF-8。引擎侧使用 CP932。默认不调用签名有歧义的 `getresponse`；仅确认 ABI 后才在同目录 `shiori1.ini` 写 `getresponse=pointer` 或 `getresponse=value`。未知签名不要尝试。只以自写测试 DLL 验证，不代表早期缺少 `unload` 等历史版本可用。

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
- 未识别或没有合适原生库时，原 PE 仍按其架构处理。Linux 运行 Windows x86 DLL 需 `zig build wine`，并在 `PATH` 中提供 `wine`；只有 i386 助手在 Wine 下运行。Windows 构建已附带 `yassp-wrapper-i386.exe`，请与主程序放在一起。两种环境都要能运行 x86 程序并提供 DLL 所需的依赖。

「茶兔＆茶鹿」的 F12 截图由 Ghost 自带的 `screencatch.dll` 完成。Wine 下，已识别版本返回的位图会补充 Linux 应用可粘贴的 BMP 表示，不另起截屏工具。选区只能包含 Wine 能看到的画面；XWayland 不能替代原生 Wayland 的屏幕共享授权。

`python3 tests/engine_smoke.py "$Y"` 测试六种 Windows SHIORI；Linux 先运行 `zig build wine` 并配置独立的 Wine 前缀。用 `--engine minato` 可只跑其中一种。测试用项目原创词典验证引擎，另用湊官方发布包中的模板 Ghost 检查启动、菜单事件及立绘快照。普通第三方 Ghost 不进入公共 CI。

若已有自己编译的 POSIX 库，可以用以下命令验证。`--with-dll` 还会获取校验过的官方 Windows 版本，临时将它改名为 `voice.dll` 并写入描述文件，在找不到 Wine 的环境中检查原生选择。去掉该选项则只测 `.so` 自动发现。三种库的源码版本及构建命令见 [CI 的 posix 任务](../.github/workflows/ci.yml)。

```sh
python3 tests/engine_smoke.py "$Y" --engine yaya --native /path/to/libaya5.so --with-dll
python3 tests/engine_smoke.py "$Y" --engine satori --native /path/to/libsatori.so --with-dll
python3 tests/engine_smoke.py "$Y" --engine kawari --native /path/to/libshiori.so --with-dll
```

### 连续绘制与脚本限制

本地 Ghost 的脚本可用 `\__w[28]\![embedrestart,OnFrame]` 等到第 28 毫秒再取下一帧。`embedrestart` 替换当前脚本，不重置计时起点；后续帧要递增绝对时间，或使用 `\_w[28]` 做相对等待。等待必须让计时向前推进。无等待的递归和嵌套 `embed` 仍有深度限制。帧过期时本体会先交付已经画好的内容，给输入和定时器一次处理机会。

单条本地脚本上限 2 MiB；外部脚本和 `ValueNotify` 仍为 256 KiB。普通气球正文上限 64 KiB。使用 `\_l` 显式定位的本地单角色页面最多容纳 384 KiB 正文（含定位标记）和 131,072 个排版片段。`\c` 清空当前气球后可继续绘制。个人资料仍不对其他 Ghost 广播，纯本地的逐帧回调不会仅因启用了个人资料就被当作外部脚本。

### 用一个事件试通资源、脚本和属性

以下内容是本地测试 Ghost 的回复，不是要粘进 `parse-script` 的命令。让 `username` 资源返回纯文本 `访客`，然后在 `OnBoot` 的 `Value` 中返回：

```text
\0\_q你好，%username。\![get,property,OnRead,baseware.name,currentghost.scope(0).name]
```

此时 YASSP 会再次请求同一个 SHIORI：`ID: OnRead`、`SenderType: internal,property`，`Reference0` 是 `YASSP`，`Reference1` 是该角色的名称。让 `OnRead` 的 `Value` 返回以下脚本，`OnContinue` 就会收到 `Reference0: ok`：

```text
\0\_q当前角色：%property[currentghost.scope(0).name]\![raise,OnContinue,ok]
```

`get,property` 给回调传值，`%property` 直接替换到文字中。多项查询中间若有未知项，对应编号缺席，后面的值不会前移。本地 `raise` 在执行到标签时调用 Ghost；同一轮的连续事件依次送达。普通回复会替换待播台词，以 `\C` 开头的追加回复排在当前台词后。要把结果插入当前位置用 `embed`。`notify` 只通知，不把普通的 `Value` 当作下一段台词。示例与异常分支见[真实会话测试](../tests/loop_smoke.py)。

## Linux：Wine 前缀

仅加载 Windows x86 DLL 时才需要 Wine。原生 ELF、直接 stdio 引擎、NAR 安装和普通预览均不触发搜索。下列命令可主动查看候选，**不会启动 Wine、创建目录或加载 Ghost**：

```sh
zig-out/bin/yassp wine-prefixes
```

- 设置了非空 `WINEPREFIX` 时，只使用指定的绝对路径。路径无效不会退回其他环境。已有前缀要有 `drive_c/windows`，且 `dosdevices/z:` 指向 `/`。通常检查可读的 `system.reg` 和 `user.reg`；首次启动时注册表尚未写盘，也可凭 Wine 的更新标记和已安装的 `ntdll.dll` 识别。新目录或空目录可由 Wine 初始化。
- 自动搜索数据根下的 `wineprefix/`、`~/.wine-yassp`、`~/.wine`、XDG 数据目录下的 `wineprefixes/*` 和 `bottles/bottles/*`、`~/Games/*` 及其 `prefix/`。还读取 XDG 数据及配置目录下 `lutris/games` 中的常规 `game.prefix` 路径，并检查 Bottles、Lutris 的默认 Flatpak 位置。只识别字面路径，不执行配置中的命令，也不切换管理器自带的 Wine 版本。
- 只有一个专用前缀（数据根下的 `wineprefix`、`~/.wine-yassp` 或 XDG 的 `wineprefixes/yassp`）时自动使用。找不到候选时，Wine 首次启动在数据根下初始化 `wineprefix/`，不默认创建 `~/.wine`。已有目录内容异常时请检查后再试。
- 未设置 `WINEPREFIX` 时，依次选用**当前 Ghost 的前缀 → 本数据目录的全局默认 → 自动搜索**。同一进程中启动多个 Ghost 可以分别使用不同前缀；不会再把第一个 Ghost 选的前缀广播给其他角色。
- 有多个候选，或只有一个通用、游戏前缀时，启动桌面角色前弹窗确认。方向键选择，回车确认，Esc 取消。默认只记住当前 Ghost；勾选「用作所有 Ghost 的默认值」可保存全局选择，不覆盖其他 Ghost 已指定的路径。
- **本体设置 → 常规 → Wine 前缀…** 修改或清除全局默认。**Ghost 设置 → Wine 前缀** 选择单独的前缀，选「使用全局默认」取消覆盖。「浏览」可以选择自动搜索范围外的有效前缀。修改后下次启动该 Ghost 时生效，不迁移存档或在运行中切换 Wine 环境。
- 通过 Wine 运行的 SHIORI 收到 Windows 格式的文件选择、保存、拖放和包目录路径。例如在 Linux 选择 `/home/me/音乐`，交给辞书的是 `Z:\home\me\音乐\`，可直接拼接文件名。原生 SHIORI 仍收到本机路径。另存为只回传路径，文件由 Ghost 自己写入。
- 已保存的目录失效或变成指向别处的符号链接时不会改用其他环境。运行 `yassp --explorer`，在启动选择窗口用「文件 → Wine 前缀…」修复全局默认，或在对应行打开「Ghost 设置」修复单独选择。无界面模式不弹出选择框。临时用 `WINEPREFIX="$HOME/.wine-yassp" zig-out/bin/yassp --trace` 覆盖本次运行，不改动已保存的选择。

Wine 启动可能修改所选环境的注册表和文件。优先使用独立前缀，不要把游戏或日常办公环境当作测试沙箱。

### Karikeiyaku：Wine 下的 Ghost 兼容补丁

Karikeiyaku（仮契約）是 YASSP 的辞书热补丁机制。Linux 使用 Wine 运行 Ghost 的 SHIORI DLL 时，按以下条件匹配：

1. `ghost/master/descript.txt` 的 `name` 精确匹配登记的 Ghost 全名，目前仅 `Taromati2`。目录名和主角名 `sakura.name` 不参与判断。
2. 有独立身份信息时，还要匹配 [SSP 包 UUID](https://ukatech.shillest.net/ukadoc-spec/list/propertysystem/property-system/general-property/uuid.md)。按 `metainfo`、`githubrepo`、`homeurl`、名称的顺序选取来源，附加 `uuid_base` 后离线计算。Taromati2 当前的 UUID 是 `R5dVNluBvKjtQqjP0dAuoA==`，也识别仅有官方 `stable-mirror` 更新地址的版本。UUID 冲突时跳过；只有名称时不重复检查名称派生的 UUID。这个 UUID 与每次启动生成的 `uniqueid` 或 Ninix 端点 UUID 不同。
3. `ghost/master/dic` 下的 `.dic` 文件中，每条规则指定的函数段必须恰好出现一次。只计算函数段的 SHA-256，CRLF 和 LF 视为相同。更改函数之外的内容不影响识别。一个 Ghost 的多条规则可以分布在不同文件；任何一段已变、缺失或重复，整组都不应用。

当前只修正 [Taromati2 的 `GHOST.INgit`](taromati2.md#wine-已知差异)：检查完盘符根目录即停止，保留对真实上级 `.git/config` 的检查。只读普通 `.dic` 文件，不跟随目录链接；超过扫描上限（32 层、4096 个条目、单文件 4 MiB、总计 32 MiB）也跳过。

命中时输出 `Karikeiyaku: GHOST.INgit`。宿主在 Ghost 包的**同级目录**创建仅本用户可访问的临时视图，因此父目录要可写，文件系统需支持符号链接。仅在引擎载入时读取临时修正的同名辞书。载入完成、首个事件发出之前，路径就切回原包，删除临时辞书。内存中的函数保留修正，存档与新建备份仍写到真实目录；正常卸载后移除临时链接。

不改原始辞书、DLL、加载顺序或系统 Wine，不安装附加辞书。用 `YASSP_DISABLE_KARIKEIYAKU=1` 临时禁用。原生 Windows、原生 Linux 引擎、直接 `module` 调用和安装操作不经过这套补丁。

#### 添加或试用规则

首次使用请跟着 [Karikeiyaku 示例：修改启动问候](karikeiyaku.md) 操作。示例从零创建测试 Ghost，对照启用和禁用补丁的 `OnBoot` 回复，最后校验原辞书。

Linux 版在启动 Wine 引擎时读取**可执行文件旁**的 `data/karikeiyaku.txt` 和同目录的 `.diff`。源码位于 `src/karikeiyaku/data/`。改动不需要重新编译。试用时建议复制整套文件，用**绝对路径**指定自己的索引，避免升级时被覆盖：

```sh
YASSP_KARIKEIYAKU_FILE="$HOME/yassp-patches/karikeiyaku.txt" zig-out/bin/yassp
```

外部索引替换默认索引，不合并。取消该变量即恢复默认。禁用开关优先。索引或所需补丁不可用时使用原辞书，不回退到其他规则。**只使用可信补丁**：新增内容会交给辞书引擎执行。不会从 Ghost 包或当前工作目录自动加载规则。

索引用 UTF-8 编码，每行依次填写 Ghost 全名、包 UUID、函数名、原函数 SHA-256、同目录的 `.diff` 文件名和可选英文说明，列之间用 Tab 分隔。只修改已核对的函数段，不按 diff 头里的路径打开文件，也不模糊匹配。索引最多 256 KiB，每个 Ghost 最多 32 个不同函数；单份补丁最多 4 MiB、总计 32 MiB。不接受符号链接。运行时无需安装 `diff` 或 `patch`。

## Socket SSTP 与 HTTP

桌面模式默认监听回环端口 9801；可用 `--sstp-listen none` 关闭 TCP。要独立测试服务，请在终端 A 使用单独的数据目录和上面的临时包：

```sh
YASSP_HOME="$G/profile" "$Y" --headless --sstp-listen 9801 --limit 2 --ghost "$G"
```

在仓库根目录另开终端 B，分别通过原生 SSTP 和 HTTP 各发一次：

```sh
packet() { printf 'NOTIFY SSTP/1.4\r\nCharset: UTF-8\r\nSender: demo\r\nReceiverGhostName: Alice\r\nEvent: OnFixture\r\n\r\n'; }
packet | ./zig-out/bin/yassp send 9801 -
packet | curl --noproxy '*' -H 'Content-Type: text/plain' --data-binary @- http://127.0.0.1:9801/api/sstp/v1
```

`ReceiverGhostName` 匹配主角名，不指定目标时默认发给第一个。`send PORT [FILE|-]` 也接受完整 HTTP 报文。HTTP 使用 `POST /api/sstp/v1`，正文是一条未压缩的 `text/plain` SSTP 报文，`Content-Length` 按字节填写，不接受分块传输。HTTP 200 不代表内层 SSTP 成功。转发给 SHIORI 的外部事件不会因自填请求头取得本地权限。`--limit 2` 按 TCP 连接计数，不按长连接内的请求数计数；只用于无界面测试，省略则持续监听。

上例的 `curl` 只是发送请求的外部客户端。YASSP 自身的 HTTP 服务和网络下载无需安装 `curl`。

按 [UKADOC 的来源规则](https://ukatech.shillest.net/ukadoc-spec/spec_sstp.html)，`ssp` 模式仅在 DirectSSTP 或已确认的回环连接上接受单一明确的 `SecurityLevel: local`。HTTP 还须具备本机 `Origin`，内层 `SecurityOrigin` 不能代替它。未声明、重复、来自其他网页或目标为 `restricted` 的请求按 `external` 处理。`SenderType` 仍是 `external,sstp`，不因 `local` 变成内部事件。回复可以降级，不能提升权限。

### Linux：Ninix DirectSSTP

Linux 不默认占用 `/ninix`。要让本地应用直接找到 Ghost，桌面启动时加 `--direct`（等同 `--direct=ninix-kagari`）或 `--direct=ninixw`。桌面端可同时使用 TCP，也可用 `--sstp-listen none` 只开 Direct。无界面模式加 `--direct` 后只开 Direct，不能再传 `--sstp-listen`。

例如，沿用上面的临时 Ghost，在终端 A 运行：

```sh
YASSP_HOME="$G/profile" "$Y" --headless --direct --limit 1 --ghost "$G"
```

在终端 B 发送。`Alice` 可以换成主角名、Ghost 全名或发现结果里的 UUID；名字有歧义时用 UUID。客户端自动识别两种布局，不需要指定接收端实现。

```sh
printf 'EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nSender: demo\r\nCommand: GetGhostName\r\n\r\n' | ./zig-out/bin/yassp direct Alice -
```

| 接收端选项 | `/ninix` 中的本机 ABI | 控制套接字的 `GetFMO` 回复 |
| --- | --- | --- |
| `--direct=ninix-kagari` | [公开约定](https://gist.github.com/Tatakinov/4961d66f9d0ff2031a425246c4a8abe1)：长度、信号量、目录路径 | 长度和记录后附 NUL，关闭连接 |
| `--direct=ninixw` | [ninixw](https://github.com/Tatakinov/ninixw/blob/fac818a4b3764132d5eedc0ab94773151c7ef0f8/shm/shm_others.cc)：信号量、长度、控制套接字完整路径 | [长度和记录](https://github.com/Tatakinov/ninixw/blob/fac818a4b3764132d5eedc0ab94773151c7ef0f8/core/baseware/baseware.go#L277-L294)，可以再次查询 |

同一共享内存命名空间只能有一个发布者；两种布局不能同时发布。已有 `/ninix`（包括异常退出留下的对象）不会被覆盖或强制删除。发布失败时桌面继续运行并警告，无界面 Direct 模式报错退出。共享内存要求同一用户、权限 `0600` 和兼容的本机信号量 ABI；不承诺跨位数互通。正常退出撤销本实例的登记和套接字。

`/ninix` 只用来找到套接字。在目录下的 `ninix` 上发送 `GetFMO\r\n`，读取四字节小端记录长度（不含长度字段和末尾 NUL），再读取 UTF-8 的 `UUID.key`、字节 `01`、值、CRLF 记录。使用同目录的 UUID 套接字发送普通 SSTP，响应沿原连接返回。指定的套接字决定收件人，报文里的 `ReceiverGhostName` 不能改投。`--limit` 按已交给路由器的请求计数，不计发现或空连接。未声明级别的事件仍按 `external` 处理。这里的 `GetFMO` 是发现指令，不是 `EXECUTE` 的扩展命令，也不实现 Ninix 的 `CallGhost`。本项目自己的 Unix DirectSSTP 提案尚未同行评审，不作为本版的互操作约定。

### Windows：DirectSSTP 和 FMO

Windows 桌面同时启用 DirectSSTP 和 FMO；无界面模式用 `--direct` 只测 DirectSSTP。准备好示例 Shell 后，在 PowerShell 中构建并组装同类测试包：

```powershell
zig build install fixtures
$g = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
$m = New-Item -ItemType Directory -Force -Path "$g\ghost\master"
Copy-Item -Recurse zig-out\examples\kitsune\shell $g
Copy-Item zig-out\fixtures\fixture-i386.dll $m.FullName
@('charset,UTF-8','type,ghost','name,Demo','sakura.name,YasspDemo','name.allowoverride,0','shiori,fixture-i386.dll') | Set-Content -Encoding ascii "$m\descript.txt"
$env:YASSP_HOME = Join-Path $g 'profile'
.\zig-out\bin\yassp.exe --headless --direct --limit 1 --ghost $g
```

在同一桌面的另一个 PowerShell 中按 FMO 注册的主角名发送，也可把名字替换为目标 HWND：

```powershell
$p = New-TemporaryFile
[IO.File]::WriteAllText($p.FullName, "EXECUTE SSTP/1.4`r`nSender: demo`r`nCommand: GetName`r`n`r`n", [Text.Encoding]::ASCII)
.\zig-out\bin\yassp.exe direct YasspDemo $p.FullName
Remove-Item $p.FullName
```

此时 `--limit` 按 Direct 请求计数。两端均可用 `parse-fmo snapshot.bin` 离线解析已保存的完整 64 KiB `Sakura` 或 `SakuraUnicode` 映射；它不查询当前桌面，也不读取 Ninix 的共享内存。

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

[按 2025 年末版本查阅四类 SSP 功能](ssp-2025.md)。如需较新事件，请看保留了后续扩展的 [SHIORI 事件表](shiori-events.md)。

仓库根目录的 [`.mcp.json`](../.mcp.json) 只配置 [SSP 帮助列出的远程 UKADOC 文档服务](https://ukatech.shillest.net/ukadoc-ssp/other.html)，地址为 `https://ssp.shillest.net/ukadoc/mcp`。支持项目配置的开发工具在重新加载 MCP 或开启新会话后，可用 `list_categories` 查看来源、用 `search_docs` 搜索单个关键词（如 `OnBoot`），再用结果的 `id` 调用 `get_doc`。查询会发往远端，不要提交私有词典或密钥。此配置不启动 SSP、不连接本机控制接口，也不是构建或运行 YASSP 的依赖。
