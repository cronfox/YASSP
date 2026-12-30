-----------------------------------------------------------------
Yet Another SakuraScript Player

Copyright (C) 2026- Cronfox feat. 桜川ヒナ
https://github.com/cronfox/YASSP
-----------------------------------------------------------------

# 何为YASSP?
YASSP是一款尽可能去兼容SSP的现代跨平台高性能「何か」「伺か」Baseware，
在Linux平台上通过Wine+Wrapper的架构来解决旧有Ghost的兼容性问题，
无需重新编译原有的 SHIORI，也无需重新实现其辞书语言。

# 运行环境
## Linux
X11需要窗口合成器，Wayland推荐支持Layer-shell。
AppImage已含GTK 3.24和PangoCairo；压缩包使用系统提供的这两个运行库。
两种格式都使用系统字体，不含Wine。运行Windows x86 SHIORI.DLL时请另装支持x86的Wine。

## Windows
Windows我暂时无法准备测试环境，但Windows 10及以上的系统理应不会出现问题。

# 开发与测试环境
ThinkPad L13 Gen4: Intel i5-1335U
操作系统: Arch Linux latest, KDE Latest
语言环境: 暂为Zig v0.17.1

# 兼容性问题报告
在Linux平台使用本软件时，如遇到问题，请及时向上游仓库发issue。
Karikeiyaku是本Baseware的数据驱动Wine辞书热补丁机制，
你可以提供对应的PR或者报告Bug的形式来贡献。

# 使用条款
见License, 本品依据BSD 3-Clause的形式提供许可与源代码。

# 第三方软件授权
见 share/licenses/yassp 目录下的内容，AppImage内为 usr/share/licenses/yassp。