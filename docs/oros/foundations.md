# Oros 共享基础契约

> 设计记录（冻结输入）。本文面向库设计者、实现者与评审者，是下列共享类型的唯一规范来源。声明与示例是规范摘录；可编译入口以源码和 [API 手册](api.md) 为准。

## 1. 归属与记法

| 类型 | 唯一归属 | 使用边界 |
| --- | --- | --- |
| ByteView | `oros.bytes` | 只读字节区间与共享存储 |
| CancellationToken／CancellationSource | `oros.concurrent` | 只读取消信号与请求源 |
| MonotonicInstant | `oros.time` | 同一单调时钟域中的抽象时刻输入 |

不保留 `oros.io` 旧归属的别名。I/O 的 IOOptions、Operation 与错误类型仍由 I/O 文档定义。
下文短名按此表解释；基础 Array、String、Byte、Option、Duration 等沿用官方标准能力。

入口：[全库设计](design.md)、[包边界](packages.md)、[平台依据](platform.md)、
[同步 I/O](../oros-io/design.md)与[异步 I/O](../oros-io/async/design.md)。
Native 引擎后端的接入与退役协议见 [Native Engine](native-io.md)，共享类型本身的归属不因此改变。
I/O 宿主通过本页的公共取消订阅及[宿主计时端口](provider.md#36-宿主计时)接入停止信号，不改变 [MonotonicInstant](#5-monotonicinstant) 的成员签名。
[Provider 接入](provider.md)另定义宿主向后端发送停止通知的协议。

## 2. ByteView

```cangjie
package oros.bytes

public struct ByteView
public init(data: Array<Byte>)
public init(text: String)
public prop size: Int64
public operator func [](index: Int64): Byte
public func byteAt(index: Int64): Option<Byte>
public func slice(start: Int64, length: Int64): ByteView
public func copyTo(destination: Array<Byte>, destinationOffset!: Int64 = 0): Unit
public func toArray(): Array<Byte>
```

### 2.1 设计意图

`ByteView` 是**只读的字节区间视图**，值类型，持有使底层数组存活的引用与区间元数据。
接口需要一个类型保证只读访问，而 `Array<Byte>` 无法表达这一点；可写数组仅靠调用约定不能保证只读。

它不复制字节，也不暴露底层可写数组。需要可写副本的调用方用 `toArray()` 取得独立快照。

本类型不为底层数组的并发访问提供同步。冲突读写须遵守仓颉内存模型，由调用方协调。
下文“独立快照”只保证复制完成后存储独立，不承诺复制过程对应源存储某一瞬间的完整状态。

### 2.2 `init(data: Array<Byte>)`

**功能** 用整个数组作为视图区间。

**行为** 构造 O(1)，共享底层存储，不复制。构造后调用方修改原数组会反映到视图内容中：本类型不承诺底层不可被别名改变。

> **注意**
>
> 视图是只读**访问**，不是不可变**存储**。
> 需要一致副本时，由调用方防止复制期间的冲突写入，再用 `toArray()` 复制。
> 继续使用共享视图时，调用方须协调所有可写别名；只读访问类型不会自动稳定内容。

**参数** `data`：底层数组，允许为空数组。

**返回** 无。

**异常与副作用** 无异常。不冻结、不移交 `data` 的所有权。

**成本** O(1)，不分配字节存储。

### 2.3 `init(text: String)`

**功能** 用字符串已有的 UTF-8 表示作为视图区间。

**行为** 在库内封装公开 `unsafe String.rawData()` 并保留其返回的共享数组描述符，
不经 `toArray()` 中转，因此不复制字节。视图区间就是该字符串的 UTF-8 编码结果，
长度为 `text.size`（字节数），不是 rune 个数。

> **注意**
>
> 固定源码中的公开 `unsafe String.rawData()` 已提供共享数组描述符，
> Oros 可以在库内封装该入口，不需要新增 std API。
> 封装只暴露只读访问，不把可写数组交给调用方，不访问 String 私有字段。
> 保留描述符保证存储存活，不构成长时间 native 地址固定许可；
> 具体依据与 SDK 接入前提见[平台互操作边界](platform.md#5-标准类型与句柄互操作)。

**参数** `text`：来源字符串，允许空字符串。

**返回** 无。

**异常与副作用** 无异常。视图使该字符串的存储保持存活；不改变字符串本身。字符串在仓颉中不可变，因此本构造器不产生别名写入风险。

**成本** O(1)，不分配字节存储。

**规范示例** 六字节 UTF-8 视图：

```cangjie
let view = ByteView("你好")
// view.size == 6; each character uses 3 UTF-8 bytes
```

### 2.4 `prop size: Int64`

**功能** 视图区间长度，字节数。

**返回** 非负 `Int64`。空区间返回 0。

**成本** O(1)。

### 2.5 `operator func [](index: Int64): Byte`

**功能** 读取区间内第 `index` 个字节，`index` 相对视图起点。

**行为** 只读，不修改底层。不做隐式取模或回绕。

**参数** `index`：相对偏移，合法区间为 `0 <= index < size`。

**返回** 该字节。

**异常与副作用** 越界或负值抛 `IndexOutOfBoundsException`。允许区间判定使用减法形式，避免“起点加长度”溢出后放行。

**成本** O(1)，一次内存读。

#### `byteAt(index: Int64): Option<Byte>`

按同样的视图相对坐标读取；合法下标返回 `Some(byte)`（包括 `Some(0)`），负值或越界返回 `None`，不抛下标异常。它不推进位置、不复制视图；O(1)，不分配。

### 2.6 `slice(start: Int64, length: Int64): ByteView`

**功能** 取子区间视图。

**行为** O(1) 共享存储，不复制字节。`start` 相对当前视图起点，`length` 为子区间长度。`length == 0` 合法，得到空视图。

> **注意**
>
> 子视图独立持有使底层存储保持存活的引用；父视图不再被引用，不影响子视图继续使用。
> 子视图仍共享原存储，保活不保证内容不可变，也不提供 native 地址固定。
> 若来源是 I/O `peek` 等限期视图，子视图仍受来源的失效规则约束，保活不延长其内容有效期。

**参数** `start`：相对起点；`length`：子区间长度。

**返回** 新的 `ByteView`，与原视图共享底层存储。

**异常与副作用** `start < 0`、`length < 0`、或 `start + length > size` 抛 `IndexOutOfBoundsException`；相加是否越界必须用减法形式判定，不能因加法溢出而放行。失败时无副作用。

**成本** O(1)，不分配字节存储。

### 2.7 `copyTo(destination: Array<Byte>, destinationOffset!: Int64 = 0): Unit`

**功能** 把整个视图复制到目的数组的一段区间。

**行为** 复制 `size` 个字节到目的区间，起点为 `destinationOffset`，
终点为 `destinationOffset + size - 1`（区间左闭右闭），具备 `memmove` 语义：
源与目的重叠时，结果等价于先保存源区间内容，再写入目的区间；这是结果保证，不要求分配临时数组。
操作不改变视图描述符的存储引用、起点或长度。
若目的数组与来源存储存在别名，写入可能改变本视图及其他视图随后读取到的内容。

> **注意**
>
> 重叠保证只处理本次复制自身的源与目的重叠，不替代外部并发同步。
> 调用方须防止复制期间对源区间或目的区间的冲突访问；本操作不提供原子快照。

**参数** `destination`：目的数组；`destinationOffset`：目的起始偏移，默认 0。

**返回** 无。

**异常与副作用** `destinationOffset < 0` 或目的剩余空间不足以容纳 `size` 时，
即 `destinationOffset + size > destination.size`，抛 `IndexOutOfBoundsException`，
此时目的数组不被修改。

**成本** O(size) 字节复制，不额外分配。

**规范示例** 以下为单线程重叠复制推演，不是实现运行结果：

```text
data = [a, b, c, d, e]
view = ByteView(data).slice(0, 3)
view.copyTo(data, destinationOffset: 1)
data == [a, a, b, c, e]
view reads [a, a, b]
```

### 2.8 `toArray(): Array<Byte>`

**功能** 取得区间内容的独立快照。

**行为** 分配新数组并复制一次。返回数组与视图、底层存储均无别名关系，调用方可以自由修改。
复制完成后再修改源存储，不影响返回数组；这不保证复制过程原子。

> **注意**
>
> 需要一致内容时，由调用方防止复制期间的冲突写入。
> 将 ByteView 交给异步 I/O 也不会自动稳定内容；
> 源区间仍须按 [I/O 借用规则](../oros-io/async/interfaces.md#53-借用与保活)保持至借用退役。

**返回** 长度为 `size` 的新数组。

**异常与副作用** 仅可能因内存不足失败，按语言原有分配失败规则传播。

**成本** O(size) 时间与空间。

**规范示例** 共享别名与独立快照：

```cangjie
let data = Array<Byte>(3, repeat: 0x61)
let view = ByteView(data)
data[0] = 0x62
// view[0] == 0x62; the alias remains visible
let copy = view.toArray()
data[0] = 0x63
// copy[0] == 0x62; the snapshot is unchanged
```

## 3. CancellationToken

```text
package oros.concurrent
CancellationToken
    static none -> CancellationToken
    isCancellationRequested -> Bool
    subscribe(onCancel: () -> Unit) -> CancellationRegistration

CancellationRegistration
    unsubscribe() -> Unit
```

**功能** 共享只读取消信号。

`none` 永不请求取消；`isCancellationRequested` 是瞬时 O(1) 查询，不挂起、不做 I/O，不因等待者状态失败。
没有参数或传输进度，不能据 false 推断下一时刻仍未取消。

**参数** 无。**返回** `none` 返回永不取消的令牌；查询返回当前是否已请求取消。

**公共扩展订阅** `subscribe` 供 `oros.io` 等库使用。返回值是本次登记的凭据；`none` 返回可注销的空登记。
登记与首次取消在同一同步协议中排序，已取消时在 `subscribe` 返回前交付一次。每次登记最多执行一次，回调在内部锁外执行。
取消触发通知但不等待使用者停止；回调只递交有界意图或调度恢复，不挂起、不抛出、不执行用户续体。

`unsubscribe` 抑制未取得执行权的回调，并协作等待已取得执行权的回调退出；重复调用也满足同一静默条件。
回调不注销自身，注销者不持有回调退出所需的锁；返回后才可释放回调捕获的状态。
登记分配失败传播原异常且不遗留登记。订阅不改变令牌的只读性质，也不引入 `oros.concurrent` 对 `oros.io` 的依赖。

**规范示例** `CancellationToken.none.isCancellationRequested` 始终为 false。
一个共享令牌的查询从 false 变为 true 后不再恢复为 false。

## 4. CancellationSource

```text
package oros.concurrent
CancellationSource
    init()
    token -> CancellationToken
    cancel() -> Unit
    preparePublication() -> CancellationPublication
CancellationPublication
    publish() -> Bool
    deliver() -> Unit
```

**功能** 创建令牌并发出取消请求。

构造器没有参数，不做 I/O；`token` 始终引用本源的只读信号。`cancel()` 幂等、不等待使用者停止、不回滚。
源没有 reset，旧使用者不会被新一轮重用污染。取消请求不等于使用者已经停止或资源已经退役，不能据 cancel 返回复用仍在借用的存储。

**参数** 无。**返回** 构造得到新源；token 查询得到同一信号；cancel 返回 Unit。

**失败与成本** 构造及 `preparePublication()` 可能分配失败，按语言原有规则传播；普通 `cancel()` 不分配发布凭据。可并发发请求；置位 O(1)，通知成本与登记使用者数有关。
并发通知、登记和安全注销遵循上一节的协议，不重入执行用户续体。

**分阶段发布。** 资源所有者可先 `preparePublication()` 预分配与原源绑定的凭据，不读取登记列表、不请求取消。`publish()` 仅用原令牌的仲裁锁：成功调用将信号置为已请求，并取得当时待通知的登记；不会执行回调或分配新列表。输给 `cancel()`、其他凭据或本凭据更早一次发布时返回 `false`。

`publish()` 返回 `true` 的所有者必须确保此凭据的 `deliver()` 在释放回调所需的外层锁后执行；`cancel()` 不会补发已经由凭据取走的通知。未胜凭据调用 `deliver()` 抛 `IllegalStateException`；胜出凭据只认领一次交付，同凭据并发或重入的后续调用不等待。已取消后的新订阅仍同步运行；未进入的旧回调仍可注销。若某回调抛错，继续通知其他登记后原样抛出首个错误。发布、通知返回和资源实际退役是三个不同事实。

**规范示例** 依次构造源、取得令牌并重复请求：

```text
source = CancellationSource()
token = source.token
source.cancel()
source.cancel()
```

`token.isCancellationRequested` 为 true；第二次 cancel 不产生第二轮状态转换。
I/O 的取消后错误、最终进度与退役等待仍由[异步接口](../oros-io/async/interfaces.md#2-取消选项与操作结果)定义。

## 5. MonotonicInstant

**功能** 表达同一单调时钟域中的时刻输入，归属 `oros.time`。这是既有抽象输入契约，不声称 SDK 已提供同名类型。
本轮不补完整 Deadline 成员签名；`Clock`、`WakeToken`、`ClockDomain` 与 `MonotonicInstant` 的实现签名以 `oros.time` 源文件为准（P1-01 交付）。

它不等于墙钟日期或时间戳；不同域的时刻不得直接比较或作为同一次截止等待的输入。
`oros.time` 负责与标准 MonoTime／Duration 互操作，并使读取“现在”与按绝对时刻等待使用同一时钟域。
可注入时钟必须同时决定现在与截止等待的唤醒，只替换读时钟不足以驱动 fake clock 的等待。

**规范示例** 同域截止 D=10，在时刻 6 与 9 启动的子动作均使用 D，而不是重新给予相对预算。
I/O 的过期分类和最终退役由 IOOptions 与 Operation 契约决定；
通用任务完成设施的规划归 concurrent，不能据此把它等同 I/O Operation。

## 6. 最小任务作用域

```text
package oros.concurrent
spawnScoped<T>(body: () -> T) -> ScopeTask<T>

ScopeTask<T>
    requestCancel() -> Unit
    await() -> T

TaskScope
    static current() -> Option<TaskScope>
    identity -> ScopeIdentity
    isCancellationRequested -> Bool
    registerRetirement(onStop: () -> Unit) -> RetirementRegistration

RetirementRegistration
    retired() -> Unit
```

`spawnScoped` 通过公开 `spawn` 在普通 CJThread 运行 `body`，在调用 `body` 前为这次逻辑任务安装唯一的作用域上下文。
上下文随任务跨协作挂起和恢复，不绑定承载它的 OS worker 或 worker 的线程本地存储。`current()` 返回当前任务安装的上下文；
普通 `spawn` 不继承，也不能靠传递 `TaskScope` 或 `FileViews` 安装上下文。未安装时返回 `None`。

Linux 仓颉适配可用公开 CJThread 身份作为查找键，将其映射到 `spawnScoped` 安装的作用域上下文；不能直接把线程号当作作用域身份。
首个目标 SDK 须验证该键在任务挂起、恢复及换 worker 时仍标识同一逻辑任务，且不同活动任务不会命中同一项。
退出收拢完成后摘除登记。`ScopeIdentity` 只标识一次作用域，即使后续复用查找键也不复用作用域身份。

`isCancellationRequested` 是该作用域的瞬时停止快照。立即内存 I/O 在无挂起的接纳点使用它；可能挂起的请求仍必须登记通知与退役。

`registerRetirement` 校验接收者就是当前任务安装的作用域；未安装、来自其他任务或作用域已开始退出时抛 `IllegalStateException`。
登记与退出入口串行：成功登记则退出必须等待该凭据；失败不调用 `onStop`，也不留下责任项。
任务取消与登记也串行：若已请求取消，回调在登记返回前收到停止；当次回调尚未完成登记时不得反向等待该凭据。
`requestCancel()` 只发信号，不等待任务退出；回调遵循 §3 的锁外、有界与静默规则。

`body` 正常返回或抛出时，入口停止新登记，为尚未退役的项发出停止通知，再协作等待登记清空。
不会因为没有人观察 `ScopeTask` 就跳过这一步。`await` 只在收拢后交付 `body` 的原返回值或原异常，不替它报告子操作结果。
取消不能打断收拢；作用域不代替显式释放已装配的资源。

`retired()` 可由完成路径跨任务调用，在对外借用已归还后解除一次登记；重复调用不误解除其他登记。
解除前抑制未开始的回调、等待已开始的回调退出，等待时不持作用域账本锁；不得从 `onStop` 内调用自身的 `retired()`。
回调寿命可以复用 §3 的注销机制；本协议不依赖 `oros.io`。
