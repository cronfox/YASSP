# 下一版规格：Taromati2 互操作性

目标是让用户拿到 [Taromati2](https://github.com/Taromati2) 的公开发行包后，无需改写辞书、替换 DLL 或手工搬动资源，就能完成从安装到再次启动的对话流程。这里列的是**下一版的验收条件**，不是当前版本已通过的兼容性声明。

## 环境与输入

- 只在本地、可还原的私有环境运行第三方 Ghost。基准为 Windows 10 x64 虚拟机，SSP 与 YASSP 使用独立数据目录和相同的干净快照。记录 Windows、SSP、YASSP 版本及系统区域设置。Wine 结果单列，不代替 Windows 验收。
- 固定[同一次上游发布](https://github.com/Taromati2/package-factory/releases/tag/47755548778)的 `Taromati2.nar` 和 `full_data_pack.nar`，对照[上游元数据](https://api.github.com/repos/Taromati2/package-factory/releases/471846129)核验 SHA-256。不要把包含 SSP 的整合包当作 Ghost 安装包。
- 不将包、立绘、辞书、存档、私有交互记录或虚拟机信息提交到仓库或上传到公共 CI。仅使用测试身份和临时输入，不采集口令。安装与运行分开；安装不能自动执行包中的程序。进程隔离不等于权限沙箱。

## 可复现流程

| 操作 | 通过条件 |
| --- | --- |
| 在空数据目录安装 `Taromati2.nar` | 支持 ZIP-LZMA，按每个成员的标志辨别是否有结束标记。识别单层包装目录，忽略同级 `.nar_icon`。显示 `terms.txt`，拒绝或关闭不落包；由测试者明确同意后才发布。`ghost/Taromati2` 下有 Ghost 和 `shell/master`，`balloon/wiz` 独立可选，不重复嵌套。没有 SHIORI 进程启动。 |
| 关闭目标后安装 `full_data_pack.nar` | `accept,橘花` 匹配主角名。`directory,ghost/master` 相对于该 Ghost 根目录，补充资源合并至其中；保留原 `install.txt`、其他 Ghost 和用户数据。目标不存在或有歧义时不写入。 |
| 双击 YASSP | 通过 `descript.txt` 的 `shiori,shiori/aya.dll` 选择原包引擎，用相应位数的独立 Wrapper 调用。首启对话按顺序显示橘花与斗和、中文文本和 wiz 气球，不能直接显示脚本标签。 |
| 完成首启交互 | 跟踪空闲 `GET OnSecondChange` 推进的姓名、密码和补全提示。输入框与气球里的“跳过”必须能同时操作；分别试提交、跳过、Esc 和按 ID 关闭（`\![close,inputbox,ID]`）。不得记录密码。选择或 `raise` 后继续使用同一会话，不能重复弹出已关闭的输入框。 |
| 操作桌面 | 双击主角普通不透明区域，从休闲菜单进入话题分支；试 F2 中文沟通。核对 `\_l`、相对换行及缩放后的文字与点击区域，区分有文字链接和只有内联图片的选项。检查触碰区域及透明孔洞，未由 Ghost 处理的右键才进入宿主菜单。切换或关闭后无残留窗口。 |
| 退出、再次启动和重装 | 正常结束会话并卸载引擎。再次启动读取之前的测试存档，不无故重复首次设置。重装前后比较存档和包目录；拒绝可能使运行中存档写入备份的整树替换。 |

## 需要独立对照的行为

- **轻量包和完整版分开验收。** [上游说明](https://github.com/Taromati2/Taromati2/blob/master/docs/points_for_attention.md)指出轻量包首启会请求联网补全。分别记录未补全、已装数据包、[离线完整版](https://github.com/Taromati2/stable-mirror/tree/f2ae90f60fd696f804f4c180af73bafae09c3bb1/Taromati2)三种状态。只安装数据包不能判为字典已更新或 `QuickStartVersion` 已切换。
- **在线补全另设授权用例。** 根据[安装回调](https://github.com/Taromati2/package-factory/blob/9b6e3d5d25dbd7ab9e5995fe6feb951ec210bbfc/Taromati2/ghost/master/dic/system/event_response.dic#L379)跟踪 `execute,install,url`、`OnInstallComplete` 的 `Reference1=Taromati2 full data pack`、`update,ghost+shell+balloon` 与重载。必须先安全保存并停止写入，更新成功才重载；失败保留旧包并报告。断网、取消和校验失败不得阻塞退出或被报告为成功。禁止靠开放任意外部命令通过测试。
- **关闭与兼容回退。** [上游框架](https://github.com/Taromati2/package-factory/blob/9b6e3d5d25dbd7ab9e5995fe6feb951ec210bbfc/Taromati2/ghost/master/dic/aya/master/shiori.dic#L436)对未匹配事件可能返回 400。分别记录 `OnCloseAll`、`OnInstallCompleteEx` 返回 400 和 204 时 SSP 的下一事件，不全局等同两种状态。比对单关、全退及重启后的 [SQL、AI 和 MAGIC 存档](https://github.com/Taromati2/package-factory/blob/9b6e3d5d25dbd7ab9e5995fe6feb951ec210bbfc/Taromati2/ghost/master/dic/system/bootend.dic#L743)。
- **引擎内扩展。** 保留原 `shiori/aya.txt`、相对基准目录和编译辞书。区分 YAYA 内部的 SAORI 调用与宿主 `module saori` 诊断，单列数据库、农历和简繁转换的结果。不要只凭 DLL 文件名替换成原生引擎。

## Wine 已知差异

上游发行包不包含 `ghost/master/profile/`。YASSP 在启动 SHIORI 前创建这个存档目录；否则[上游数据库初始化](https://github.com/Taromati2/package-factory/blob/9b6e3d5d25dbd7ab9e5995fe6feb951ec210bbfc/Taromati2/ghost/master/dic/system/SQL.dic#L32-L39)在复制失败后会递归重试。仅解包成功不能说明数据库可用。

另一个独立问题在 [GHOST.INgit](https://github.com/Taromati2/package-factory/blob/9b6e3d5d25dbd7ab9e5995fe6feb951ec210bbfc/Taromati2/ghost/master/dic/aya/master/file.dic#L208-L217)：找不到上级 `.git/config` 时，辞书逐层追加 `/..`。Wine 仍将盘符根的上一级解析为根目录，路径越来越长，直到触及引擎循环限制。没有兼容补丁时，YASSP 的 `OnFirstBoot` 会超时；只延长宿主等待时间不能解决重复查找。

**原版 SSP 也能复现。** 使用 [SSP 2.9.53d](https://sspnormal.shillest.net/archive/ssp_2_9_53d.zip)、同一轻量 NAR 的原始辞书和 DLL、空存档与非 Git 目录，直接运行 `wine ssp.exe --option nobootcheck --sstp-listen none --ghost Taromati2`，没有 YASSP 进程。系统 Wine 11.23 在 95 秒观察期结束时仍显示加载窗，文件跟踪中超过 6900 次长父路径查询。另一个只改变路径归一化算法的实验版 Wine 约 35 秒出现角色和气球，仍有大量重复查询。两组都启用文件跟踪并在无声的 Xvfb 环境禁用了 XAudio 2.7–2.9；否则 SSP 在加载 SHIORI 之前即在 `xaudio2_9.dll` 异常退出。此对照不是 Windows 10 测试，也不是永久挂死的证明。

YASSP 通过 [Karikeiyaku](usage.md#karikeiyakuwine-下的-ghost-兼容补丁) 在加载时临时修正命中的函数段，保留真实 Git 检查，最多搜索到盘符根。无需创建 Git 仓库、安装附加辞书、替换 DLL 或修改系统 Wine。对照时可设 `YASSP_DISABLE_KARIKEIYAKU=1`。

## 当前验收边界

下表是 Linux、系统 Wine 11.23 和隔离 X11 桌面下的离线结果。**Windows 10 原生对照尚未执行。** 轻量包和追加数据包的测试各自使用空数据目录、新 Wine 前缀和独立用户目录。仅清空 Ghost 目录可能仍然触发引擎从其他位置恢复状态。下列时间从启动进程计到角色和气球出现，是各一次实测，不是性能保证。Git 对照组使用已有的只读仓库作为父目录，不是安装要求。

| 用例 | 结果 | 边界 |
| --- | --- | --- |
| 轻量包与补充包 | 通过安装检查 | 单独安装和追加安装分别使用空数据目录。补充内容进入 `ghost/master`，保留原安装清单及 `QuickStart.dic`。未执行在线补全，也未观察到联网成功回调 |
| 未修正的普通目录首启 | 复现阻塞 | 原包引擎创建了数据库，但 `OnFirstBoot` 超时。原版 SSP 对照也持续查询根目录的上级 |
| 普通目录，轻量包 | 首启、交互、重启通过 | 首启 2.72 秒，重启 2.96 秒。原版 DLL、辞书和相关配置共 104 份，运行中和退出后 SHA-256 均未改变 |
| 普通目录，轻量包加官方数据包 | 首启、交互、重启通过 | 首启 2.77 秒，重启 3.01 秒。核对 105 份原始文件。`QuickStart.dic` 仍在，不把这当成完成了在线更新 |
| 运行时修正的生效范围 | 通过 | 仅载入阶段使用临时辞书，显示窗口时临时目录已删除，正常退出后路径别名也已移除。另用[隔离测试](../tests/karikeiyaku_smoke.py)检查包目录改名、函数外编辑、同名异 UUID、不同名、段落修改或重复、原生引擎与手动禁用 |
| 离线版对话 | Git 对照组部分通过 | 使用固定镜像的默认 Shell、原版辞书和 DLL，另装同一镜像的 wiz，不含其他外壳和音频。实测姓名提交、Esc 取消输入、双击打开菜单、选择「休闲 → 话题」和 F2 输入中文后收到 `OnCommunicate`。没有逐字比对回复 |
| 输入框、选择项和菜单 | 两种普通目录安装均通过 | 姓名和密码提示各点一次「跳过」，每次收到 `OnChoiceSelectEx` 并恢复空闲 `GET OnSecondChange`。双击后点菜单文字间的黑色背景，进入「休闲 → 话题」。F2 中文输入按回车后仅收到一次 `OnCommunicate`。密码遮蔽与按 ID 关闭另有原创回归用例 |
| 退出与再启动 | 两种普通目录安装均通过 | 全退依次收到 `OnCloseAll`、`OnClose`、`OnDestroy`，退出后无残留窗口。相同数据目录再次启动收到 `OnBoot`，没有重复 `OnFirstBoot`。数据库、AI 和变量文件有写入，未核对 SQL、AI、MAGIC 的全部内容 |
| 引擎内部扩展 | 部分通过 | 在独立的原引擎调用中观察到 `debeso.dll`、`lunar.dll` 和 `ChConverter.dll` 加载。已确认数据库文件创建，不把模块加载当作农历或转换结果正确的证明 |
| Mini 音乐播放器 | 通过本地选曲检查 | 在隔离桌面的原版轻量包中用「添加文件」和「添加目录」选取包外的静音样本。实测 48 秒 MP3 的暂停、继续、停止和切歌，MP3 结束后可自动播放下一首 FLAC。使用空音频输出，未检查音箱音质或歌词同步 |

默认 `ssp` 模式下，重载 Ghost 或重启后可以直接播放旧歌单中的本地文件，包括 Wine 的 `Z:\` 路径。受限模式不把歌单当成授权；请在播放器中重新选择文件或其所在目录。可用格式见[本地音乐](usage.md#ghost-音效和本地音乐)。

SSP 2.9.53 的事件对照使用原创 SHIORI 探针和本地安装包，不是第三方 Ghost 存档测试。`OnCloseAll` 返回 `400` 或 `204` 后均收到 `OnClose`；`OnInstallCompleteEx` 返回这两种状态后均收到 `OnInstallComplete`。单包成功拖放也收到 `OnInstallCompleteAll`。这些是特定事件的兼容行为，不能将其他事件的 `400` 当作成功或空响应。

## 判定

比较事件顺序、分支、可见状态和持久化结果，不要求随机台词或不同字体的像素完全相同。每项标记通过、失败或未测；失败时留下最短复现、首个偏离 SSP 的事件及影响范围。不能用单条 `OnBoot` 成功、Wine 截图或模板 Ghost 的结果替代整条流程。可公开的回归测试应使用原创辞书和许可明确的素材复现相同的协议边界，不按包名特判。
