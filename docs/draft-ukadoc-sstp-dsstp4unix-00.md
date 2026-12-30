```
Network Working Group                                    Ukadoc Project
Internet-Draft                                 Cronfox (YASSP Project)
Intended status: Informational
Expires: 5 May 2027                                    5 November 2026

                       Direct SSTP over Unix
                  draft-ukadoc-sstp-dsstp4unix-00
```

# Abstract

本草案定义了 Unix 系操作系统上的 Direct SSTP。它以每用户命名共享内存（SHM）作为 FMO 的
部分等效物（幽灵发现与寻址），以命名信号量（SEM）作为 FMO 用 Mutex 的部分等效物（SHM
读写互斥），以 Unix 域套接字（`AF_UNIX`、`SOCK_STREAM`）作为 `WM_COPYDATA` 的等效物
（承载 Socket SSTP 文本的轻量本地信道）。命名采用「可推导的每用户命名空间」（uid 后缀）以
规避 POSIX 全局命名冲突，并在 Linux 上允许抽象套接字命名空间。本文档还明确了 `HWnd` 头的
跨 OS 语义分裂，以及 POSIX 命名信号量缺乏弃权语义所带来的崩溃死锁风险。

# Status of This Memo

本文档是一份采用 Internet-Draft 写作风格的 **Ukadoc Project 草案**，**不是**提交给 IETF 的
Internet-Draft，也不出现在 IETF Datatracker 中。它是进行中的工作，可随时被更新、替换或
废止。除「进行中的工作」外，不应被引用。

本文档是传输层的替代，不是语义变化：SSTP 协议的请求/响应文本、头、状态码、keep-alive 等
**与 Socket SSTP [UKADOC-SSTP] 完全一致**。

# Copyright Notice

Copyright (c) 2026 Cronfox (YASSP Project)。按仓库现有 BSD 3-Clause License 授权（见
`LICENSE`）。本文档的实质设计基于 Ukadoc Project 的公开规格 [UKADOC-SSTP]、[UKADOC-DIRECT]、
[UKADOC-FMO] 与 ninix-kagari 的公开先例 [NINIX-UDS]。

# Table of Contents

```
   1.  Introduction
     1.1.  Motivation
     1.2.  Relationship to Existing Specifications
     1.3.  Scope
   2.  Terminology
   3.  Design Overview
   4.  Shared Memory FMO (SHM)
     4.1.  Object Name and Namespace
     4.2.  Layout
     4.3.  Records and Keys
     4.4.  Lifecycle and Stale Objects
   5.  Mutex (Named Semaphore)
     5.1.  Name
     5.2.  Lock Protocol
     5.3.  Crash Semantics
   6.  Transport: SSTP over AF_UNIX
     6.1.  Socket Type and Payload
     6.2.  Socket Naming
     6.3.  Addressing a Specific Ghost
     6.4.  Response Routing
     6.5.  Keep-Alive
     6.6.  SecurityLevel Derivation
   7.  DirectSSTP Send Procedure
   8.  SAORI over Direct SSTP
   9.  Security Considerations
   10.  IANA Considerations
   11.  Open Issues
   12.  References
```

## 1. Introduction

### 1.1. Motivation

Direct SSTP [UKADOC-DIRECT] 是 Socket SSTP 之外的传输层替代：它通过 `WM_COPYDATA` +
`SendMessage` 直接向目标幽灵的窗口投递 SSTP 请求，从而免去 TCP/IP 开销、按幽灵直接寻址、
轻量投递。其规范目前**仅 Windows 且仅 GUI**（要求双方至少各持一个窗口，控制台程序不可用），
ukadoc 明言「其他 OS 的实现尚未规定」。

本草案在 Unix 上填补这一空缺。Unix 没有 HWND 与窗口消息队列，但具备同构的原语：

* 共享内存（SHM）承担 FMO 的「发现 + 每幽灵寻址」职责。
* 命名信号量（SEM）承担 FMO 用 Mutex 的「读写互斥」职责。
* Unix 域套接字（`AF_UNIX`、`SOCK_STREAM`）承担 `WM_COPYDATA` 的「载荷投递」职责，
  其上的字节流直接复用既有 Socket SSTP 文本协议。

### 1.2. Relationship to Existing Specifications

本文档与既有规格的关系：

* 复刻 [UKADOC-DIRECT] 的**职责**（免 TCP/IP、直接指定幽灵、轻量本地投递），不改变其
  **语义**。
* 载荷、头、状态码、keep-alive 由 [UKADOC-SSTP] 定义，本文档仅替换地址族与寻址方式。
* SHM 布局与 [UKADOC-FMO] 的 FMO 格式字节级对齐，以最大化既有解析代码复用。
* 信号量命名规则与 [UKADOC-FMO-MUTEX]（FMO 名 + `"FMO"`）同构。

### 1.3. Scope

本文档规定：

* SHM 对象的命名、布局、键值与生命周期。
* 命名信号量的命名与获取/释放协议。
* UDS 信道的命名（文件系统路径与 Linux 抽象命名空间）、寻址（每幽灵）、响应路由与
  keep-alive。
* `HWnd` / `ReceiverGhostHWnd` / `ReceiverGhostName` 头在 Unix 上的语义。
* SecurityLevel 的推导与访问控制。

本文档**不**重新规定 SSTP 请求/响应文本、方法（NOTIFY/SEND/COMMUNICATE/EXECUTE/GIVE）、
状态码或 SakuraScript 语义——这些由 [UKADOC-SSTP] 定义，本文档仅引用。

## 2. Terminology

本文档中的关键词 **MUST**、**MUST NOT**、**REQUIRED**、**SHALL**、**SHALL NOT**、
**SHOULD**、**SHOULD NOT**、**RECOMMENDED**、**MAY**、**OPTIONAL** 按
[RFC 2119][RFC2119] 解释。

* **baseware**：幽灵生命周期与 SHM/UDS 端点的所有者（对应 Windows 上持有 FMO/Mutex 的
  基础应用）。
* **ghost（幽灵）**：运行中的一个 SakuraScript 幽灵实例，`\0`/`\1` 成对计为一组。
* **SHM FMO**：本草案定义的、作为 FMO 部分等效物的 POSIX 共享内存对象。
* **UDS 地址（sockpath）**：一个 `AF_UNIX` 监听地址，以文件系统路径或 Linux 抽象命名空间
  名表示（见 [第 6.2 节](#62-socket-naming)）。
* **${uid}**：`getuid()` 返回的十进制用户 ID。用于构成每用户命名空间后缀。

## 3. Design Overview

下表给出 Windows 既有规格与本草案的对应关系：

| 层 | Windows（ukadoc 既有规格） | Unix（本草案） |
|---|---|---|
| 发现/寻址 | FMO（`CreateFileMapping`，名 `Sakura` / `SakuraUnicode`） | POSIX SHM（`shm_open` + `mmap`），名 `Sakura_${uid}` |
| 读写互斥 | Mutex（`CreateMutex`，名 `SakuraFMO`） | POSIX 命名信号量（`sem_open`），名 `SakuraFMO_${uid}` |
| 载荷投递 | `WM_COPYDATA` + `SendMessage`（`dwData = 9801`） | `AF_UNIX` 上的 `SOCK_STREAM`，载荷为 Socket SSTP 文本 |
| 每幽灵寻址 | FMO 的 `hwnd` 键 = 目标窗口句柄 | SHM 的 `sockpath` 键 = 目标 UDS 地址 |
| 响应返回 | `SendMessage`（`wParam`/`HWnd` 头） | 同一 UDS 连接上返回 |

两个关键设计选择贯穿全文：

1. **命名每用户化**：POSIX 命名 SHM/信号量的命名空间是主机全局的，故以 `${uid}` 后缀隔离；
   套接字文件放入每用户运行时目录（`0700`）。
2. **「部分等效」的边界**：SHM 与信号量只承担 FMO/Mutex 的**发现、寻址、互斥**职责；
   崩溃语义（信号量弃权缺失）与生命周期（SHM 不随进程退出回收）是其与 Windows 的真正分歧点，
   在 [第 4.4 节](#44-lifecycle-and-stale-objects) 与 [第 5.3 节](#53-crash-semantics) 单独
   处理。

## 4. Shared Memory FMO (SHM)

### 4.1. Object Name and Namespace

baseware MUST 在启动时创建一个每用户命名共享内存对象作为 FMO：

```
名称： Sakura_${uid}
```

* `${uid}` 为 `getuid()` 的十进制表示，用于规避 POSIX 命名 SHM 的**主机全局**命名空间
  （`shm_open` 的名称在 `/dev/shm/` 下对所有用户可见）冲突。
* **MUST NOT** 使用裸名 `Sakura`——那会与 Windows 对象命名冲突并造成跨用户泄漏。
* 实现 **MAY** 额外以 `${username}` 作为可读别名（仅用于调试/排查），但 **MUST NOT** 依赖它
  做发现；发现 MUST 仅依据规范名 `Sakura_${uid}`。
* Unix 上不存在 Shift-JIS 的 `Sakura` 与 UTF-8 的 `SakuraUnicode` 之分：Unix FMO 一律
  UTF-8，仅需一个对象。

创建方式（POSIX）：

```
fd = shm_open("Sakura_${uid}", O_RDWR|O_CREAT, 0600)
ftruncate(fd, 0x10000)                 # 固定 64 KiB
addr = mmap(NULL, 0x10000, PROT_READ|PROT_WRITE, MAP_SHARED, fd, 0)
```

SHM 对象权限 MUST 为 `0600`（仅属主读写）。见 [第 9 节](#9-security-considerations)。

### 4.2. Layout

布局与 Windows FMO 结构对齐，以最大化既有解析代码的复用：

| 偏移 | 内容 |
|---|---|
| 字节 0..3 | 分配大小，小端序 `uint32`，固定 `0x00010000`（64 KiB） |
| 字节 4.. | 记录序列，每条：`<32 字节 ID> . <键> \x01 <值> \r\n` |
| 末尾 | 字节 `0x00`（C 字符串终止） |

* `\x01` 为字节值 1，`\r\n` 为 CR+LF。**与 Windows FMO 的字节级分隔符一致**（而非
  `\t`/`\n`），以避免路径中出现制表符/换行时的歧义。
* 数据本体最大可用 65531 字节（65536 − 4 − 1），与 Windows 一致。
* 值 MUST NOT 包含 `\x01`、`\r`、`\n`；写入方 SHOULD 拒绝或替换此类值。

### 4.3. Records and Keys

**32 字节 ID**：每幽灵一个，在 SHM 内 MUST 唯一、幽灵存续期内 MUST 稳定。RECOMMEND 以
128 位随机数（32 位小写十六进制）在注册时生成；实现 MAY 用其他唯一来源（如
`${boot_id}:${pid}:${启动时间}` 的哈希），但 MUST 保证 32 字节固定宽、值内无 `\x01`/CR/LF。

每个幽灵至少一条记录，以 `ID.` 前缀区分。键值定义：

| 键 | 必需性 | 语义 |
|---|---|---|
| `sockpath` | **REQUIRED** | 本幽灵的 UDS 地址（见 [第 6.2 节](#62-socket-naming)）。对应 Windows `hwnd` 键的寻址职责 |
| `pid` | RECOMMENDED | 拥有本幽灵的进程 ID，十进制。用于活性判定与陈旧条目回收 |
| `name` | RECOMMENDED | `descript.txt` 的 `sakura.name`。用于 `ReceiverGhostName` 解析 |
| `path` | OPTIONAL | baseware 根目录绝对路径 |
| `keroname` | OPTIONAL | `descript.txt` 的 `kero.name` |
| `sakura.surface` / `kero.surface` | OPTIONAL | 当前 `\0`/`\1` 显示面 ID |
| `ghostpath` / `fullname` | OPTIONAL | 幽灵完整路径 / `descript.txt` 的 `name` 条目 |
| `modulestate` | OPTIONAL | 加载模块状态（与 Windows 同义） |

* **MUST NOT** 出现 `hwnd`、`kerohwnd`、`hwndlist` 键（无窗口句柄的 Unix 无对应语义）；
  读者 MUST 忽略这些键（若由 Windows 文档误传）。
* 只有 `sockpath` 是寻址必需项；其余键服务于发现与监控类消费者，缺省时不影响 DirectSSTP。

### 4.4. Lifecycle and Stale Objects

POSIX 命名 SHM 与 Windows FMO 的关键差异：**它持久于进程**，`shm_open` 创建后直到
`shm_unlink` 或重启才释放，进程退出不会自动清理。

* baseware 在**成为唯一实例**时 MUST 创建 SHM（以 `O_CREAT|O_EXCL` 判定），并在正常退出时
  SHOULD `shm_unlink`；崩溃时由下一次启动通过陈旧判定回收（见下）。
* 读者 MUST NOT 假定 SHM 始终反映「活」幽灵：`pid` 键供活性判定，`kill(pid, 0)`（存在性
  探测）RECOMMENDED 用于判定陈旧条目。

## 5. Mutex (Named Semaphore)

### 5.1. Name

FMO 本身无互斥，SHM 读写冲突由独立命名信号量保护。命名规则与 Windows 同构（FMO 名 +
`"FMO"`）：

```
名称： SakuraFMO_${uid}
```

```
sem = sem_open("SakuraFMO_${uid}", O_CREAT, 0600, 1)   # 初值 1
```

### 5.2. Lock Protocol

* 对 SHM 的任何读或写，MUST 先获取信号量（`sem_wait` 或等价等待），完成后 MUST `sem_post`
  释放。
* **MUST** 使用有界等待（`sem_timedwait` / `sem_trywait` 轮询），**MUST NOT** 无限期
  `sem_wait`（原因见 [第 5.3 节](#53-crash-semantics)）。
* 与 Windows 一致：信号量获取失败 SHOULD NOT 视为错误（旧实现可能不创建它），但此时读者
  SHOULD 容忍可能读到的不完整 SHM。

### 5.3. Crash Semantics

**这是本草案与 Windows 语义真正分歧的危险点。** Windows 命名 Mutex 有**弃权语义**（持有者
崩溃 → 后续 `WaitForSingleObject` 返回 `WAIT_ABANDONED`）；POSIX 命名信号量**没有**：持有者
（已 `sem_wait` 尚未 `sem_post`）崩溃后，计数永久为 0，所有后续等待者无限阻塞。

因此：

* 写者 MUST 采用有界等待，避免自身因陈旧信号量永久挂起。
* 恢复策略 **RECOMMENDED**：等待超时后，若 SHM 中所有 `pid` 均判定为死，则
  `sem_unlink("SakuraFMO_${uid}")` 后重建。**注意：此恢复自身有竞态**（另一进程可能正持有
  同一信号量），成文时必须与 [第 11 节](#11-open-issues) 第 2 项一并裁决。
* 更稳健的替代：实现 MAY 改用 `flock()` 锁文件（进程死亡时内核自动释放，最贴近 Windows
  弃权语义）；或 SHM 内 robust pthread mutex（`EOWNERDEAD` 处理）。此二者与命名信号量的
  取舍见 [第 11 节](#11-open-issues)。

## 6. Transport: SSTP over AF_UNIX

### 6.1. Socket Type and Payload

Direct SSTP over Unix 使用：

```
socket(AF_UNIX, SOCK_STREAM, 0)
```

`SOCK_STREAM` 的可靠、全双工、面向连接的字节流，恰好承载 Socket SSTP 的文本协议（它本就为
流设计）。**载荷、头、状态码、keep-alive 与 Socket SSTP [UKADOC-SSTP] 完全一致**；本文档仅
替换地址族与寻址方式。

`WM_COPYDATA` 的 `dwData = 9801` 魔数在 UDS 上无对应物，MUST NOT 传递。

### 6.2. Socket Naming

幽灵的 UDS 端点地址需满足：每用户唯一、可推导、可清理。两种表示：

**文件系统路径（可移植，REQUIRED）**：首选每用户运行时目录，socket 文件按幽灵 ID 命名：

```
${XDG_RUNTIME_DIR}/sakura/<ghost-id>.sock
```

* `${XDG_RUNTIME_DIR}` 未设时，回退到 `${TMPDIR}/sakura_${uid}/`（目录 MUST 以 `0700`
  创建）。
* socket 文件路径 MUST NOT 含 `\x01`、`\r`、`\n`（保证 SHM 记录可表示）。

**Linux 抽象命名空间（OPTIONAL，仅 Linux）**：名直接放入 `sun_path`（首字节 `\0`），无文件
系统条目、引用归零即自动释放：

```
@sakura_${uid}_<ghost-id>
```

* 文本表示沿用 Linux 惯例：以 `@`（0x40）替代首字节 NUL。例如 `sockpath` 值为
  `@sakura_1000_3f2a9c…` 表示抽象名。
* 抽象命名空间不可移植（macOS/BSD 无此特性）；实现 MUST 支持文件系统路径，MAY 额外暴露
  抽象地址。

SHM 的 `sockpath` 键 MUST 至少给出一个可连接地址。实现 MAY 通过额外的 OPTIONAL 键（如
`sockpath.abstract`）暴露第二地址，但规范发现 MUST 仅依据 `sockpath`。

### 6.3. Addressing a Specific Ghost

Windows DirectSSTP 用窗口句柄寻址；Unix 用 UDS 地址寻址。三个头的语义在 Unix 上如下：

* **`ReceiverGhostHWnd`**（Socket SSTP 限定）：值 = 目标幽灵的 **UDS 地址**（文件系统路径
  或 `@abstract`）。baseware 据其路由；不可达时 MUST 返回 `404 Not Found`。
* **`ReceiverGhostName`**：值 = 目标幽灵的 `\0` 名。baseware MUST 通过 SHM 的 `name` 键
  解析出对应 `sockpath`；无匹配时 MUST 返回 `404 Not Found`。
* **`HWnd`**：Windows 上表示「响应应返回的窗口句柄」（DirectSSTP 的响应信道）。**Unix 上
  响应在同一连接返回，故 `HWnd` 无响应路由职责**。发送方 SHOULD NOT 依赖 `HWnd`；接收方
  MAY 容忍 `HWnd` 携带 UDS 地址作为兼容别名（ninix 先例 [NINIX-UDS]），但规范寻址 MUST 以
  `ReceiverGhostHWnd` / `ReceiverGhostName` 为准。

> **成文时头号必钉事项**：`HWnd` 头在 Windows（响应窗口句柄）与 Unix（可选目标地址别名）
> 之间的语义分裂 MUST 与 ukadoc 上游确认后再定稿（见 [第 11 节](#11-open-issues) 第 1 项）。

### 6.4. Response Routing

与 Windows DirectSSTP 需要 `SendMessage` 回程不同，UDS 是全双工流：**响应 MUST 在同一连接
上返回**（与 Socket SSTP 相同）。连接即请求-响应会话；无 `HWnd` 头也可正确回程。

### 6.5. Keep-Alive

Socket SSTP 的 keep-alive（`Connection: keep-alive` / `Keep-Alive: timeout=`，见
[UKADOC-KEEPALIVE]）MUST 在 UDS 流上按同义处理。

> 注：Windows DirectSSTP 无连接概念、不支持 keep-alive；Unix 实现因走流式信道，**MAY**
> 支持 keep-alive。这是相对 Windows 的一项增量，实现 SHOULD 明确声明是否支持。

### 6.6. SecurityLevel Derivation

UDS 连接天然本地，MUST 将来自 UDS 的请求视为 `SecurityLevel: local`（与 ukadoc 对
DirectSSTP/`127.0.0.1` 的规定一致）。访问控制见 [第 9 节](#9-security-considerations)。

## 7. DirectSSTP Send Procedure

发送方按下列顺序投递一条 DirectSSTP 请求：

1. **解析目标**：若带 `ReceiverGhostName`，打开 SHM（先获取信号量）→ 找到 `name` 匹配的
   `sockpath` → 释放信号量；若带 `ReceiverGhostHWnd`，直接取其 UDS 地址；两者皆无时按常规
   Socket SSTP 处理。
2. **连接**：`connect()` 到目标 `sockpath`。
3. **发送**：写入 Socket SSTP 请求文本（CR+LF，空行终止），与 TCP 9801 上的文本一致。
4. **接收**：读取响应文本，按 Socket SSTP 规则解析（空行/`Content-Length` 判定结束）。
5. **关闭**：`close()`；若协商了 keep-alive 则维持连接复用。

示例：向幽灵 Emily 发 NOTIFY。

请求：

```
NOTIFY SSTP/1.0
Charset: UTF-8
Sender: Media Player
ReceiverGhostName: Emily
Event: OnMusicPlay
Reference0: 自由の翼
```

baseware 在 SHM 中解析 `name=Emily` 的 `sockpath`（如
`/run/user/1000/sakura/3f2a9c….sock`），连接后写入上述文本。响应：

```
SSTP/1.4 204 No Content
Charset: UTF-8
```

在同一连接返回。

## 8. SAORI over Direct SSTP

与 Windows 一致：`SAORI/1.0` 请求可经 DirectSSTP 投递（见 [UKADOC-SAORI-DIRECT]）。Unix
上即把 SAORI/1.0 请求文本经目标幽灵的 UDS 连接发送；仅 DirectSSTP（UDS）信道受理，经
Socket SSTP 的 TCP 入口发送 SAORI 请求 MUST 返回 `400 Bad Request` +
`ErrorDescription: direct sstp only`（与 Windows 语义一致）。

## 9. Security Considerations

* **本地性**：UDS 请求 MUST 视为 `SecurityLevel: local`。不存在远程模型。
* **每用户隔离**：SHM 名 `Sakura_${uid}`、信号量名 `SakuraFMO_${uid}`、socket 目录 `0700`、
  对象权限 `0600` 共同保证跨用户隔离。实现 SHOULD 用 `SO_PEERCRED`（Linux）/
  `getpeereid`（BSD/macOS）校验对端 `uid == getuid()`，拒绝跨用户连接。
* **无加密**：传输为严格本地、同用户，不提供加密或认证。若未来需要，属「TLS-over-UDS」
  的独立演进，不属本草案。
* **陈旧对象泄漏**：崩溃可能遗留 SHM/信号量/socket 文件（见 [第 4.4 节](#44-lifecycle-and-stale-objects)、
  [第 5.3 节](#53-crash-semantics)）。实现 MUST 在下次启动时做陈旧回收，避免 `/dev/shm`、
  运行时目录无限增长。
* **`pid` 复用误判**：以 `pid` 判死存在「pid 被系统回收复用」的误判活风险（与 Windows 侧
  HWND 复用同级别）。成文时 SHOULD 加进程启动时间戳（见 [第 11 节](#11-open-issues)）。

## 10. IANA Considerations

本草案引入的命名均**非全局注册**、且带 `${uid}` 每用户后缀，无需向 IANA 申请端口号
（`AF_UNIX` 无端口；Socket SSTP 的 9801/9821 端口登记不属本草案）。如需社区统一，建议由
Ukadoc Project 在 `spec/sstp/` 与 `spec/fmo-mutex/` 增加 Unix 注记页，登记以下命名约定：

* SHM：`Sakura_${uid}`
* 信号量：`SakuraFMO_${uid}`
* socket 目录：`${XDG_RUNTIME_DIR}/sakura/`（回退 `${TMPDIR}/sakura_${uid}/`）
* Linux 抽象名前缀：`sakura_${uid}_`

## 11. Open Issues

以下未决项 MUST 在定稿前与 ukadoc 上游协调：

1. **`HWnd` 头跨 OS 语义分裂**：Windows 上 `HWnd` = 响应窗口句柄，Unix 上无此职责（响应走
   同一连接）。是否让 `HWnd` 在 Unix 上携带目标 UDS 地址（ninix 先例 [NINIX-UDS]），还是仅用
   `ReceiverGhostHWnd`/`ReceiverGhostName`，需与 ukadoc 确认后写死。
2. **命名信号量的崩溃死锁**：POSIX 命名信号量无弃权语义，持有者崩溃后计数永为 0。候选：
   (a) `flock()` 锁文件（推荐，最贴近 Windows `WAIT_ABANDONED`）；(b) SHM 内 robust
   pthread mutex（`EOWNERDEAD`）；(c) 保留命名信号量 + 有界等待 + 全死条目重建（有竞态）。
   本草案按设计以 SEM 为主，但此项 MUST 有正式裁决。
3. **分隔符对齐**：本草案采用 `\x01`/CRLF（与 Windows FMO 字节级一致）；是否保留需确认
   sock 路径 MUST NOT 含控制字节的约束。
4. **`pid` 复用**：建议加进程启动时间戳以消除误判活。
5. **抽象 vs 文件系统命名空间**：Linux 抽象命名空间不可移植；是否作为 OPTIONAL 附加地址
   写入 SHM 需确认。
6. **是否保留 Windows FMO 的 4 字节大小头 + 64 KiB 固定大小**：本草案为结构复用而保留，
   亦可简化为纯记录流（`fstat` 取大小）。
7. **陈旧对象回收协议**：SHM/信号量在崩溃后的精确回收时序未定（与第 2 项耦合）。

## 12. References

### 12.1. Normative References

* **[RFC2119]** Bradner, S., "Key words for use in RFCs to Indicate Requirement Levels",
  BCP 14, RFC 2119, March 1997, <https://www.rfc-editor.org/rfc/rfc2119>.
* **[UKADOC-SSTP]** Ukadoc Project, "SSTP 概要",
  <https://ukatech.shillest.net/ukadoc-spec/spec/sstp/sstp.md>（本地副本
  `reference/ukadoc/spec/sstp/sstp.md`）。
* **[UKADOC-DIRECT]** Ukadoc Project, "Direct SSTP",
  <https://ukatech.shillest.net/ukadoc-spec/spec/sstp/direct.md>。
* **[UKADOC-FMO]** Ukadoc Project, "FMO (File Mapping Object)",
  <https://ukatech.shillest.net/ukadoc-spec/spec/fmo-mutex/fmo.md>。
* **[UKADOC-FMO-MUTEX]** Ukadoc Project, "FMO 用 Mutex",
  <https://ukatech.shillest.net/ukadoc-spec/spec/fmo-mutex/fmo-mutex.md>。
* **[UKADOC-KEEPALIVE]** Ukadoc Project, "keep-alive",
  <https://ukatech.shillest.net/ukadoc-spec/spec/sstp/keepalive.md>。
* **[UKADOC-SAORI-DIRECT]** Ukadoc Project, "SAORI over DirectSSTP",
  <https://ukatech.shillest.net/ukadoc-spec/spec/saori-ex/directsstp.md>。

### 12.2. Informative References

* **[NINIX-UDS]** ninix-kagari 维护者，「Socket SSTP on UDS + SHM FMO」实现先例；归类要点见
  本仓库 `docs/design-review.md` 的 transport-socket 附录。代码现状核实自
  `lib/ninix/sstp.rb`、`lib/ninix_main.rb`、`ninix-fmo` C 扩展，成文前需以该实现为准复核。
