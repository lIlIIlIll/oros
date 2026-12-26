# oros.fs 设计规范

> `P1-11` 的公开契约、与 `std.fs` 的边界以及后端选择。现有实现见 [`oros.fs`](../../src/core/src/fs/fs.cj)；本页约束实现，具体版本与平台的资格见 [SUPPORT](../../SUPPORT.md)。

## 1. 为什么这个包不能重新包装 std.fs

目标 SDK 已提供 `std.fs`：

| 已有公开入口 | 覆盖内容 |
| --- | --- |
| `std.fs.File` | `read`／`write`／`seek`／`length`／`close`／`info`／`isClosed` |
| `std.fs.Directory` | `create`／`remove`／`walk`／`exists`／目录项枚举 |
| `std.fs.Path` | 拼写、`join`、`parent`、`normalize`、`canonicalize` |
| `std.fs.FileInfo` | `length`／`mode`／`isDirectory`／`isSymbolicLink`／时间戳 |
| `std.fs.createTemp` | 临时文件与临时目录 |
| `std.fs.OpenMode` | `Read`／`Write`／`ReadWrite`／`Append` 及组合 |

按 [D-001](../../DECISIONS.md#d-001复用官方工具链从公开接入面扩展)，不能再用自有类型包裹这些公开类型，也不能保留同名第二套。`oros.fs` 若只是把它们逐方法转发一遍，就同时违反“不复用同名标准类型”和“不为纯值路径临时发明新包”。

因此 `oros.fs` 的存在理由只有一个：**把 `oros.io` 的精确进度、异步／直接双前端、作用域取消与退役语义，接到真实文件系统资源上**，并让后端可显式选择。这是 `std.fs.File` 不提供的能力组合——它是同步、粗粒度、且不参与 Oros 的停止仲裁和额度记账。

## 2. 职责与依赖

依赖边按[基础依赖图](design.md#2-基础依赖图)：`fs → path`、`fs → io`、`fs → bytes`（D-044 发布输入）。后端由调用方显式装配，`oros.fs` 不反向拉入任何 provider。

```mermaid
flowchart LR
    fs["oros.fs"]
    io["oros.io"]
    path["oros.path"]
    provider["oros_linux（或其他已获资格 provider）"]
    std["std.fs（目录、真路径、FileInfo）"]
    fs --> io
    fs --> path
    fs --> bytes["oros.bytes"]
    fs -.->|调用方显式装配| provider
    fs -->|只读复用| std
```

箭头语义：实线是编译期依赖，虚线是调用方在装配点提供的实现。

## 3. 能力分层

`oros.fs` 提供 `oros.io` 能力的文件系统实现及 D-044 两个独立的整文件操作，不新造流原语。

| 层 | 归属 | 本包是否提供 |
| --- | --- | --- |
| 字节传输、定位、查询、关闭 | `oros.io` 的 `Reader`／`Writer`／`Seekable`／`Sized`／`ReaderAt`／`WriterAt` | 提供实现，不重声明接口 |
| Async／Direct 双前端、`Operation`、停止与退役 | `oros.io` 的 `ProviderEngine`／`FileViews` | 通过 `ProviderEngine.bindFile` 装配获得，不重实现 |
| 目录创建与枚举、`FileInfo`、真路径、临时资源 | `std.fs` | **不提供**，直接使用 std |
| 路径词法 | `oros.path` | 不提供，已由 `P1-01` 交付 |
| watch／mmap／文件锁 | 无 | 不提供，按后端声明（见 §7） |

这条分层意味着：`oros.fs` 的公开面很小。它**不是** `std.fs` 的替代品，调用方仍会用 `std.fs.Directory` 建目录、用 `std.fs.Path.canonicalize` 求真路径。

## 4. 公开契约

### 4.1 打开入口

```cangjie
package oros.fs

/*
 * A qualified backend supplies the open primitive and declares what it can
 * actually do; everything above them is provider-neutral.
 */
public interface FileBackend {
    /* The modes this backend honours. The library refuses the rest before open. */
    prop supportedModes: Array<OpenMode>
    /*
     * Opens one resource. Called only with a mode reported by supportedModes,
     * so a backend never has to implement a refusal itself.
     */
    func open(path: Path, mode: OpenMode): FileResource
}

public enum OpenMode {
    | ReadOnly
    | ReadWrite
    | Create
    | CreateNew
    | Append
    | Truncate
}

/* The result of one open: the views, plus the spelling the caller asked for. */
public struct FileResource {
    public let views: FileViews
    public let path: Path
}
```

`FileResource` 不另设 `close()`。关闭只有一条路径：`views.async.close()` 或 `views.direct.close()`，两者落到同一个 `terminal` 调用，重复关闭已是空操作。加第三个入口会让“谁负责释放”出现两个答案。

约束：

1. **`OpenMode` 不与 `std.fs.OpenMode` 混用，也不互相转换**。两者语义不同：std 的组合决定 `open(2)` 标志位，本包的模式还决定初始位置与截断时机。转换若需要，由后端在 `attach` 之前显式完成，不做隐式映射。
2. `open` 的失败发生在 `bindFile` 提交之前，必须抛 `IOException` 且**不占用任何额度**（[Provider §12](provider.md#12-合规检查表) “接纳失败无副作用”）。
3. 关闭只经 `FileViews`。`FileResource` 不复制释放能力；已 `Closed` 之后的新 close 是空操作，旧操作结果仍稳定（[D-007](../../DECISIONS.md#d-007关闭的停止条件只约束排空释放必须完成)）。

### 4.2 失败与进度

`oros.fs` 不定义新的错误类型。参数或模式校验可抛 `IllegalArgumentException`；后端的 I/O 失败沿用 `oros.io.IOException`，`kind`、`transferred`、`nativeStatus` 逐字沿用 provider 的结算结果（[D-004](../../DECISIONS.md#d-004从后端取得精确失败量不在包装层推算)）。本包不得：

- 把 provider 的真实 `transferred` 改写为 0 或请求长度；
- 把 `Busy` 改报为其他种类；
- 在 `close` 排空失败时丢弃已有进度。

### 4.3 不做隐式排队

`OpenMode.Append` 不等于“缓冲后追加”；它只决定打开时的初始位置与写方向。所有排队、背压和额度都由 `ProviderEngine` 决定，本包不设自己的队列（[包边界](packages.md#1-生产包职责与阶段)）。

## 5. 后端选择

```cangjie
/* The selection point: no provider is loaded by importing this package. */
public func openWith(backend: Option<FileBackend>, path: Path, mode: OpenMode): FileResource
```

规则：

1. 纯库消费（只 `import oros.fs`）**不启动线程、不加载 native**。[`scripts/validate_packaging.sh`](../../scripts/validate_packaging.sh) 单独构建 [`examples/fs`](../../examples/fs/src/main.cj) 并检查最终链接，无须安装 native 归档。
2. 已获资格的后端只有一个：`oros_linux` 的叶子文件 provider，按限定 Linux x86_64 组合验收（[release-ledger §1](release-ledger.md#1-可声明的范围)）。
3. 后端缺失（`None`）时抛 `IOException(IOErrorKind.Other)` 并在消息里指明缺失的是后端而非文件，避免把“没有 provider”伪装成“文件不存在”。参数取 `Option<FileBackend>` 而不是让调用方自己判空，是因为“缺失”必须是一个可断言的公开结果，不能靠调用方约定。

模式检查由**库**执行，不由后端自觉：`openWith` 在调用 `open` 之前比对 `supportedModes`，不在其中的模式抛 `IllegalArgumentException`。这条顺序是可断言的——`FS-OPEN` 的拒绝半边要求"打开前拒绝"，若把检查留给后端，库就无法证明拒绝发生在 `open` 之前，也就无法证明没有发生部分副作用。

### 5.1 已获资格后端当前只覆盖一种模式

`oros_linux` 的叶子文件 provider 只用 `open(path, O_RDWR | O_CLOEXEC)` 打开**已存在的**文件，不创建、不截断、不区分只读。这与 `OpenMode` 的六种值不对应。

因此该后端声明 `supportedModes = [OpenMode.ReadWrite]`，其余五种由 `openWith` 在打开前拒绝。不静默降级成读写打开：例如把 `CreateNew` 替换为 `ReadWrite` 会让调用方误以为独占了新文件，实际却可能写入已有文件。

该限制属于后端的声明，不写在 `oros.fs` 里：本包不硬编码任何具体后端的能力上限。

补齐其余模式需要在 native 侧扩展 `ol_file_open` 的标志位，属于后端资格扩展，不是本设计的完成条件。

## 6. 与 std.fs 的协作

调用方需要目录、真路径或元数据时直接用 `std.fs`，`oros.fs` 只负责字节流与定位。这条边界有两个必须写下来的理由：

- **真路径**：`std.fs.Path.canonicalize` 解析符号链接；`oros.path` 按 [D-010](../../DECISIONS.md#d-010路径保留原拼写规范化必须显式) 只做词法。两者不可互相替代，也不在本包合并。
- **目录枚举**：`std.fs.Directory.walk` 已有；为它提供一个 `oros.io` 版本没有收益，反而要求本包承诺目录项顺序、符号链接跟随策略等 std 已经定义过的东西。

## 7. 明确不在本包范围

| 能力 | 理由 |
| --- | --- |
| watch（inotify／kqueue） | 需要独立后端与平台资格，`P4` 之后按需 |
| mmap | 与 `oros.bytes` 的共享视图契约冲突，需单独设计 |
| 文件锁 | 语义依赖进程模型与 `P2-04`，不在 P1 |
| 目录创建／删除／枚举 | 直接用 `std.fs.Directory` |
| 真路径解析 | 直接用 `std.fs.Path.canonicalize` |
| 符号链接创建与读取 | `std.fs` 已提供 `SymbolicLink`／`HardLink` |
| 文件元数据与时间戳 | `std.fs.FileInfo` |

上表任一项若将来要进入本包，必须先有平台资格证据，再追加决策记录；不得以“顺手支持”的方式进入。

### 单文件事务（候选）

D-044 只在已打开的可信父目录内操作单个普通文件。单组件为 1 至 4096 字节，排除点、双点、两种斜杠、控制字节和 DEL。负限额、跨域或预停止在打开前拒绝。读取按打开长度限额分配，增长不追加，缩短报 `UnexpectedEof`，读失败优先于关闭失败，不保证内容一致。

发布要求受管作用域和同根单槽。目录租约转独立副本后，排他创建同目录 0600 暂存文件，原句柄写满、刷新、核长并关闭。锁外复查前后检查停止；复查异常保持身份。核实暂存身份并拒绝链接和非普通目标，`CreateOnly` 使用原子禁止覆盖，`Replace` 同目录改名。失败只清理本次暂存项，报告已接受前缀，主错优先；改名成功不可逆。元数据允许同步等待 VFS，不使用快速原生调用，不承诺 CAS、持久性、保留 inode 或抵御不可信目录改名。目录创建、删除、枚举和元数据查询仍归标准库。

**暂存获取失败（TC-09g）。** 首次文件 `fstat` 失败仍结束发布。只为清理，通过尚未关闭的原 fd 以 `AT_EMPTY_PATH` 再取一次身份；恢复成功也必须核对暂存名的设备号及 inode，不跟随链接。无法核实身份、名字被替换或删除失败时不再尝试删除，目录中可能有残留。核对与删除之间仍要求调用者串行化外部改名。

此阶段失败不会执行应用回调，进度为零。`nativeStatus` 为原始 errno；有清理错误时 `causes` 首项为原错，随后依次是身份核对或删除、关闭身份副本、关闭暂存文件、关闭目录副本的错误，跳过成功项。关闭不重试。私有 `ol_file_stage_begin_v2` 需要同版重建 Linux 静态归档和仓颉模块。

**回调与撤销同时失败（TC-09h，Linux）。** `beforePublish` 抛出的 `Exception` 仍按原对象抛出。撤销成功不改原因链；若撤销也失败，原异常的 `causedBy` 指向撤销错误 `IOException(Other, 0)`，其 `nativeStatus` 是撤销 errno，其 `causedBy` 接回原链。回调自己的 `IOException.causes`、分类和进度不变。原因链跟随异常对象，不要并发复用；不同调用需要独立诊断时请分别构造异常。标准 `Error` 没有可写的原因链，仍只撤销一次并原样传播 `Error`，不另抛撤销失败。

## 8. 验收范围

`P1-11` 的出口按 [IMPLEMENTATION_PLAN](../engineering/IMPLEMENTATION_PLAN.md#p1基础与精确-io) 是“外部消费证明精确传输、共享状态和关闭；纯库消费证明选配边界”。对应到本设计：

| 义务 ID | 内容 | 证据形式 |
| --- | --- | --- |
| `FS-OPEN` | 端到端可用的打开模式及其初始位置；其余模式**必须**被拒绝而不是降级 | 独立消费方逐模式断言：`ReadWrite` 成功，其余五种在打开前抛参数错误（见 §5.1） |
| `FS-PROGRESS` | 失败传输量逐字来自 provider | 注入短写与失败后断言 `transferred` |
| `FS-SHARE` | 两个视图共享同一文件状态与游标 | 同一 `FileResource` 的 Async 与 Direct 交错 |
| `FS-CLOSE` | 关闭幂等、只释放一次、退役后才可见 | 关闭后再次 close 与操作计数 |
| `FS-PURE` | 只导入 `oros.fs` 的消费者不出现 provider 符号 | 最终链接符号检查 |
| `FS-ABSENT` | 后端缺失时报后端缺失而非文件缺失 | 未装配后端的负例 |

`FS-PURE` 与 `FS-ABSENT` 不依赖任何后端资格，可先做；`FS-OPEN` 的拒绝半边同理。其余依赖 `P1-10` 的叶子文件资格结论。

**已完成（`E-P1-022`）：** `FS-ABSENT`、`FS-OPEN` 的拒绝半边、`FS-PURE`。消费方 [`examples/fs`](../../examples/fs/src/main.cj) 在 `scripts/validate_packaging.sh` 中独立构建运行，最终链接无 provider 符号；两条变异（静默降级模式、把缺失后端报成缺失文件）都被捕获。

**已完成（`E-P1-023`）：** `FS-OPEN` 成功半边、`FS-PROGRESS`、`FS-SHARE`、`FS-CLOSE`。后端适配器 [`src/platforms/linux/src/fs_backend.cj`](../../src/platforms/linux/src/fs_backend.cj) 声明 `supportedModes = [ReadWrite]`，场景 [`tests/consumer/src/fs_matrix.cj`](../../tests/consumer/src/fs_matrix.cj) 在 `scripts/validate.sh` 中执行；虚报模式声明与丢弃关闭停止类两条变异都被捕获。

**已知限制：** 库只校验后端**声明**的模式，无法判断声明是否与其原生实现一致。因此每个后端必须自带声明断言；`fs-open` 对 `LinuxFileBackend` 做了这一断言，新增后端需自行补上。

## 9. 当前状态

- 已实现并验证 `oros.fs`，并接入 `scripts/validate.sh`／`scripts/validate_packaging.sh`；`FS-ABSENT`／`FS-PURE` 见 `E-P1-022`，`FS-OPEN`／`FS-PROGRESS`／`FS-SHARE`／`FS-CLOSE` 见 `E-P1-023`。
- 前置 `P1-10` 的叶子文件资格已按收窄范围签收；`P0-02` 公共注入面由 `E-P0-011` 闭合。二者都不扩大本包资格范围。
- 本页对应 [TRACEABILITY](../acceptance/TRACEABILITY.md) 的 `FS-SURFACE` 义务。目录、真路径、`FileInfo` 与临时资源仍直接使用 `std.fs`，不属于本包范围。
