# YASSP Repository Guidelines

A Ukagaka Baseware based on Ziglang.

## Project Overview

YASSP（Yet Another SakuraScript Player）是用 Zig 实现的伺か桌面本体，面向 Linux 和 Windows，按功能逐项对齐 SSP。

## Architecture & Data Flow

1. `src/main.zig` 分流。常驻模式由 `src/app.zig` 管理配置目录锁、已安装包和 SSTP 端点，每个 Ghost 启动一个 `__live` 子进程。`src/cli.zig` 的静态预览和导出不经过常驻事件循环。
2. `src/resident.zig` 启动 `src/session.zig` 的解释器线程；`--headless` 复用同一循环。`src/worker.zig` 选择 SHIORI 后端：动态库交给 `src/wrapper.zig` 隔离加载，SHIOLINK 和 SHIORI-EXE 走 `src/transport/`。不要把 `src/ipc.zig` 的私有帧当作 SHIORI 报文。
3. SHIORI 回复中的脚本由 `src/sakura.zig` 分词，`src/player.zig` 按时钟和等待点推进。新增指令时检查 `src/sakura/catalog.zig`、播放器和 Session 的实际处理；`raise`、`embed` 等在播放到达时才回送引擎。
4. `src/stage.zig` 持有每个 Ghost 的播放和外观状态，通过 `src/relay.zig` 交接快照。`src/scene.zig` 在渲染侧解码与合成；`src/desktop.zig` 接收窗口输入，点击、选择和按键再进入会话。

## Key Directories

- `src/app/` 放主进程服务，`src/session/` 放单个 Ghost 的会话逻辑，`src/stage/` 管理外观和动画。输入事件在 `src/input/` 转换，窗口行为在 `src/desktop/` 处理。
- `src/shiori/` 管理与引擎的事件和回复，`src/sstp/` 管理外部发现、路由和传输；`src/sakura/` 解析脚本指令。移动实现时保持 `src/root.zig` 的公共名称和测试导入。
- `src/surface/` 处理 Shell、合成和碰撞，`src/balloon/` 处理气球布局、字体和绘制。修改共享渲染时同时考虑静态导出和常驻窗口。
- `src/preview/`、`src/platform/` 放平台适配，公共行为留在 Zig 层。设置、菜单和管理器用 `src/ui/` 的 wxWidgets 桥接，不另写一套平台 UI。
- `src/nar/` 负责归档验证和安装；`src/explorer/` 负责包管理。Wine 辞书补丁放在 `src/karikeiyaku/data/`，按 Ghost 名和函数段指纹匹配，拒绝冲突 UUID，不改原始辞书。新增规则参考 `docs/karikeiyaku.md`。

## Development Commands

在仓库根目录执行，按需选用：

```sh
git submodule update --init --recursive -- vendor/7zip vendor/encoding
zig build                         # 桌面版，输出到 zig-out/bin/
zig build run -- --help           # 查看命令行参数
zig build host -p zig-out/host    # 仅宿主，不构建 wxWidgets 桥
zig build wine                    # Linux 桌面版加 x86 Windows DLL 包装器
zig fmt --check src/player.zig    # 换成实际修改的 Zig 文件；无独立 lint 目标
zig build test fuzz-test          # 单元测试及 Zig Smith 语料
zig build fuzz -- 10000 12345     # 迭代次数、可重放种子
```

## Code Conventions & Common Patterns

### 权威文档

最新的Ukagaka(包括SSP等和广泛可用的SHIORI)的相关权威文档应当使用Ukadoc MCP进行查询，其次是更新ukadoc submodule(可作为权威来源速度过慢时的权威参考，但仅限Ukagaka相关协议内容)。

### 代码风格

- Zig 标准库已有相应功能时，优先使用标准库。文件名和变量用 `snake_case`，类型用 `PascalCase`，函数用 `camelCase`。同一子系统沿用 `src/balloon.zig` 与 `src/balloon/` 这样的组织方式。
- 显式传入 `std.Io` 和分配器。需要替换外部调用时，参考 `src/live_types.zig` 的 `Dispatcher`，用上下文和函数指针注入。
- 内部文本用 UTF-8，区分原始报文与解码结果。跨帧、跨线程保留借用切片时须持有其底层数据或复制到长生命周期分配器。UI 回调通过队列交接，不阻塞等待 DLL。
- 用 `try` 传播错误，`defer` / `errdefer` 管理资源。仅对明确可恢复的错误回退，区分请求失败与传输断连。

### 提交规则

- 每完成一项独立改动，运行与该改动相关的验证；通过后立即在本地提交，无需等待用户另行要求。
- 一次提交只解决一个问题。将同一改动所需的代码、测试、文档和 `CHANGELOGS.MD` 条目一起提交，不把无关改动攒到最后。
- 只提交本次任务产生的内容，保留用户和其他任务已暂存或未暂存的修改。未经用户明确要求，不推送、不打标签、不发布。

### 提交格式

- 标题用 `type(scope): summary`。`type` 和 `scope` 小写；范围写实际改动的子系统，如 `desktop`、`balloon`、`shiori`、`i18n`。
- `summary` 用简短的英文过去式描述完成的改动，以小写动词开头，末尾不加句号。保留专有名词和协议名的大小写。
- 常用类型：`feat` 新功能、`fix` 修复、`perf` 性能、`refactor` 重构、`test` 测试、`docs` 文档、`style` 格式、`chore` 维护。
- 标题说清楚即可省略正文。需要交代原因、行为变化或测量结果时，空一行后用 `- ` 分条说明；有关联问题时可在对应条目末尾标注 `(#编号)`。

```text
fix(balloon): kept the balloon attached when its character moved

- Dragging the balloon changed its offset without moving the character.
- Restored that offset when the next line of dialogue appeared.
```

```text
docs(agents): documented the commit message format
```

## Important Files

- `build.zig` 定义构建步骤和模块注入，`build.zig.zon` 定义版本和依赖，`src/root.zig` 汇集核心模块及测试。平台构建和验收命令以 `.github/workflows/ci.yml` 为准。
- 新增界面文本时同步 `src/i18n.zig` 的 `Key` 和 `i18n/` 下的 `en.lang`、`zh-CN.lang`、`ja.lang`；缺键会导致编译失败。
- 用户操作与绘制查 `docs/usage.md`、`docs/balloon.md`；协议与事件查 `docs/shiori3.md`、`docs/shiori-events.md`。支持范围变更同步 `docs/compatibility.md`、`docs/ssp-2025.md` 和 `CHANGELOGS.MD` 的 `Unreleased`。

## Runtime/Tooling Preferences

- 使用 Zig 0.17.1 和 Zig 包管理器；`zig build --fetch` 可预取依赖。第三方源码用 `vendor/` 下的 Git 子模块。`.mcp.json` 配置开发用 UKADOC 查询；离线规格用 `git submodule update --init docs/ref/ukadoc-spec`。
- 桌面构建需 CMake 3.18+、C++17 和匹配的 wxWidgets SDK。Linux 常规构建动态链接系统 wxGTK，正文用 PangoCairo；官方预编译包静态链接 wxGTK，`vendor/wxWidgets` 默认不检出，按 `docs/usage.md` 单独准备。Windows 使用 wxMSW 和 GDI。
- 测试常驻模式时用 `--profile` 指定独立绝对路径，例如 `zig-out/bin/yassp --profile "$PWD/zig-out/test-profile" --explorer`。运行 Ghost 会执行第三方代码，进程隔离不等于权限沙箱。

## Testing & QA

- Zig 测试通常紧邻实现，使用 `std.testing`。覆盖行为变更、边界和调用方可观察的结果。构建图未定义通用的 `-Dtest-filter`；涉及注入模块时不要假设单文件 `zig test` 可替代项目测试。
- 集成脚本使用 Python 3.9+。Linux 下用 `python3 tests/loop_smoke.py zig-out/bin/yassp` 验证事件回环，用 `python3 tests/balloon_smoke.py zig-out/bin/yassp --generated-only` 离线验证气球。宿主 ABI 测试先运行 `zig build host fixtures`。
- 示例按需用 `python3 tests/fetch_examples.py` 下载到 `zig-out/examples/`，不提交第三方包、辞书或存档。普通构建和单元测试无需示例。
- 只在一次性桌面设置 `YASSP_TEST_DISPLAY=1` 运行输入测试。透明穿透用 `tests/pointer_smoke.py` 验证后窗实际收到点击；XWayland 不代表原生 Wayland，Wine 或交叉编译不代表原生 Windows。
