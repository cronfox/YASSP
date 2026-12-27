# YASSP changelog

按版本记录用户能感知的变化。新条目写在 `## Unreleased` 下，发布时移到对应的 `## <版本号>` 下。

## Unreleased

### Added

- **独立窗口**：每个角色的外壳和气球都可单独拖动。移动角色只带走自己的气球，气球会记住本次运行中调整过的相对位置
- Ghost 可用 `\![move]`、`\![moveasync]` 移动角色，用 `\![set,balloonoffset]`、`\![set,balloonalign]` 调整气球的位置和方向

### Fixed

- 重启后恢复各 Ghost 手动选择的外壳、气球、换装、置顶和倍率，以及拖动后的角色位置与气球偏移。脚本临时调整不覆盖手动选择
- Windows 下，SHIORI 的 `hwnd` 通知为每个角色分别提供真实的外壳和气球句柄

## 0.2.1

### Added

#### 本体设置

- 在「显示」中设置默认置顶状态，分别调整外壳和气球的倍率。应用后，正在运行的 Ghost 也会更新对应选项
- 在「对话与气球」中调整每字间隔、对话超时和选择项超时。新设置从下一段对话开始生效，不打断当前台词
- 在「关于」中查看版本、运行平台和界面后端，也可以复制诊断信息
- 连续点击 YASSP 版本号 7 次可解锁「开发者选项」。SHIORI 事件跟踪需要单独开启，仅本次运行有效

### Changed

- 桌面控件统一使用 wxWidgets。Linux 发布包自带 wxGTK，Windows 发布包需要对应架构的 Visual C++ v14 运行库
- 右键菜单中的「功能」集中放置对话、关闭气球和重置位置。「本体设置」移到「选项」下，快捷键仍是 `Ctrl+,`
- 设置窗口改用左侧分类和分组控件，切换页面不会丢失尚未应用的修改

### Fixed

#### Linux

- 修复使用 wxGTK 3.2 且启用 `G_DEBUG=fatal-warnings` 时，角色窗口尚未显示就退出的问题
- 按住回车或 Esc 关闭语言文件选择器时，重复按键可能连带提交或取消本体设置
- 安装文件选择器打开时，关闭角色窗口也能正常退出，不再需要先关掉选择器

## 0.2.0

### Added

#### 桌面与对话

- 可同时运行多个 Ghost。点击角色、选择气球选项、输入文字和触发计时器都能继续当前对话
- Ghost 返回的 SakuraScript 可以播放台词和动画、切换外壳与换装，并通过 `raise` 触发后续事件
- 主进程提供独立的本体设置窗口，支持简体中文、日语、英语和外部 `.lang` 语言文件
- 可分别开启音乐和视频播放通知。Linux 使用 MPRIS，Windows 使用 GSMTC，默认均关闭

#### 安装与启动

- 可将 NAR 或 ZIP 拖到角色上安装，支持安装条款、追加外壳、补充包和 ZIP-LZMA 压缩
- 可用 `YASSP_HOME` 指定数据目录，或在主程序旁放置 `.portable` 使用便携模式
- Linux 可发现已有的 Wine 前缀，使用共享前缀前会请求确认

#### 兼容性

- 支持 SHIORI/2.x 和 SHIORI/3.0 会话，以及 SHIOLINK 和 SHIORI.EXE 子进程通信
- 支持本机 Socket SSTP 和 HTTP 请求，Windows 另支持 DirectSSTP 和 FMO
- 外壳和气球的缩放与合成可使用 OpenGL 4.3 加速，驱动不可用时改用 CPU

## 0.1.0

### Added

- [源码预览版](https://github.com/cronfox/YASSP/commit/0a4f66a) 可以预览透明外壳、选取 SERIKO 动画帧并将立绘和气球导出为 PNG
- 可从命令行检查协议报文、解析 SakuraScript，并向 SHIORI 引擎发送请求
