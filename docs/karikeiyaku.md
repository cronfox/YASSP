# Karikeiyaku（仮契約）：给 Ghost 的启动问候打补丁

Karikeiyaku 让 Linux 上通过 Wine 加载的 SHIORI 在启动时读到临时修正的辞书。这个例子把 `Demo.Greeting` 的返回值从 `Hello from the dictionary.` 改为 `Hello from Karikeiyaku!`。禁用补丁后，原来的问候会再次出现。你不需要修改已安装的 Ghost，也不需要 Taromati2。

以下命令请在**同一个 Bash 终端**按顺序执行。前两步只需要 GNU `diff`、`patch` 和常见的 Linux 命令行工具。运行 YASSP 本身不需要安装 `diff` 或 `patch`。

## 1. 只取要改的函数

```bash
work=$(mktemp -d /tmp/karikeiyaku.XXXXXXXX)
printf 'Demo directory: %s\n' "$work"
printf '%s' "Demo.Greeting{
    'Hello from the dictionary.'
}" > "$work/before.dic"

sed 's/Hello from the dictionary\./Hello from Karikeiyaku!/' \
    "$work/before.dic" > "$work/after.dic"
```

`before.dic` 只有一个函数。计算指纹时，从 `Demo.Greeting{` 的第一个字节开始，到独占一行的 `}` 为止，**不包含最后的换行**。这里用 `printf '%s'` 保证这一点。实际取段时去掉 BOM，把 CRLF 转为 LF，不要顺手整理缩进或空格。

## 2. 生成 unified diff 和英文索引

```bash
LC_ALL=C diff -u --label Demo.Greeting --label Demo.Greeting \
    "$work/before.dic" "$work/after.dic" > "$work/greeting.diff" || test "$?" -eq 1

hash=$(sha256sum "$work/before.dic" | cut -d ' ' -f 1)
printf 'Greeting Demo\t\tDemo.Greeting\t%s\tgreeting.diff\tChange the greeting at startup.\n' \
    "$hash" > "$work/karikeiyaku.txt"

patch --batch --fuzz=0 -s -o "$work/check.dic" "$work/before.dic" "$work/greeting.diff"
cmp "$work/check.dic" "$work/after.dic"
```

`diff` 返回 1 表示发现差异。`cmp` 不输出内容且退出码为 0，表示补丁准确生成了预期文本。GNU diff 写入的 `\ No newline at end of file` 是正常标记，不要删。

索引是 UTF-8 文本，每行一个函数，各列之间用一个 **Tab**。示例中连续两个 `\t` 留出了空的 UUID 栏。

| 列 | 示例 | 用途 |
| --- | --- | --- |
| Ghost name | `Greeting Demo` | 精确匹配 `descript.txt` 的 `name`，不是目录名或 `sakura.name` |
| Package UUIDs | 留空 | 本例没有独立包 UUID。真实包有 UUID 时须列出允许的值，多个用逗号分隔；空栏不是通配符 |
| Function | `Demo.Greeting` | 不带左花括号 |
| SHA-256 | 上一步的 `$hash` | 64 位小写十六进制，来自原函数而非整个文件 |
| Patch file | `greeting.diff` | 和索引在同一目录的普通文件，只写文件名 |
| Why this is needed | `Change the greeting at startup.` | 可选的英文说明。整行注释用 `//` 开头 |

## 3. 创建一次性 YAYA Ghost

准备一个带 `yassp-wrapper-i386.exe` 和 `data/` 的 Linux 版 YASSP、支持 32 位程序的 Wine，以及可信的 [YAYA 32 位 Windows DLL](https://github.com/YAYA-shiori/yaya-shiori/releases/tag/Tc574-11)。本例默认当前目录有 `yassp` 和 `yaya.dll`；也可提前设置 `YASSP_BIN`、`YAYA_DLL` 指向它们。源码用户可先运行 `zig build wine`，然后设置 `YASSP_BIN="$PWD/zig-out/bin/yassp"`。

只运行可信的 DLL 和补丁。Wine 前缀不是安全沙箱。下面使用临时前缀和独立的 YASSP 数据目录，不读写日常使用的 Ghost 存档。

```bash
YASSP_BIN=${YASSP_BIN:-"$PWD/yassp"}
YAYA_DLL=${YAYA_DLL:-"$PWD/yaya.dll"}
ghost="$work/demo"
master="$ghost/ghost/master"
mkdir -p "$master/dic" "$ghost/shell/master" "$work/prefix"
cp "$YAYA_DLL" "$master/yaya.dll"

cat > "$master/descript.txt" <<'TXT'
charset,UTF-8
type,ghost
name,Greeting Demo
sakura.name,Alice
kero.name,Bob
shiori,yaya.dll
TXT

cat > "$master/yaya.txt" <<'TXT'
charset, UTF-8
save.auto, off
iolog, off
dic, dic/demo.dic
TXT

# The boot command also loads surface 0. This is a 2 x 2 test image.
base64 -d > "$ghost/shell/master/surface0.png" <<'PNG'
iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEklEQVR4nGNgYGBoaGgAYwYGABUOAwEnK0DeAAAAAElFTkSuQmCC
PNG

cp "$work/before.dic" "$master/dic/demo.dic"
cat >> "$master/dic/demo.dic" <<'DIC'

request
{
    _nl = CHR(13, 10)
    _headers = _nl + 'Charset: UTF-8' + _nl
    if 'ID: OnBoot' _in_ _argv[0] {
        'SHIORI/3.0 200 OK' + _headers + 'Value: \0' + Demo.Greeting + '\e' + _nl + _nl
    }
    else {
        'SHIORI/3.0 204 No Content' + _headers + _nl
    }
}
DIC
sha256sum "$master/dic/demo.dic" > "$work/original.sha256"
WINEPREFIX="$work/prefix" wineboot -i
```

`request` 是这个演示用的最小 SHIORI 入口，不是补丁的一部分。这里记录**整份辞书**的校验值，稍后用它确认原文件没有被改写。

## 4. 对照启用和禁用的结果

```bash
boot_demo() {
    WINEPREFIX="$work/prefix" YASSP_HOME="$work/profile" \
    YASSP_KARIKEIYAKU_FILE="$work/karikeiyaku.txt" \
    YASSP_DISABLE_KARIKEIYAKU="$1" "$YASSP_BIN" boot "$ghost"
}
boot_demo 1
boot_demo 0
boot_demo 1
sha256sum -c "$work/original.sha256"
```

看三次 SHIORI 回复中的 `Value` 行：

```text
Value: \0Hello from the dictionary.\e
Value: \0Hello from Karikeiyaku!\e
Value: \0Hello from the dictionary.\e
```

第二次还会在标准错误中看到 `Karikeiyaku: Demo.Greeting`。最后的校验应为 `OK`。确认不再需要测试环境后，可移除第一步打印的临时目录。

## 用到自己的 Ghost 上

- `YASSP_KARIKEIYAKU_FILE` 接受索引的**绝对路径**，替换而非追加默认索引。若要保留现有修正，先复制可执行文件旁的 `data/karikeiyaku.txt` 和它引用的 `.diff`。取消该变量即可恢复默认索引。每次修改后重新启动 Ghost，无需重编译。
- 大函数可以在同一份 `diff -u` 中改多处。改多个函数时，每个函数各写一行索引、一份差异文件，即使它们位于同一份辞书。行号相对于函数，不是整个 `.dic`。同一 Ghost 的任一目标缺失、重复、指纹不符或上下文不符，整组都不应用。
- 只在 `ghost/master/dic/` 下查找普通 `.dic` 文件。没有命中时，先检查是否确实通过 Wine 加载了 DLL、函数名和 `{` 是否在同一行、指纹是否包含多余换行，以及是否设置了禁用开关。详见[匹配条件与限制](usage.md#karikeiyakuwine-下的-ghost-兼容补丁)。
- 发布差异文件前检查分发许可。`diff -u` 通常包含原文；纯新增修正可以用 `diff -U0` 去掉上下文，但删除和替换仍会带上旧行。
