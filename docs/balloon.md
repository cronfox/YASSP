# YASSP 气球（Balloon）渲染指南

`yassp balloon` 从解包后的气球目录读取底图、配置和配件，排入你给的文字，生成一张透明背景的 PNG，或在桌面上预览。可以只画气球，也可以把它和一位角色的立绘放在同一张图里。**画面是静态的，不用启动 Ghost。**

## 先画一张

以下命令在仓库根目录、同一个 Linux 终端中执行。构建需要 Zig 0.17.1 和 [wxWidgets 桌面依赖](usage.md#wxwidgets-桌面依赖)，下载示例需要 Python 3.9+。已有程序和素材时，直接把 `Y` 和 `B` 换成自己的路径即可。

```sh
zig build
Y=./zig-out/bin/yassp
python3 tests/fetch_examples.py watersurface
B=zig-out/examples/watersurface
"$Y" balloon "$B" 0 --text '你好，今天去哪里？' -o hello.png
```

- **Linux**：文字渲染在运行时加载 PangoCairo（`libpangocairo-1.0.so.0`），使用系统字体。写 PNG 和比图不需要图形桌面；`--preview` 另需 GTK 3.24 和 Wayland 或 X11 环境。[AppImage](usage.md#linux-预编译包) 已含 PangoCairo 和 GTK。
- **Windows**：文字使用 GDI 和系统字体，预览使用原生窗口。PowerShell 可直接运行 `.\zig-out\bin\yassp.exe balloon zig-out\examples\watersurface 0 --text '你好' -o hello.png`。
- 如果汉字或假名显示成方框，先安装覆盖相应字符的字体，再用 `--font` 指定字体族名，例如已安装的 `Noto Sans CJK SC`。`--font-height` 指定像素高度，不是磅数。

可下载的四套气球均由 ponapalt（SSP BUGTRAQ）以 CC0-1.0 发布。用表中名称替换下载命令的 `watersurface`，目录也改为 `zig-out/examples/名称`。脚本按[素材清单](../tests/balloons.json)中的固定提交和 SHA-256 获取并校验文件；各包附有 `LICENSE` 和 `readme.txt`。

| 名称 | 气球包 | 适合查看 |
| --- | --- | --- |
| `watersurface` | /balloon/for/watersurface/v2 | 第三位角色专用底图、等待标记、在线状态帧 |
| `tooth` | Balloon for Tooth and Nail | 搭档底图的逐图配色 |
| `staysee` | Balloon for Staysee Syncfield | 主角与搭档使用不同底图，搭档缺图时回退 |
| `rain` | Sleety Rain | 两对主角底图与五种输入框 |

## 选对目录、角色和编号

```text
yassp balloon DIR ID [选项] -o FILE
yassp balloon DIR ID [选项] --compare FILE [-o FILE]
yassp balloon DIR ID [选项] --preview
```

`DIR` 是直接放着 `descript.txt` 和 `balloons0.png` 等资源的目录，不是 NAR、Ghost 根目录或 `shell/master`。普通气球的 **`ID` 是 PNG 文件名末尾的实际编号**，不是一对底图的序号，也不是角色的 surface 编号。通常 `0` 在角色左侧，`1` 在右侧，`2`、`3` 是另一对。偶数、奇数分别选图，不会把一张图自动翻转成另一张。具体尺寸和可用编号由素材决定。

`--scope N` 选说话的角色。以 `ID=1` 为例，按下表从左到右取第一张存在的底图，回退时保留编号：

| 角色 | 查找顺序 |
| --- | --- |
| `0` 主角（默认） | `balloons1.png` |
| `1` 搭档 | `balloonk1.png` → `balloons1.png` |
| `2` 第三位 | `balloonp2def1.png` → `balloonk1.png` → `balloons1.png` |

更大的 `N` 将 `p2def` 换成 `pNdef`。例如下面两条都选第三位角色，第一套有专用底图，第二套会使用搭档的 `balloonk0.png`：

```sh
"$Y" balloon "$B" 0 --scope 2 --text '轮到我了。' -o third.png
python3 tests/fetch_examples.py tooth
"$Y" balloon zig-out/examples/tooth 0 --scope 2 --text '轮到我了。' -o partner.png
```

**逐图配置跟随实际选中的底图。** 在 PNG 文件主名后加 `s.txt`，如 `balloonk0.png` 对应 `balloonk0s.txt`。上例第二条因此使用搭档的配色。可覆盖的项目按「默认值 → `descript.txt` → 逐图配置」逐项读取；只改 `origin.y` 不会清掉 `origin.x`。不同编号的逐图配置不会互相继承。包信息、`use_self_alpha`、`use_input_alpha` 等全局设置应写在 `descript.txt`。箭头等配件的 `*.filename` 另有查找顺序，优先逐图指定或角色专用名，再找通用资源。

传统色键模式下，索引色 PNG 以左上角的**调色板编号**为透明键。相同 RGB 的另一编号仍可用作不透明背景，气球按钮的文字间隙也可以点击。真彩色 PNG 仍按 RGB 取色键；显式启用的内嵌透明度和 `.pna` 遮罩另行处理。`paint_transparent_region_black,1` 只把可见的色键像素涂黑，不覆盖原有透明度。

## 排文字、选项和状态图

正文默认为空。`--text TEXT` 和 `--text-file FILE` 二选一，`--text-file -` 从标准输入读。文字参数合计上限为 64 KiB，按 UTF-8 字节计。要分行，传入真正的换行符；`\n`、`\q[...]` 等 SakuraScript 指令只会作为普通字符显示。

```sh
"$Y" balloon "$B" 2 --text '要去哪里？' \
  --choice '海边' --choice '山里' --anchor '地图' --visited '上次的路线' \
  --select 1 --wait -o menu.png

printf '%s\n' 一 二 三 四 五 六 七 八 九 十 十一 十二 十三 十四 十五 十六 |
  "$Y" balloon "$B" 0 --text-file - --scroll 2 --up --down -o page.png

"$Y" balloon "$B" 0 --text '收到消息。' --sender 'Demo' --number '1' \
  --online 3 -o message.png
```

| 参数 | 画面效果 |
| --- | --- |
| `--choice TEXT`、`--anchor TEXT`、`--visited TEXT` | 在正文后另起行追加选项、锚点、已访问锚点。三者均可重复，保留命令行顺序。 |
| `--select N` | 在上述所有条目中从 `0` 开始计数，显示选中或悬停样式。正文不计入，换行不改变编号。示例中 `1` 是「山里」。 |
| `--font FONT`、`--font-height N`、`--disabled` | 覆盖字体名、字高或显示禁用状态的文字样式。 |
| `--scroll N` | 从排版后的第 `N` 行开始显示，首行为 `0`；竖排时按列计。超出末页时停在末页。 |
| `--up`、`--down`、`--wait`、`--marker` | 指定上箭头、下箭头、等待点击图标、正文标记。箭头和滚动位置可分别设置。 |
| `--online FRAME` | 选择在线状态图的单帧，如 `3` 对应通用资源 `online3.png`，不会自动播放。 |
| `--sender TEXT`、`--number TEXT` | 绘制 SSTP 发送者信息、编号文字，不会发送网络请求。 |

正文按底图的 `origin`、`validrect` 和 `wordwrappoint` 确定起点、裁剪与折行位置。负坐标从右边或下边反算，`--4` 才是相对左上角的负四像素。横排用 `wordwrappoint.x`，竖排用 `wordwrappoint.y`。`windowposition` 和 `communicatebox` 使用各自的规则，不做这种反算。

`validrect.right` 和 `validrect.bottom` 还兼容 SSP 的旧式边距写法：换算后仍为零或负数时，再从对应边缘计算一次。比如「茶兔＆茶鹿」的 65 像素高气球写了 `validrect.bottom,-80`，下边界是 50，配合 `validrect.top,7` 可用 43 像素。若某一轴的范围不足 16 像素，SSP 会把该轴换算后的终点当作右边距或下边距，再裁剪到底图内。

`wordwrappoint` 是允许起笔的最后位置，不是文字的裁剪边界。末字从折行点或之前起笔，且能完整放进 `validrect` 时，会画完这个字再换行。`\q` 标题按整块计算，`\__q` 的内容和正文一样折行。输入框仍按自身宽度换行。竖排按字高向下送字，只在换列时加 2 像素间距；例如 12 像素字高的列距为 14 像素。

`vertical,1` 使正文从上到下、从右到左排列，组合字符留在同一格，换行向左移动，下线画在列的右边。发送者文字和计数器也竖排，输入框仍然横排。竖排字体不可用时选系统日文 Gothic 字体；实际字形取决于已安装的字体和平台。横排的 `font.name` 等字体列表可混用系统字体名和气球包内的 TTF、OTF、TTC 文件名。字体仅在当前渲染中使用，不安装到系统。

`font.*` 定义正文，`disable.font.*` 定义禁用文字；未指定禁用颜色时按可见底图主色与正文色 2:1 混合。主色从最多 4096 个像素估算。选项用 `cursor` / `cursor.notselect`，锚点用 `anchor` / `anchor.notselect` / `anchor.visited` 的字体颜色、阴影、框、下线和画笔、画刷设置。`blendmethod` 可指定 `none` 或去掉 `R2_` 前缀的 Win32 光栅操作名。

### 逐图配置与状态图

- 每个文件按自身的 `charset` 读取；解码失败时先自动检测，再用「常规」中的气球定义编码兜底。没有声明时优先识别 UTF-8 BOM；无 BOM 且未配置时，先尝试 UTF-8，再用 CP932。值开头的 `\` 与 `%` 需写成 `\\` 与 `\%`，它们不会作为脚本或环境变量执行。
- `name`、作者与更新地址、`dpi`、`mousecursor.*` 和透明设置只读包级定义。`number.font`、`sstpmessage.font`、`communicatebox.font` 的默认字体名在包级确定；只改逐图正文不改变它们。只在逐图文件启用竖排时，坐标默认值仍来自包级的横排布局。
- `use_self_alpha` 为 `1` 时启用内嵌透明度，无透明通道或遮罩时仍使用色键；`full` 可使无透明通道的图片全不透明。`paint_transparent_region_black` 控制仍可见的透明键色是否转为黑色。输入框半透明还须启用 `use_input_alpha`，编辑区域背景保持不透明。`overlay_outside_balloon,1` 允许配件越过轮廓，必要时扩展画布；定位仍以底图为准。
- 逐图 `arrow.filename`、`marker.filename`、`sstpmarker.filename`、`onlinemarker.filename`、`clickwaitmarker.filename` 填不带扩展名的文件主名。未指定时先找当前角色的配件（例如 `arrowp2def0.png`、`markerk.png`），再查全局主名。`sstp` 先试 `_new`，正文标记缺图可借用旧 `sstp.png`。
- 常驻时 `\![*]` 和 `%*` 在当前笔位插入标记。`\x` 显示等待图标。滚轮和箭头都按行滚动，竖排按列。`\![enter,onlinemode]` 强制主角显示在线状态，`\![leave,onlinemode]` 解除。HTTP/RSS 请求按发起角色显示在线动画和流量，`--nodescript` 抑制该提示。帧按编号循环，`onlinemarker.interval` 默认 500 毫秒、最小 50 毫秒。
- `Marker` 是发送者栏的纯文字；`MarkerSend` 传给通信对象。受信任的本地 SSTP 可用 `Option: nodescript` 关闭发送者提示，外部来源或受限模式不能隐藏来源。`sstpmessage.xr` 限制横排终点，竖排改用 `sstpmessage.yb`。计数器用 `number.x` / `number.xr` 与 `number.y` / `number.yb` 设置末端，显示网络更新进度或脚本自定义文字。
- `dpi` 是底图设计值，默认为 96。常驻窗口将屏幕逻辑 DPI 与用户倍率合并；静态导出保留原始像素。`windowposition.x` 可为像素、`center`、`top` 或 `bottom`。不支持的关键字（例如 `left`）按偏移 0 处理并记录警告。`windowposition.limit,0` 允许越过工作区边缘，不解除窗口管理器或合成器自身的限制。
- `cursor` 与 `mousecursor` 都指定可操作区域（如选项、按钮与滚动箭头）的指针。`mousecursor.text`、`.wait`、`.arrow` 分别用于编辑、等待和不可操作区域。先找气球本地资源，失败后回退到 Ghost 与系统默认值。

## 常驻对话中的定位与图片

以下指令由运行中的 Ghost 发送，静态预览的 `--text` 不执行脚本。

- `\b[6,--fallback=4,--fallback=2]` 依次查找气球 6、4、2，再尝试默认图。`\b[-1]` 只隐藏气球。
- 侧边气球先与默认底图的下边缘对齐，再加逐图 `windowposition.y` 和角色偏移。左侧以 0 号图为准，右侧用 1 号图；缺一侧时先借同一角色的另一侧。比如默认图高 252、当前图高 336、`windowposition.y,84` 时，两图顶边齐平。`\![set,balloonoffset,0,0]` 仅覆盖角色偏移，不取消底图对齐。顶置、底置和输入框不套用此规则。

- `\_l[12,8]` 把文字起点移到正文原点右侧 12 像素、下方 8 像素。`@` 表示相对当前笔位，省略的轴保持不变。`\n[half]` 换半行，`\n[150]` 换一行半。
- 横排时，紧跟 `\_l` 的纯 `█` 色块按当前字体的实际排版宽度绘制，高度为一个字号。可用 `\f[color,255,0,0]` 分段换色，或用 `\f[name,...]` 换字体；后画的方块覆盖先画的方块，越界部分裁剪。混排文字、带装饰的链接和输入框仍按普通文字绘制。
- `\_b[icons/button.png,inline,--option=use_self_alpha]` 随正文排版；把 `inline` 换成 `centerx,centery` 可按底图大小居中。可指定 `--clipping`、`--scaling`、`--option=foreground` 或定位图片的 `--option=fixed`。
- 不同字号和行内图片默认按行首侧对齐（横排靠上，竖排靠右）。`\f[valign,center]` 或 `\f[valign,bottom]` 按实际字高和图片尺寸对齐，行间距不计入对齐范围。
- `\__q[OnPick]\_b[icons/button.png,inline]\__q` 是纯图片选项。点击范围随滚动、裁剪和气球缩放调整，回调文字不含内部定位标记。
- 受信本地脚本可使用 `ghost/master` 内的相对 PNG 路径，或把带引号的 `"data:image/png;base64,…"` 放在文件名位置。逗号是数据的一部分，不能省略引号。无效、缺失或超限图片会被跳过；不从 URL、可执行文件、符号链接或包外目录取图。
- `\q` 标题从当前笔位开始，不会因行末空间不足移到下一行。横排时可以画到气球左右边缘，竖排时可以画到上下边缘；图片外的部分不会显示。需要自动换行时用 `\__q`。选项、锚点和内联图的点击范围跟随可见内容；锁定气球重绘时沿用已显示的画面和点击范围，解锁时更新。

## 输入框与合成立绘

运行中可用 `\![open,sliderinput,level,0,50,0,100]` 打开滑块。拖动或点按轨道后按回车，`OnUserInput` 的前三个引用依次是 `level`、当前数值、`0,100`。手指或鼠标离开轨道时继续本次拖动，不移动气球。普通输入、通信和教学支持 SHIORI 候选；密码框不请求候选。日期、时间、IP 和滑块的格式与事件差异见 [S208–S220](ssp-2025.md#sakurascript) 及[输入事件](shiori-events.md#输入框)。

运行中，`\![open,textareabox,memo,-1,,--placeholder=请输入内容]` 打开多行框。Enter 换行，Ctrl+Enter 或 OK 提交，Esc 取消；回传文本以 SOH（字节 1）分行。`balloonc5s.txt` 的 `communicatebox.x/y/width/height` 同时框住正文和按钮行，不继承单行框尺寸，默认四边各留 8 像素。字高取正文的 `font.height`。缺少 c5 时借用当前说话角色实际选中的底图。

`ok_up/down.png`、`cancel_up/down.png` 和 `mode_up/down.png` 表示抬起、按下两种状态，只有在同一按钮上松开才生效。开启开发者模式后，Ctrl+S 或 Ctrl+Shift+Insert 打开 Send 框，模式键切换为通信。普通 Ghost 草稿不能切入 Send。地址栏优先使用 c4，缺图时使用原生对话框；两者都保留安装确认。

加 `--input` 后，`ID` 改指 `ballooncID.png`，不再表示左右。`0` 至 `5` 依次是 Send、Communicate、Teach、Input、Address Bar、Textarea。只有 `5` 缺图时回退到说话角色的普通 `0` 号底图。输入区用 `communicatebox.*` 布局，横排显示。`--placeholder` 将给出的文字按提示文字样式显示；`--pressed ok`、`--pressed cancel` 或 `--pressed mode` 选择按下的按钮图。这些输入状态须配合 `--input`，按钮外观取决于包内资源。

```sh
"$Y" balloon "$B" 3 --input --placeholder --text '请输入名字' -o input.png
python3 tests/fetch_examples.py kitsune
K=zig-out/examples/kitsune/shell/master
"$Y" balloon "$B" 0 --shell "$K" --surface 0 --text '你好！' -o scene.png
"$Y" balloon "$B" 1 --shell "$K" --surface 10 --scope 1 --text '我在这里。' --preview
```

`--shell DIR` 把一张静态立绘和气球合成到同一画布，既可输出 PNG，也可预览。`--surface ID` 仅与 `--shell` 一起用，默认 `0`；`--scope` 同时选择立绘的默认换装和气球角色，不会帮你改 surface 编号。位置还受 Shell 的对齐方式、立绘偏移和气球的 `windowposition` 影响。预览显示的是这张合成图，不是两个独立的交互窗口。只看立绘、手动换装或选帧见[上手指南](usage.md)。

### 选择、说明与移除

Ghost 根目录下的 `balloon/<目录名>/descript.txt` 可定义随 Ghost 更新的专用气球。它只出现在所属 Ghost 的气球列表里，不安装到公共目录。启动时优先使用 `--balloon`、该 Ghost 已保存的选择或声明的推荐气球；都没有时先选专用气球，再用本体默认气球。要恢复「梵鐘」自带的气球，可在该 Ghost 的气球菜单中选择「梵鐘」。

在气球菜单或管理器中选择条目可预览 `thumbnail.png`、`thumbnail.pnr` 或 JPEG。PNR 会把与左上角像素 RGB 相同的所有像素设为透明。「信息 → 关于此气球」会打开当前包内的说明。优先使用 `readme` 指定的文件，再依次尝试 `readme.md`、`readme.rtf` 和 `readme.txt`。RTF 只提取可读文字，不执行嵌入对象。`readme.charset` 优先于「常规」中的说明文件编码。修改这两个编码选项后重启生效。

`recommended.ghost` 接受 Ghost 名或 UUID，`recommended.ghost.path` 接受相对目录。若不匹配，桌面会先显示警告，拒绝保留原选择；启动时改用相容气球，没有则使用内置气球。无界面启动不自动确认不匹配的选择。移除 Ghost 后，只有不再匹配其他安装、未被占用的专属气球才会列入单独的回收站询问。

在 `currentghost.balloon`、`balloonlist`、`history.balloon` 可查询 `id`、`uuid`、`metainfo`、`githubrepo`、`uuid_base` 和推荐信息。`currentghost.balloon.scope(0).scaling` 返回实际横纵倍率，`vertical` 返回当前图片的书写方向。

## 读结果、与 SSP 比图

至少选一种输出：`-o` 写带透明通道的 RGBA PNG；`--compare` 对照已有 PNG，可同时用 `-o` 保存当前结果；`--preview` 单独使用。终端摘要中的 `balloon` 是请求的编号，`asset` 是实际底图名，`lines`、`first`、`visible` 分别是排版总行数、首个可见行的索引和可见行数，`size`、`origin` 是输出画布的尺寸与原点。

```sh
"$Y" balloon "$B" 0 --text '你好，今天去哪里？' --compare hello.png -o current.png
```

这里比较的是开头保存的图。换成自己的 SSP 参考 PNG 时，先对齐底图、角色、透明度、文字、状态和裁剪范围；建议先不传文字，只比底图，再逐项加入文字和配件。比图退出码与 `render` 相同：`0` 相同（两边都完全透明的像素忽略 RGB），`2` 不同，`1` 命令出错。字体文件、替代字体、字宽和抗锯齿都会影响像素，甚至改变折行位置；**不保证跨平台或与 SSP 逐像素一致**。

本页的 `balloon` 命令对照的是资源选取、排版和指定状态下的一帧。它与 `boot`、`request` 等诊断命令独立，不执行 SakuraScript，也不能点击选项。要让真实 Ghost 驱动气球、接收输入和派发选择或锚点事件，请用[无参数桌面启动](usage.md#准备桌面角色)或 `yassp --ghost 包目录 --balloon 气球目录`。

规格参考：UKADOC [气球目录与文件命名](https://ukatech.shillest.net/ukadoc-spec/manual_balloon.html)、[气球 descript.txt 各项定义](https://ukatech.shillest.net/ukadoc-spec/descript_balloon.html)、[逐图覆盖规则与例外](https://ukatech.shillest.net/ukadoc-spec/descript_balloon.html#caption_override)。
