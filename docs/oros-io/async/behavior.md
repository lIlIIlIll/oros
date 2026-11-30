# oros.io 双模型异步行为推演

> 设计提案，尚未实现。本页是依据[接口规范](interfaces.md)的人工推演，不是运行输出或测试通过报告。所有输入由调用方或符合契约的平台提供者给定。

本页 ByteView 来自 [oros.bytes](../../oros/foundations.md#2-byteview)。
CancellationToken／CancellationSource 来自 `oros.concurrent`，分别见[令牌](../../oros/foundations.md#3-cancellationtoken)与[取消源](../../oros/foundations.md#4-cancellationsource)。
MonotonicInstant 来自 [oros.time](../../oros/foundations.md#5-monotonicinstant)；IOOptions、Operation 与 I/O 错误仍归 oros.io。

阅读与交付依赖为[十四页完整闭包](design.md#1-范围与阅读入口)，不能仅用本页或历史归档替代。

## 1. 推演记法

每个场景分别代入 Async 和 Direct，除等待位置外结果相同：Async 的 `await object.method(...)` 或
`await toolAsync(...)` 观察最终结果；Direct 的 `object.method(...)` 或 `toolDirect(...)`
在当前轻量任务中等待并返回或抛出。以下 `Kind(k)` 简写 `IOException(kind=Kind, transferred=k)`；copy
的失败始终是 `CopyException`。透明传播的 causes 保留下层异常，其他本层检测若未列原因则为空；所有原因按事件顺序保留，不递归累加进度。

场景中的时间为同一单调时钟的抽象时刻。处于 Stopping 的操作尚未完成；取消请求、超时信号或丢弃句柄均不授予复用内存的权利。

## 2. 两套模型的逐步轨迹

表中调用名称使用共同后缀，分别套用第 1 节的 Async／Direct 调用记法。每行列出的最终值、异常字段、缓冲使用期和末态在两模型相同；“等待”分别位于
await 或直接式调用内部。

### 2.1 短传输、取消与并发

| 编号与场景 | 初始状态与事件次序 | 两模型的逐次结果及异常字段 | 末态与所有权 |
| --- | --- | --- | --- |
| 01 短读与精确读 | 健康源依次交付 3、3、1、0；readExact 目标 8 | 四次基础 read 分别成功 3、3、1、0；工具 UnexpectedEof(7)。独立普通 read 只交付第一批 3，不凑满 | 目的前 7 有效，源当前 EOF，数组已归还 |
| 02 短写进度 | 输入 abcde；首次成功 2，下次 Other(1) | writeAll 为 Other(3)，causes 保留下层 Other(1)，不递归再加；剩余 de | abc 已接受，不重放；source 已归还 |
| 03 预取消与空请求 | 健康对象、已取消 token；之后把对象置 Closed 再空读 | 非空 Cancelled(0)，无下层访问；健康空读 0；Closed 空读 Closed(0)；全局空 exact/all 均 Unit，无工作 | 不消费／接受数据，无借用遗留 |
| 04 完成先于取消 | write(abc) 成功 3 已锁存，随后 requestCancel | await 仍 3；重复 await 仍 3，不再写入；Direct 返回 3 后后到宿主取消也不改该次结果 | 目标只接受 abc 一次，源可复用 |
| 05 取消先于晚完成 | 已提交 write(abc)，先锁存取消；后端晚接受 ab | Stopping 时不得修改 source；原请求退役后 Cancelled(2)，晚成功不覆盖取消 | ab 已接受，剩 c；Completed／Direct 抛出后才可复用，无后台访问 |
| 06 全部接受仍失败 | 已提交 write(abc)，取消先锁存，晚完成接受 3 | Cancelled(3)，不是成功 3，也不能重试整个 abc | 已全部接受，剩余为空，借用已归还 |
| 07 总截止时间 | D=10，短读在 6、9 各成功 2，目标仍缺；到点第三次未交付 | 下层每次仍 D=10，不续至 16/19；停止后最终 TimedOut(4)，可能在 10 之后才抛出 | 前 4 有效；结算前不可复用数组 |
| 08 同向冲突与双工 | 独立方向流有一读挂起；再发读和写 | 第二读 Busy(0)，无副作用；独立写允许成功。另置共享游标对象，同样写为 Busy(0) | 旧读未被替换，独立方向不因另一槽等待而阻塞 |
| 09 At 与变更 | 平台文件 position=7；不重叠 readAt(0,a)、readAt(4096,b) 在途；再 setLength/seek | 两定位读均可接纳，无完成顺序承诺；冲突变更 Busy(0)；两读可分别成功短计数 | position 仍 7；a/b 各自完成才归还；内存介质不套此并发许可 |

### 2.2 缓冲、copy、限额与内存介质

| 编号与场景 | 初始状态与事件次序 | 两模型的逐次结果及异常字段 | 末态与所有权 |
| --- | --- | --- | --- |
| 10 普通预读错误 E | 三例各自 cap=8、空缓存；先 peek，填充得 abcde 后 Other(5)，再 consume(5)；随后 read 目标分别为 1、8、9 | peek 均先得 5 字节视图；消费后 n=0、E=Other。三种 read 均报 Other(0)，causes 留原错误，不调用下层 | E 清除且只报一次；不能用初次大目标 read 假设已进入填充路径 |
| 11 预读取消 | 空缓存内部填充取得 abcde 后取消；分别以 peek 和小目标 read 启动独立案例 | 当次均 Cancelled(0)，bufferedBytes=5，不设 E；用新 token 下一次 read(容量5) 成功 5 | 已预读未交付不计原调用进度，下一次不会再报旧取消 |
| 12 直读取消 | cap=8、缓存空无 E，目的长度≥8；下层填入前 5 后取消 | 当前 Cancelled(5)，目的前缀有效，不能用内部填充的 0 覆盖 | 缓存仍空，目的区到原请求退役才归还 |
| 13 pending 恢复 | pending=abcde；flush 交出 ab 后取消 | flush 为 Cancelled(2)，pending=cde；重试只交 cde。独立案例若由新 write 为腾空间触发，外层 write 为 Cancelled(0)，旧进度在 causes | 单独 flush 后仍 Open，未重复 ab，新输入未接受 |
| 14 copy 取消 | 来源读 abcde，目标接受 ab 后取消，使用调用方 buffer | CopyException：kind=Cancelled，transferred=writtenBytes=2，readBytes=5，pending=cde，causes 留目标停止异常 | buffer 完成后可改写，不改变独立 pending；恢复先处理 cde |
| 15 源部分失败 | copy 来源本次填入 abc 后 Other(3)，目标尚未写 | CopyException：kind=Other，readBytes=3，writtenBytes=transferred=0，pending=abc | 不自动写 abc，不重读源；pending 已保活 |
| 16 copy 接纳失败 | 例一先读 abcde，目标首写 Busy(0)；例二源首读 Busy(0) | 例一 CopyException(Busy)：readBytes=5、writtenBytes=transferred=0、pending=abcde；例二三计数 0、pending 空；都不内部重试 | Busy 不清零已读量，不当 EOF，不忙轮询 |
| 17 输入与表示限额 | raw 外包 LimitedReader(limit=4)，再 BufferedReader；另例累计逼近 Int64.Max | 实际 raw 读取量累计≤4，每次请求≤当时 remainingLimit，按逻辑交付扣减；maxBytes 独立限制输出。表示空间不足先缩请求，到 Max 不额外 EOF 探测，报 LimitExceeded(当前累计量) | 不按请求长度之和扣额度，不产生不可表示进度 |
| 18 逻辑位置 | 输入物理 position=8，缓存剩 5；输出物理 position=10、pending=3 | 查询分别得 3、13，无 seek/flush；另例输出 seek 先 flush 成功后定位失败，顶层错误进度 0，flush 效果保留 | 输入缓存不变；输出按结算后的实际位置，不回滚已提交字节 |
| 19 内存介质 | MemoryStream.fromBytes(abc)，seek(SeekFrom.Begin(1)) 后写 X；独立 ByteQueue 先空后写 ab | 内存流写成功 1，toArray 为 aXc、position=2、length=3；队列先 read=0，后 write=2，再 read=2 得 ab | 两模型不提交工作线程、不构造第二份异步副本；fromBytes 只复制一次 |

### 2.3 管道与文本

| 编号与场景 | 初始状态与事件次序 | 两模型的逐次结果及异常字段 | 末态与所有权 |
| --- | --- | --- | --- |
| 20 管道背压 | capacity=4，先写 abcd，再写 e；消费者读容量 2 | 第一写 4；第二写等待不完成；读返回 2、内容 ab，唤醒后第二写 1 | capacity 仍 4，未读 cde，等待期间 source 不可改写 |
| 21 暂空与正常终结 | 空队列、写端 Open，先非空 read；后写 ab 并 shutdownWrite | 首读等待，写接受 2 后读得 ab；之后正常读尽返回 0、peek 空；写端 shutdown 为 Unit | 不丢 ab；写端方向 Finished、资源未 Closed，仍须收尾 |
| 22 异常终结与放弃 | 例一队列 ab 后写端 abort；例二满环且 write(e) 等待，读端 close | 例一 ab 丢弃，读端 BrokenPipe(0)，不交付队列、不返回 EOF；例二等待写 BrokenPipe(0)，writeAll 若此前已接受 k 则工具为 BrokenPipe(k) | 写端不因读端放弃自动 isClosed；已接受字节不追溯撤销 |
| 23 跨块 UTF-8 | 四字节 rune 分 2+2 到达；分别来自管道暂空、真正 EOF、ByteQueue 当前尾部 | 管道中间暂空挂起，后续 Some(rune)；真 EOF 只得前 2 则 InvalidData(2)；ByteQueue 半 rune 也按当前 EOF 为 InvalidData(2) | 后两例文本 Faulted；不能把 ByteQueue 当增量管道 |
| 24 文本取消 | 例一 readLine 零逻辑消费取消，下层可已预读 a；例二消费 a 后取消 | 例一 Cancelled(0)，新 token 可重试；例二 Cancelled(1)，下一次 Faulted(0)，causes 留首次取消 | 不保存隐藏半行恢复；底层预读本身不算消费 1 |
| 25 行尾与输出 | 输入 a\\r\\nb\\nc\\r，最终 EOF；独立 writeLine(ab) 正文已接受 2，LF 前取消 | 逐次 Some(a)、Some(b)、Some(c)、None；末 CR 判断可挂起。写为 Cancelled(2)，不是 0 | 输入无额外空行；写者 Faulted，LF 未接受；正文不重放 |

### 2.4 收尾与竞争

| 编号与场景 | 初始状态与事件次序 | 两模型的逐次结果及异常字段 | 末态与所有权 |
| --- | --- | --- | --- |
| 26 关闭双错 | 独立双工包装器有在途读、pending=5、拥有下层；close 接纳，读先退役；flush 接受 2 后 Other，随后下层 close 也 Other | 旧读按自己的锁存原因与最终进度结算；close 为 Other(0)，causes 按序保存 flush 错误（进度2）与 close 错误，不把旧读量相加 | Closed、pending=0；旧读参数区已归还，资源释放已尝试完成 |
| 27 借用关闭 | leaveOpen=true，本层发起的下层操作不可中断；请求 abort | abort 等原请求自然退役后才 Unit；在途操作按 Closed 或先锁存原因结算；不调用借用下层 close/abort | 本层 Closed，下层仍由调用方拥有；不能声称立即返回 |
| 28 close／abort 竞争 | Closing 又 close，再 abort；另例先锁存 flush Other 再 abort | 首例两个 close 等待者都 Cancelled(0)；次例保持 Other(0)，不被 abort 覆盖；abort 观察其参与清理结果 | 只释放一次；Closed 后新 close/abort Unit，旧载体仍可观察原异常 |
| 29 预取消 close | Open、leaveOpen=false、已取消 token；调用 close | 不拒绝接纳；跳本层 flush，仍传同一 options 释放下层；最终 Cancelled(0)，下层取消结果可保留在 causes | 本层和所拥有下层 Closed，无 Open 资源遗留 |
| 30 半关闭与在途写 | 满管道 write(e) 等待；分别调用 shutdownWrite 或 close | shutdownWrite 为 Busy(0)，写方向仍 Open；close 接纳，旧写以 Closed(0) 停止，结算后正常结束对端 | close 路径保留旧队列供读尽才 EOF，不等待用户 await 旧写 |
| 31 方向终结与资源终结 | shutdownWrite 成功后依次新写、flush、isClosed、close | 写 Closed(0)，flush Unit，isClosed=false；close Unit 后 isClosed=true | 不重复发送方向结束，close 仍释放所有权 |
| 32 abort 与末尾竞态 | 例一空管道有待决读，写端 abort 先提交；例二队列 ab 已正常结束后再 abort | 例一待决读 BrokenPipe(0)；例二仍读得 ab，再 EOF | 异常不得伪装 EOF；正常终态已提交则不改写、不丢队列 |
| 33 consume 冲突 | 读槽在途，依次 consume(1)、consume(0)；本端关闭后 consume(0) | 依次同步 Busy(0)、Unit、同步 Closed(0)；Async 模型也不创建 Operation | 不消费两次，0 不失效视图但不绕过 Closed |
| 34 工具并发前提 | 两个 writeAll 交错同一写方向 | 属于违反整段独占前提，没有规定为某个确定 Busy 序列，也不承诺块原子性；正规调用由调用方串行化 | 单次槽不能检测调用间隙的所有非法交错 |
| 35 peek 等待与独占 | 空管道、写端 Open，先 peek；另例 peek 已完成但 await 尚未恢复 | 首例等待；若预取消则 Cancelled(0)；次例其他读抢先消费违反前提，不保证被 Busy 拦截；Direct 同样须在返回视图后保持独占 | 发起至使用／消费结束均独占读方向，挂起不延长视图期 |
| 36 对端与入口优先级 | 读端放弃，旧写仍占槽；旧写结算后分别发新写 | 占槽时报 Busy(0)；释放后预取消新非空写 Cancelled(0)，未取消非空写 BrokenPipe(0)，空写 0 | 写端 isClosed 仍 false，所有者仍须 close/abort |
| 37 consume 与终结 | 已 peek abcd；consume(4) 与本端 abort 或写端 abort 竞争 | consume 先提交则 Unit、完整消费4；本端终结先则 Closed(0)，对端异常先则 BrokenPipe(0) | 同一临界区排序，无负 size、重复推进或范围错误替代终态 |
| 38 半关闭后其余能力 | 具相应能力的对象写方向 Finished，再查询／定位／写入 | position/length/seek 不因半关闭拒绝，按实际能力和下层结果执行；write/writeAt/setLength 均 Closed(0)，写侧 bufferedBytes=0 | seek 后仍不可写；isClosed=false 直到资源收尾 |

### 2.5 执行中失败与动态状态

以下三例也分别使用 Async 最终观察和 Direct 调用返回／抛出推演。

- **排空中遇到 Busy。** 初始 pending=abcde，下层先成功接受 ab，再入口拒绝为 Busy(0)。外层 flush 最终为
  Busy(2)，causes 保留下层拒绝，pending=cde。若此排空是为新 write 腾空间，新 write 为 Busy(0)，
  但已有下交副作用，不能宣称整个包装器调用无副作用。
- **排空后的 End 范围错误。** 底层 position=length=0，pending=x，调用 seek(End(-2))。先 flush 成功，
  底层 length=1；End 目标为 -1，最终为 IllegalArgumentException。Async 在 await 时观察该动态错误，
  Direct 在调用点抛出；pending=0，已写 x 不回滚。可静态拒绝的 Begin(-1) 则在 I/O 前同步失败且不改状态。
- **限额下的合法短读。** limit=4，先请求4但只得1，余量变3；再请求3且得3。请求长度和为7，实际读取量为4，后续为当前 EOF。这是合法实现，
  不得按请求长度把第二次读取提前拒绝。

### 2.6 组合停止、定位提交与已发布视图

以下各行分别代入 Async 和 Direct。Async 使用热启动 Operation 与 await；Direct 在轻量任务中直接调用，
由宿主取消或共享关闭等待表达对应事件，不虚构 Direct 的公开操作载体。表中结果均是规范推演，不是运行验证。

| 编号与场景 | 初始状态与事件次序 | 两模型的结果及可观察边界 | 末态与禁止行为 |
| --- | --- | --- | --- |
| 39 两层 close 的局部取消 | outer 拥有 inner，inner 拥有 raw；仅 inner.pending=abcde，options 的 token=none；outer.close 的排空先交出 ab，在下一写提交前外层 Cancelled 先于成功锁存 | Async 对外层 op.requestCancel；Direct 用所属任务取消。外层最终 Cancelled(0)，inner.flush 的已下交量 2 保留在 causes；inner.close 在热启动前已继承禁止排空状态 | raw 仅收到 ab；cde 不再提交；outer、inner、raw 各释放一次，pending 最终为 0 |
| 40 token、deadline 与宿主停止 | 初始状态同场景39，各例独立初始化，交出 ab 后分别取消用户 token、到达原绝对 D、取消创建任务，且各例停止原因先于成功锁存 | token／宿主取消为 Cancelled(0)，到期为 TimedOut(0)；每层仍按首次原因锁存，子动作精确进度 2，不重置 D | 三种停止均在下层 close 启动前可见；不允许先热启动下层排空再补取消；释放不因过期省略 |
| 41 定位提交前停止 | 下层物理位置8，缓存 defgh 共5字节，逻辑位置3，有待报 E；seek(Begin(100)) 在提交前锁存 Cancelled | 最终 Cancelled(0)；底层位置仍8，缓存5、E均保留，之后用新上下文查询得3 | 不发停止后的 position 查询，不丢未消费数据，不出现位置95 |
| 42 子定位成功后的晚取消 | 初始状态同场景41，但提交前未锁存停止；子 seek 提交至100并已发布成功，上层任务尚未恢复，再发起上层取消 | 子成功决定整条定位链成功；上层提交缓存失效并返回100，n=0、E清除。Async 重复 await 仍100；Direct 调用返回100，后续宿主取消单独处理 | 不允许“位置已100、最终 Cancelled(0)”；不留旧缓存，也不额外查询位置或尝试回退 |
| 43 peek 成功后对端 abort | 管道有 ab；peek 已成功发布视图但读任务尚未恢复；写端 abort 废弃逻辑队列，读端仍 Open | 读任务恢复后仍可检查 ab 或复制快照；正数 consume(2) 为 BrokenPipe(0)，该失败不改写已发布内容；isClosed=false | 新非空读／peek 报 BrokenPipe；在读侧自身失效动作前不能清零、覆盖或归还复用池，不能撤销旧 peek 成功 |
| 44 对端 abort 先于 peek 发布 | 管道有 ab，peek 尚未成功提交，写端先异常终结，无其他停止竞争 | peek 为 BrokenPipe(0)，不返回视图；已有未提交 read/readByte 同样解除等待并报 BrokenPipe(0) | 逻辑队列废弃；只有已经成功发布的结果受场景43保护，不能把本例当 EOF 或成功空视图 |
| 45 多观察者与取消所有者 | A 首次 close，B/C 观察同一次关闭，pending=abc；仅 B 被宿主取消。另例交出 ab 后显式请求共享关闭停止，且 Cancelled 先于关闭成功锁存 | 第一例排空继续，A/B/C 均观察 Unit，随后宿主在 B 的下一检查点交付其取消。第二例 Async 由 B 调共享 op.requestCancel，Direct 由 B 取消首次调用使用的共享 token，所有等待者均 Cancelled(0)，排空量2在 causes | await／重复 close 不转移首次归属；仅观察者退出不自动停止共享 I/O，显式共享停止则影响全部观察者；各例只释放一次 |
| 46 丢弃句柄与作用域退出 | Async 所属任务启动 write(abc) 后丢弃句柄，在操作仍在途时正常退出作用域；对应 Direct 任务在调用中收到取消请求；后端最终接受 ab | 作用域请求停止并等原请求退役。Cancelled 先锁存则为 Cancelled(2)；成功先锁存则返回2，后到取消不改结果。其他观察者均观察同一结果，借用退役前不得复用 | 发出请求不等于锁存停止。Direct 不会越过未返回调用而遗留热操作；两模型均在借用退役后才展开任务栈，不自动替代资源 close/abort |
| 47 排空失败后只释放 | 初始状态同场景39，但交出 ab 后首次锁存 Other，没有用户取消 | outer.close 为 Other(0)；原排空量2保留在 causes；下层 close 继承禁止排空状态，新的释放错误按序保留、不覆盖 Other | cde 不因用户 token 仍健康而再次提交；不形成父子异常环，不重复累计或释放 |

### 2.7 仓颉接入边界

场景 48 是接入边界推演，不把不合规宿主列为新的受支持模型；49–51 分别套用 Async 和 Direct。
通知、原因锁存、原请求退役与最终发布是不同边界，均不承诺实时延迟上限。

| 编号与场景 | 初始状态与事件次序 | 规范结果 | 末态与禁止行为 |
| --- | --- | --- | --- |
| 48 外部 Future 标志 | 无显式桥接，操作已在合规 Oros 上下文等待；外部仅调用标准 Future.cancel | 不能推导操作立即唤醒或取消；仍等待自身完成、Oros 停止事件或其他既定终结事件 | 对“只有标准标志就会通知”的绑定不作合规声明，不改变场景45的观察者归属 |
| 49 Oros 通知取消 | 内存管道空且写端开放，读已等待；Source.cancel 的 Cancelled 先锁存，无数据传入 | 等待被通知；读最终 Cancelled(0)，目的区不改 | 请求返回不等于最终结果已发布；注销或安全收拢通知后完成，不设实时延迟上限 |
| 50 native 写退役 | write(abc) 已复制至 native 并提交，Cancelled 先锁存，原请求晚接受 ab | 原请求退役后最终 Cancelled(2)，不能重写已接受 ab | 源在 Completed／Direct 抛出前不可复用；native 存储不在取消确认时释放，待原请求及通知退役后释放／收拢，再发布结果 |
| 51 native 读退役 | 目的区初值 XXX，native 请求取得 ab，Cancelled 先于成功锁存 | 原请求退役且有效前缀确定后仅复制 ab，目的区为 abX；随后发布 Cancelled(2) | 不提前完成、不覆盖 X，不把暂存取得量漏报为 0；完成必要 native 释放／收拢和通知退役后才发布 |

### 2.8 Engine 层规范轨迹

场景 01–51 仍然是两套模型的完整行为集合，编号与内容不变。启用可选 Native Engine 时，额外需要观察的是**引擎层**事件，
它们不替换上述任何场景，也不重新编号：NE01–NE15 的轨迹与必须观察的结果登记在
[Native Engine 轨迹表](../../oros/native-io.md#10-规范轨迹)，全部标为待实现验证。

分界如下：本节 48–51 约束外部停止、取消通知与原请求退役的最终结果；NE 条目约束“这些结果如何被安全交付”，
即唤醒合并、队列空检查交错、额度耗尽后的控制可接纳、跨 generation 的旧记录、close 期间的晚完成、seek 提交后的晚取消，
以及启动失败与进程管道的分别收尾。两者都不可省略，且都不承诺实时延迟上限。

## 3. 完整流程：有界管道生产与消费

**前置输入。** 调用方提供同模型来源 input、目标 sink，二者具备 Reader/Writer 及 Resource；所有者允许本流程在
finally 关闭它们。payload 不预先全量装入内存。宿主指已接入的 `oros.concurrent` 或满足[绑定条件](interfaces.md#28-仓颉宿主绑定边界)的外部宿主，
提供结构化子任务、失败时取消同组任务、退出等待全部清理，以及不被任务取消跳过的清理阶段。
方括号内是该合规宿主的行为或应用政策，不是已经存在的标准 API，也不是新增 oros.io API。

两个子任务分别拥有来源读方向／管道写端，以及管道读端／目标写方向。任何 copy 最终异常抛出后，借用已退役；此时才保存 pending 或复用工作区。
本例选择把 pending 留给应用恢复，不在失败管道中忙重试。关闭错误与主错误共同由宿主报告，不互相覆盖。

### 3.1 Async 流程

```text
source = CancellationSource()
opts = IOOptions(cancellation: source.token)
(reader, writer) = pipeAsync(capacity: 4096)

[进入宿主结构化任务作用域，以下两个子任务并发]
    [生产子任务]
        normal = false
        try:
            await copyAsync(input, writer, options: opts)
            await writer.shutdownWrite(options: opts)
            normal = true
        catch e: CopyException:
            [保存 e.pending 与 readBytes/writtenBytes，先处理后缀才可续读 input]
            source.cancel()
            [向宿主报告 e，使同组任务收尾]
        catch e:
            source.cancel()
            [向宿主报告 e]
        finally [宿主保护的清理阶段]:
            try:
                if normal: await writer.close(options: opts)
                else: await writer.abort()
            finally:
                await input.close(options: opts)

    [消费子任务]
        normal = false
        try:
            await copyAsync(reader, sink, options: opts)
            normal = true
        catch e: CopyException:
            [保存 e.pending；若要恢复，必须先处理它，再继续 reader]
            source.cancel()
            [向宿主报告 e]
        catch e:
            source.cancel()
            [向宿主报告 e]
        finally [宿主保护的清理阶段]:
            try:
                if normal: await reader.close(options: opts)
                else: await reader.abort()
            finally:
                await sink.close(options: opts)
[宿主等待所有子任务及其 I/O、关闭结果最终结算后离开作用域]
```

写满会挂起生产者，消费提交释放空间后才唤醒。生产失败时 abort 在正常终态提交前使读者 BrokenPipe；消费失败时读端 abort 使等待写者
BrokenPipe。共享 token 取消可以更早锁存 Cancelled，两者按首次观察原因竞争，不能指定所有失败任务都必须同一 kind。两边的
copy 先得到最终异常，finally 才释放端点；取消通知不代替最终等待。

### 3.2 Direct 流程

```text
source = CancellationSource()
opts = IOOptions(cancellation: source.token)
(reader, writer) = pipeDirect(capacity: 4096)

[进入宿主结构化作用域，在两个轻量任务中直接调用]
    [生产轻量任务]
        normal = false
        try:
            copyDirect(input, writer, options: opts)
            writer.shutdownWrite(options: opts)
            normal = true
        catch e: CopyException:
            [保存 e.pending 与精确计数，不重复从 input 读取这段]
            source.cancel()
            [向宿主报告 e]
        catch e:
            source.cancel()
            [向宿主报告 e]
        finally [宿主保护的清理阶段]:
            try:
                if normal: writer.close(options: opts)
                else: writer.abort()
            finally:
                input.close(options: opts)

    [消费轻量任务]
        normal = false
        try:
            copyDirect(reader, sink, options: opts)
            normal = true
        catch e: CopyException:
            [保存 e.pending，恢复时先处理它]
            source.cancel()
            [向宿主报告 e]
        catch e:
            source.cancel()
            [向宿主报告 e]
        finally [宿主保护的清理阶段]:
            try:
                if normal: reader.close(options: opts)
                else: reader.abort()
            finally:
                sink.close(options: opts)
[宿主等全部轻量任务完成及借用退役后离开]
```

Direct 的 copy、shutdownWrite、close、abort 都可能挂起当前轻量任务，不能把它们放在普通 OS 工作线程中阻塞等待。
两个任务与 Async 流程相同地处理 pending、精确进度和正常队列排尽，无隐藏后台写入或额外任务逐次包装。

## 4. 完整流程：带截止时间的文件到字节流复制

**前置输入。** 调用方提供已打开的同模型 file（Reader & Resource）、output（Writer & Flusher &
Resource）、非空工作区 work、单调时刻 D 和 CancellationSource control。本流程拥有二者的关闭责任，期间无其他别名访问。
文件打开、网络连接、任务启动由外部提供；宿主为已接入的 Oros／合规外部宿主，满足[仓颉绑定条件](interfaces.md#28-仓颉宿主绑定边界)。
D 来自 `oros.time` 的同一时钟域，是总预算，不在短传输循环重置；流程中的方括号动作不是现有标准 API。

本例失败政策是“保留结果后结束本次传输”，不在已经到期或未知可继续的连接上自动重试。保存的 CopyException.pending 是独立于调用方
work 的存储，应用可稍后在确认目标可继续后先提交后缀，再续读源；若不继续，则显式放弃，不能直接从源重读。关闭后不再通过原 file 继续，
恢复需由资源所有者重新建立明确的源位置和目标边界。

### 4.1 Async 流程

```text
opts = IOOptions(cancellation: control.token, deadline: Some(D))
[在宿主结构化任务内]
    normal = false
    try:
        op = copyAsync(file, output, buffer: work, options: opts)
        [若外部决定取消，调用 control.cancel() 或 op.requestCancel()，仍继续等待]
        written = await op
        await output.flush(options: opts)
        normal = true
        [交付 written；不声称落盘或远端确认]
    catch e: CopyException:
        [此时 copy 已最终完成，才可复用 work]
        [保存 e.kind、readBytes、writtenBytes、pending]
        [恢复政策：先提交 pending 的未接受后缀，再续读源；本例选择暂停恢复]
    catch e:
        [报告 flush 等非 copy 失败，保留已有传输结果，不重放数据]
    finally [宿主保护的清理阶段，所有清理错误均报告]:
        try:
            if normal: await output.close(options: opts)
            else: await output.abort()
        finally:
            await file.close(options: opts)
[作用域退出前等待所有终结，不在 D 到达时丢掉 op 或提前归还 work]
```

### 4.2 Direct 流程

```text
opts = IOOptions(cancellation: control.token, deadline: Some(D))
[在宿主结构化轻量任务内]
    normal = false
    try:
        [外部 control.cancel() 请求停止，调用仍等最终进度与借用退役]
        written = copyDirect(file, output, buffer: work, options: opts)
        output.flush(options: opts)
        normal = true
        [交付 written，仅表示接受与向下提交]
    catch e: CopyException:
        [调用已抛出最终异常，work 可复用，保存精确计数及独立 pending]
        [恢复先处理 pending，本例暂停恢复，不自动重读源或重写全块]
    catch e:
        [报告 flush 等失败，不能撤销已经接受的数据]
    finally [宿主保护的清理阶段，所有清理错误均报告]:
        try:
            if normal: output.close(options: opts)
            else: output.abort()
        finally:
            file.close(options: opts)
[宿主等待本任务的清理结束，再允许退出]
```

两套流程的 deadline 均只限制继续工作，不保证在 D 返回。copy 错误的 transferred 只计 output 已接受量，不包含后续
flush 的跨层进度；关闭错误也不回填到 copy 结果。失败后若 output 为缓冲包装器，abort 会放弃其中已接受但未提交的旧 pending，
CopyException.pending 只代表“本次 copy 尚未被 output 接受”的另一段，不能声称它恢复了全部端到端字节。
