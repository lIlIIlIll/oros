# Oros API 入口与迁移

本手册说明契约与迁移。要查重载和逐参数说明，可在 Linux x86_64 的仓库根目录生成中文离线参考。
需要 Python 3.11+ 和与 cjdoc Nightly 匹配的 Cangjie Daily、stdx。加载 SDK 后，将已校验的 `cjdoc`
及同目录的 `chir-worker-main` 加入 PATH。输出目录必须在仓库外且尚不存在。

```bash
python3 -B scripts/generate_api_docs.py --work "$HOME/oros-api-docs"
```

成功后用浏览器打开 `$HOME/oros-api-docs/site/html/index.html`，按 Ctrl+K 搜索。
参考范围包括 `orosProcess=enabled`、`orosHttpFiles=enabled`，不改变默认构建或制品支持范围。
请使用包含 [cjdoc #312](https://github.com/lIlIIlIll/cjdoc/pull/312) 的 Nightly，以便原生收录含 `foreign` 块的文件。
站点包含机器可读的源码信息。覆盖率仅统计源码声明；源码模式不展开 `@Derive` 和测试条件下的 `@Test`，
有这些诊断的分组保留 `partial` 状态，不代表宏展开后的完整 API。

生成器将每个源码文件的外部声明数量和签名摘要与源码仓库中的 `scripts/api_docs_inventory.tsv` 比对。
`0` 和 `-` 表示已核对该文件没有外部声明。清单不符时生成失败，工作目录中的 `api_docs_inventory.tsv`
可用于定位差异。新增、移动或修改 API 时，先逐项核对源码、声明归属、可见性和重载，再更新清单中的对应行。
不要仅因为覆盖率达到 100% 就接受新的清单。

## 原生目标复制与 TCP 分块（D-066）

`ByteView` 的 `public unsafe func copyToNative(destination: CPointer<Byte>, capacity: Int64): Unit`
同步复制整个视图，容量以字节计。容量小于视图长度（含负值）或非空视图传入空指针时，在写入前抛
`IllegalArgumentException`。空视图可传空指针和零容量。重叠按 `memmove` 处理，目标后缀不变。
调用方必须保证目标可写、容量真实，托管目标全程固定，不得写入字符串存储。视图不是快照，
复制期间不得通过别名并发修改源或访问正在写入的目标。当前验证范围是 `size_t` 为 64 位的 Linux x86_64。
不返回源地址，不接管目标，时间 O(n)，额外空间 O(1)。见[字节示例](../../examples/bytes/src/main.cj)。

`LinuxNetworkEngine` 的 `streams:` 和 `combined:` 构造方式都接受 `tcpMaxPayloadBytes!: ?Int64 = None`。
`Some(n)` 必须满足 `1 <= n <= 65536`，否则构造时抛 `IllegalArgumentException`。只作用于该引擎
连接或接受的 Internet TCP，不改变 UDP、Unix 流及手动接管。每次非空读写最多传输请求长度和上限
二者的较小值，允许短传输。旧调用仍可编译，依赖方须与库同版重编，不应依赖原有 4096 字节分块。

缺省每方向仍预留 8192 字节，载荷上限为该预留扣除原生请求头后的空间。显式设置时每方向预留
`max(8192, n + 请求头字节数)`，即使只读写一字节也要占用整个方向预留。例：
`LinuxNetworkEngine(streams: streams, tcpMaxPayloadBytes: Some(65536))` 需同步为 `streams`
规划足够的 `EngineLimits.ordinaryNativeBytes`；默认 65536 字节连一个这样的方向也容纳不下。
每个同时工作的方向各占一个普通完成额度，组合宿主还需为文件预留空间。超额仍立即 `Busy(0)`，
不会自动扩容或缩小已配置的预留。需要精确控制小额并发时使用缺省配置。

## HTTP/2 请求与连接收尾

按 [RFC 9113 §8.3.1](https://www.rfc-editor.org/rfc/rfc9113#section-8.3.1)，`Http2RequestHead.authority` 保留 `:authority` 原值；存在时不能用 Host 覆盖，规范化后冲突的请求会被拒绝。只发 `:authority` 时，`fields.first("host")` 为 `None`。普通请求若只发 Host，`authority` 为空串，Host 仍在原字段中。中间人若需生成 Host 且未改目标，须使用收到的 `:authority` 值。

`Http2Connection.shutdown()` 发起排空。`finish(options: …)` 封闭接纳并等待收尾；在等待写队列排空时超时，`TimedOut(0)` 不表示已关闭，也不会自动中止另一调用方的排空。所有者可继续 `finish()`；需要强制中止时显式调用 `abort()`，再以 `finish()` 等待协议任务退出。

## HTTP/1.1 与 HTTP/2 响应快照（D-052）

使用 `HttpAdaptiveResponse.metadata(): ?HttpResponseMetadata`。严格客户端将现有响应或流交给 `HttpAdaptiveResponse.Http1(response)` 或 `HttpAdaptiveResponse.Http2(stream)`，不需要另开连接或切换客户端。查询不等待网络、不读正文、不回调，也不代替 `release` 或 `close`。HTTP/1.1 调用方须与正文读取、释放串行；HTTP/2 在流锁内取快照，配置被撤销后不再给出新快照。投影成本随已保留的字段和信息头增长。

|快照成员|可观测语义|
|---|---|
|`head: HttpResponseHead`|只表示最终头。最终头未发布时 `metadata()` 返回 `None`，不会把 100 或 103 当成最终结果。`status: UInt16` 是状态码；`reason: ?String` 在 HTTP/1.1 保留原因短语（允许空串），在 HTTP/2 为 `None`。`headers: HttpHeaders` 保持普通字段的顺序和重复项，排除 HTTP/2 伪字段。|
|`informationalCount: Int64`、`interim: ?Array<HttpResponseHead>`|按接收次序单列最终头之前的信息头。HTTP/1.1 使用现有记录。HTTP/2 默认只计数，数组为 `None`；开启保留后最多 16 条，未收到时为 `Some([])`。调用方可改写返回数组，不影响后续快照。|
|`trailer: ?HttpTrailer`|仅在 HTTP/1.1 解出末块尾部或 HTTP/2 验证带 END_STREAM 的尾部 HEADERS 后可见，绝不合入最终头。`None` 可能表示尚未收到，并非 EOF。旧快照不随读取而改变，读完后可再次查询。|

`head.declaredContentLength: ?Int64` 以字节计，表示声明值而非剩余正文长度。缺失时为 `None`，显式零为 `Some(0)`。HEAD 和 304 可声明表示长度而没有正文；成功的 HTTP/2 CONNECT 忽略长度，普通字段仍保留。HTTP/1.1 继续使用原分帧规则。

为 HTTP/2 连接或客户端设置 `connectionLimits: Http2ConnectionLimits(Http2ResponsePolicy(retainInformational: true, maxDeclaredResponseBytes: Some(4096)), base: limits)`。`base` 可省略；提供时保留其他配额。两项默认分别为 `false` 和 `None`。负上限抛 `IllegalArgumentException`，等于上限允许。普通最终响应（包括被拒绝的 CONNECT）声明超限时，在发布头之前仅重置该流，发送 `CANCEL`，`awaitResponse()` 报 `BrokenPipe(0)`；非法分帧仍是 `PROTOCOL_ERROR`。不据此自动重试。**没有 Content-Length 时继续流式读取到协议结束；该选项不限制累计字节数。** 如需限制实际读取量，调用方须另设消费预算。

## TLS 对端证据（D-053）

`TlsSession.peerEvidence(): ?TlsPeerEvidence` 按需读取已完成握手的证据。`None` 表示提供方未实现 `TlsPeerEvidenceReporting`。支持时，`Resumed` 表示恢复旧会话，不声明本次重新验证；`NoPeerCertificate` 表示对端没有提供证书；`Verified(peer)` 返回 `TlsVerifiedPeer`。`peer.size` 和 `peer[i]` 按接收顺序访问证书，叶子位于 0。`verifiedReferenceIdentity` 是实际验证的 DNS 名或 IP，不是 SNI；服务端验证客户端证书时不填。`matchedPinIndex` 为命中配置的零基下标，无命中时为 `None`。对端发送的链不等于构造出的信任路径。

查询不执行传输 I/O；与引擎操作串行，已接纳的查询退出后才能释放引擎。会话开始关闭后查询抛 `TlsException(Closed)`，已有快照仍可读取。直接使用引擎时，在 `handshakeStep()` 成功完成后、关闭前使用可选的 `TlsPeerEvidenceReporting.peerEvidence()`；AWS-LC 对未完成握手报 `ProtocolViolation`。AWS-LC 提取最多 16 张证书，每张最多 256 KiB，含每张四字节长度的总计不超过 1 MiB；提取失败不返回残缺链。原 `handshakeInfo()` 不触发证书复制。

## JSON Schema 正则预算（Y06-LR06）

`oros_json_algorithms.JsonSchemaLimits.maxRegexSteps` 不改默认值。编译与每次验证分别计数；同一次验证的模式共享额度。完整锚定的小型 ASCII 模式可以在编译时建立有界转移表，按一次启动和每个尝试的字符各一步计费，其他模式继续按 NFA 状态展开与消费尝试计费。原先超限的调用可能得到正常验证结果或后续错误。判定违规必须检查验证结果，不要依赖特定输入必定超限。详见[执行边界与兼容性](json-linear-regex.md#lr06预算边界)。


## 归档索引与查询（D-051）

[独立示例](../../examples/archive_index/src/main.cj)在同一把咨询锁下筛选普通文件 USTAR，以 SQLite 事务替换索引，并输出整数大小统计。[构建和运行](../../examples/README.md#建立和查询归档索引)。以下为源码接入，不扩展已有制品资格。三个 Linux 实现独立选配；纯库不发现、不注册也不加载后端。

### 数据库

`oros.db.Database(driver: DbDriver, capacity: Int64, maxWaiters!: Int64 = 64, clock!: Clock = SystemClock())` 按需打开、复用独占连接。正容量及排队上限、`PoolException`、同域绝对截止和关闭屏障沿用[资源池](#排队借用和等待排空)。`withSession<R>(body, token!: …, deadline!: …): R` 在自动提交模式执行，`transaction<R>(body, token!: …, deadline!: …): R` 在单一事务执行。传入 `(DbSession) -> R`，默认 `CancellationToken.none` 和无截止。停止只控制借用，不能中断已经接纳的工厂、同步 SQL 或回调。

- `DbSession.execute(sql, parameters!: Array<DbValue> = [])` 执行无结果列语句。`query(sql, visit: (Array<DbValue>) -> Bool, parameters!: Array<DbValue> = []): Int64` 逐行给出独立快照，返回 `false` 立即结束，计数包括最后交给回调的行。列从 0 开始。行及 BLOB 可保留；绑定期间不得并发修改参数。`DbValue` 区分 `Null`、`Integer(Int64)`、`Real(Float64)`、`Text(String)`、`Blob(Array<Byte>)`。
- 会话限回调所在线程及本次借用期，不允许在行回调中重入、在同一库嵌套借用或自等排空。越界使用抛 `IllegalStateException`。语句或行回调抛错后会话作废，即使业务捕获后正常返回也抛 `DbException(Aborted)`。成功的事务回调才能提交；异常或提交失败回滚并丢弃连接。自动提交模式不撤销已经完成的语句。普通失败保留原异常；回滚或丢弃的次要异常用 `DbCleanupException.failure` 接入原 `causedBy` 链，勿并发共享异常。`close()` 封存，`awaitDrained()` 等连接退出。
- 自有驱动只实现 `DbDriver.open()` 和 `DbConnection` 的事务、执行、逐行结果和关闭协议。工厂须能并发调用；连接按租约串行使用，可先后跨线程。直接 `open()` 的调用者负责 `close()`。不要依赖连接本地状态在两次借用间存续，也不要在其他任务中等待当前租约才能完成的工作。

选择 `oros_linux_sqlite.SqliteDriver(path: oros.path.Path, limits!: SqliteLimits = SqliteLimits(), readOnly!: Bool = false)`。只用受信的绝对文件名和 SQL。默认读写、可创建，不静默退到只读；只读模式不建库。不支持 URI、内存库、跟随符号链接、隐式忙重试。单条 SQL 后只接受空白，拒绝内含 NUL 的 SQL；仅支持逐个 `?`，拒绝命名、编号和数量不符。参数中的引号和 NUL 按长度传递，拒绝非有限浮点参数；读取非法 UTF-8 报错。查询只接受只读且有列的语句。普通 SQL 不开放事务控制、保存点、附加数据库、PRAGMA、创建临时对象和虚拟表，以免连接复用时临时对象遮蔽持久表。这不是不受信 SQL 的沙箱。

`SqliteLimits` 可按名设置 `maxSqlBytes`（默认 65536，1 至 1048576）、`maxParameterBytes`、`maxRowBytes`（分别默认 1 MiB，0 至 16 MiB）、`maxRows`（默认 10000，非负）。整数和实数各 8 字节、NULL 为零，其余按实际编码字节累加，不含元数据。行限额在交付该行前检查，到行数上限后再探测一行以区分 EOF。SQLite 另限列和参数各最多 1024、单值及内部记录最多 16 MiB，并受系统编译上限约束。这些限制不是整条 SQL 的时间或内存上限。`DbException.reason` 区分语句、参数、数据、超限、忙、约束、中止及其他驱动失败；`nativeStatus` 保留 SQLite 扩展状态，无原生状态时为零。

### 文件系统空间与咨询锁

`oros.os.FileSystem` 的 Linux 实现为 `oros_linux_os.LinuxFileSystem()`。`space(path)` 返回 `FileSystemSpace`，`totalBytes`、`freeBytes`、`availableBytes` 分别是总量、空闲量和非特权用户可用量（`UInt64` 字节）。检查 `statvfs` 分配单位和乘法溢出；快照不预留容量。

`tryLock(path, mode: LockMode): ?FileLock` 分别用 `Shared`、`Exclusive` 试一次 `flock`。冲突返回 `None`，系统失败抛 `OsException` 并保留正 `nativeStatus`。每次独立读写打开普通文件，缺失则用 0600（再受 umask 限制）创建，拒绝末级符号链接。使用受信目录，不得在持锁期间替换锁文件。持有者显式 `close()`，重复终结不再次关闭描述符，不删除锁文件。只保证不排队等锁；路径解析、元数据和关闭仍可能等待。咨询锁不约束不合作的进程，不外推远程文件系统。

### 受限正则

`oros_linux_pcre2.Pcre2Engine().compile(pattern, limits: RegexLimits())` 返回调用者拥有的 `oros.regex.CompiledRegex`。`search(input)` 搜索首个匹配，`fullMatch(input)` 在引擎中锚定输入首尾；`\K` 仍可重置第 0 组的报告起点，例如 `a\Kb` 整串匹配 `ab`，第 0 组为 `b`。只有未命中返回 `None`。同一程序串行匹配和关闭；重复关闭无副作用，关闭后匹配抛 `IllegalStateException`。`RegexMatch` 保留原输入及独立区间，程序关闭后仍可用。`groupCount` 不含第 0 组；`span(i)` 的 `start`、`end` 为原串 UTF-8 半开字节区间，`group(i)` 区分缺席 `None` 和空匹配 `Some("")`。索引非法抛 `IndexOutOfBoundsException`。

`RegexLimits` 的命名参数按字节限制模式 `maxPatternBytes`（默认 4096，最多 65536）、被匹配文本 `maxInputBytes`（默认 1 MiB，最多 16 MiB），`maxGroups` 默认 32、最多 256，三者均允许零。`matchLimit`、`depthLimit`、`heapKiB` 是正 `UInt32`，默认分别为 100000、256、1024。PCRE2-8 解释器启用 UTF/UCP、禁止 `\C`，编译嵌套上限 128、编译代码上限 1 MiB。匹配工作量按起点限制，堆限额用于匹配帧，不是整次搜索的总时限或全部分配上限。`RegexException` 区分 `InvalidPattern`、`LimitExceeded`、`Native`，提供可用的模式字节偏移 `offset` 及 `nativeStatus`。无隐式引擎替换。

### 有理数与样本统计

`oros.numeric.Rational(numerator: BigInt, denominator: BigInt)` 不可变，约为正分母最简分数，零统一为 `0/1`。分母为零抛 `IllegalArgumentException`，除以零值抛 `ArithmeticException`。支持精确 `+ - * /`、比较、相等和散列。`toString()` 在分母为 1 时只输出整数。运算成本随大整数位数增长。

`describeIntegers(samples: Array<Int64>): ?IntegerSummary` 空输入返回 `None`，非空返回 `count`、`minimum`、`maximum` 及精确的 `mean`、`median`，偶数中位数为中间两数的精确平均。复制后排序，额外空间 O(n)，输入顺序不变。由应用先限制样本数。

## 资源复用和指标（D-050）

[多归档示例](../../examples/archive_metrics/src/main.cj)把规则缓存、工作缓冲租约和采集器放在应用内。三个模块都可独立使用，无全局注册表、隐式网络请求或后台清理任务。

### 按写入时间过期的缓存

`oros.cache.LruCache<K, V>(capacity: Int64, ttl!: ?Duration = None, clock!: Clock = SystemClock())` 要求 `K <: Hashable & Equatable<K>`。条数上限和给定的 TTL 必须为正，否则抛 `IllegalArgumentException`。键的散列和相等性在互斥区内执行，须稳定、不阻塞、不抛错、不回调缓存。值按原语义共享，不深拷贝或自动关闭。不要用缓存代替资源所有者。

- `get(key): ?V` 命中提升到最近使用端，不重置 TTL；缺失或到期返回 `None`。
- `put(key, value): ?V` 返回被覆盖的活值，插入新键返回 `None`。覆盖重置写入时间和访问顺序；清除过期项后仍满才淘汰最久未访问项。
- `remove(key): ?V` 仅返回移除的活值。`size(): Int64` 返回清理后的活项数。`clear()` 丢弃全部条目。
- 线程安全。启用 TTL 时在锁外采样同一单调时钟，按已观察时间的最大值判定，经过时间等于 TTL 即到期。仅在上述操作时清理。通常摊还 O(1)，单次最多清理全部条目；空间 O(capacity)，按条数而非字节计。

### 排队借用和等待排空

`oros.pool.ResourcePool<T>(capacity: Int64, create: () -> T, destroy: (T) -> Unit, maxWaiters!: Int64 = 64, idleTimeout!: ?Duration = None, clock!: Clock = SystemClock())`。容量、等待上限和已给出的空闲时长必须为正。创建、在借、空闲、销毁都占槽。工厂成功交付一个独占资源；销毁函数即使抛错也必须消费所有权。两种回调同步在锁外执行，可并发，须自行保证资源状态适合下一次借用。回调不可等待自己的池；同线程重入借用或等待排空抛 `IllegalStateException`。

- `tryBorrow(): ?PoolLease<T>` 不排队、不越过已有等待者，无空位返回 `None`。`borrow(token!: CancellationToken = CancellationToken.none, deadline!: ?MonotonicInstant = None): PoolLease<T>` 按 FIFO 等待。两者都可能同步创建资源或先销毁过期资源。优先复用最早归还的空闲项；借出时若空闲时间已达上限，则在同一槽内替换。创建或替换失败归还槽并传播原错。
- 取得槽位即胜出。等待者在停止通知注销后重新检查停止与封存；已接纳的工厂即使期间关闭、取消或到期也可交付租约。`lease.value` 只在借期有效；开始归还前须停止使用所有别名。`lease.close()` 归还，`lease.discard()` 销毁。并发或重复终结只处理一次；其他调用不等待赢家。终结后 `lease.isClosed()` 为真，再取值抛 `IllegalStateException`。
- `close()` 封存、唤醒排队者，逐一销毁空闲项，不强收在借资源；封存后归还均销毁。重复关闭不等待。`isClosed()` 只表示封存。`snapshot()` 原子返回 `owned`、`idle`、`waiting`、`isClosed`；`idle` 包括尚未检查过期的实物，`waiting` 仅计借用排队。
- `awaitDrained(token!: …, deadline!: …)` 使用与 `borrow` 相同的参数和默认值，仅可在关闭后调用。等到全部槽退役且借用队列退出，停止等待不撤销关闭。不可持有仍需本人归还的租约等待排空。销毁失败仍归还容量；`close` 尝试完本轮空闲项后报告本轮首个 `Error`，否则首个 `Exception`；排空后重报全池首个销毁失败，同样优先 `Error`。
- 截止必须同域，异域抛 `IllegalArgumentException`。每次裁决先检查取消，再检查 `now >= deadline`，再检查池状态及容量。`PoolException.reason` 分别为 `PoolFailure.Cancelled`、`TimedOut`、`Closed` 或 `QueueFull`。借用队列与排空观察者各受 `maxWaiters` 限制。满载用 `tryBorrow` 避免等待，不能用 `Future.cancel` 代替显式令牌。

`PoolException` 和下述 `ExpositionLimitException` 由库构造，调用者按公开类型捕获，不需要自行创建异常。

### 采集、注册和编码

`oros.metrics` 的采集器线程安全，初始为零。`Counter().add(delta: Int64)` 只接受非负增量；`Gauge().set(value: Int64)` 或 `add(delta: Int64)` 可带符号，两个类型均通过 `value` 读取。`Histogram(upperBounds: Array<Int64>)` 复制至多 256 个严格递增上界，可为空。`observe(value: Int64)` 按包含上界二分定位，O(log 桶数)；`snapshot()` 返回独立的 `HistogramSnapshot`，含 `sum`、`count`、`bucketCount`、`upperBound(i)` 和 `cumulativeCount(i)`。最后一桶上界 `None` 表示 `+Inf`。非法参数抛 `IllegalArgumentException`，索引越界抛 `IndexOutOfBoundsException`，数值或计数溢出抛 `OverflowException` 且整次更新不生效。

`Registry(maxMetrics: Int64)` 容纳 1 至 4096 个指标族。调用 `counter(name)`、`gauge(name)` 或 `histogram(name, upperBounds)` 注册一次并保存返回的采集器。名称为 1 至 128 字节的 `[A-Za-z_][A-Za-z0-9_]*`，不以 `__` 开头。重名、类型冲突、与直方图派生的 `_bucket`、`_sum`、`_count` 互相占名均拒绝，抛 `IllegalArgumentException`；满额抛 `IllegalStateException`。无动态标签、删除或隐式替换。

`registry.snapshot()` 固定注册顺序及成员，每项各自一致，不是跨指标事务。通过 `RegistrySnapshot.size`、`[i]` 读取 `MetricSample.CounterValue`、`GaugeValue` 或 `HistogramValue`，均携带名称和不可变结果。

`oros.metrics.prometheus.encodePrometheus(snapshot, maxBytes!: Int64): String` 只读快照，输出 [Prometheus 文本 0.0.4](https://prometheus.io/docs/instrumenting/exposition_formats/) 的 TYPE、样本和累计桶，非空输出以 LF 结束。不生成时间戳或 HELP。上限按 UTF-8 字节计，负数非法，超出抛 `ExpositionLimitException` 不交付前缀。整数按十进制精确输出，下游浮点解析可能舍入。为避免 [Prometheus 3 规范化 le 标签](https://prometheus.io/docs/concepts/metric_types/#histogram)后合并两个桶，若相邻上界转成 `Float64` 相等，编码抛 `IllegalArgumentException`，不限制采集器本身。编码器不引用注册表实例、发起 I/O 或决定采集周期。

## 版本化打包与抽样（D-049）

[独立工具](../../examples/bundle/src/main.cj)只打开命令行明确给出的本地输入和输出，不把归档条目当作本地路径。以下为源码选配范围，非首版制品承诺。

### 文件选择与版本

- `oros.glob.Glob(pattern: String).matches(path: oros.path.Path): Bool` 区分大小写和绝对／相对路径，按 `/` 分段，保留空段。`?` 匹配一个 Unicode 码点，`*` 匹配段内零或多个码点，独立段 `**` 匹配零或多段。支持 `[a-z]`、`[!a]`、`[^a]` 及段内反斜线转义；点号没有特殊待遇。NUL、未闭合或空字符类、反向范围、悬空转义抛 `IllegalArgumentException`。不规范化路径，不作文件系统包含判断。最坏时间与模式和路径长度的乘积成正比，额外空间线性。
- `oros.semver.SemVer.parse(text: String)` 严格解析 SemVer 2.0.0，非法输入抛 `IllegalArgumentException`。`toString()` 保留构建信息；`comparePrecedence(other)` 返回 `-1/0/1`，忽略 `+` 后的构建信息，十进制标识不受机器整数宽度限制。`version.inRange(lower, upper)` 判定左闭右开区间，反向区间非法。

### 批次与抽样

- `oros.uuid.Uuid.parse(text)` 读取带连字符的 8-4-4-4-12 十六进制文本；`toString()` 输出小写。`Uuid.fromBytes(ByteView)` 和 `toBytes()` 均为 16 字节网络序快照。文本或长度错误抛 `IllegalArgumentException`。`Uuid.v4(source: oros.crypto.SecureRandom)` 同步索取 16 字节，设置版本和变体位，熵源失败直接传播，返回长度错误抛 `IllegalStateException`。不隐式启用系统熵源。
- 用 `var` 持有 `oros.random.Sampler(seed: UInt64)`，串行调用，复制保存进度。`nextInt(upper: Int64)` 在 `[0, upper)` 拒绝采样。`sample(items, count)` 按下标不放回、保持输入不变，额外空间 O(count)；`shuffle(items)` 原地重排。两者都从前往后做 Fisher–Yates，每个选中位置抽一次（包括仅剩一个候选时）。上界必须为正，样本数在 `0..=items.size`，否则抛 `IllegalArgumentException` 且不推进。固定种子、输入顺序和调用序列才能重放。SplitMix64 不是安全随机源。
- `oros.hash.Crc32c()` 是 Castagnoli，不可替代 ZIP/gzip 所需的 `Crc32()`。`XxHash64(seed!: UInt64 = 0)` 为 XXH64。单所有者用 `var` 持有值，`update(ByteView)` 同步借用，`value` 分别返回 `UInt32`、`UInt64` 且不终结，赋值可快照，`reset()` 恢复初态。逐块线性计算，空间常数；二者都不用于认证。

### 同步压缩

`oros.compress.DeflateCodec` 由应用提供。`compress(format, source: Reader, target: Writer, limits: CompressionLimits): Int64` 和同签名的 `decompress` 阻塞至完成或失败。`CompressionFormat.RawDeflate`、`Zlib`、`Gzip` 分别处理一个 RFC 1951 流、RFC 1950 封装、RFC 1952 成员。`oros_linux_zlib.LinuxZlib()` 可跨调用共享；每次调用独占一个系统 zlib 流和两个 16 KiB 工作块，返回或抛出前释放。输入输出须分离，调用期间独占借用，不关闭或刷新。

`CompressionLimits(maxInputBytes, maxOutputBytes)` 两项都是非负 `Int64`，含端点；负值抛 `IllegalArgumentException`。读至 EOF，判断超限最多多读一字节。成功返回已写字节数；`oros.io.IOException.transferred` 是目标已接受的字节数，底层 I/O 错误保存在 `causes`。超限 `LimitExceeded`，截断 `UnexpectedEof`，坏校验、字典请求、额外成员或尾随数据 `InvalidData`。失败前已写的前缀可能未经验证，不能当完整结果发布。与 HTTP 多成员 Direct 解码不同。

### 普通文件归档

`oros.archive.ArchiveEntry(path: oros.path.Path, content: ByteView)` 借用内容。`ArchiveLimits(maxEntries, maxContentBytes, maxArchiveBytes)` 分别限制条目数、解压后内容总字节和容器字节，均为非负 `Int64` 闭上限。写入期间保持输入（含条目数组）稳定，不能与目标重叠。

- `writeTar(entries: Array<ArchiveEntry>, target: Writer, limits: ArchiveLimits): Int64` 写普通文件 USTAR，固定时间和权限，两个零块结束。文件名按 UTF-8 字节分入 155 字节前缀和 100 字节名称，无法分割抛 `IllegalArgumentException`。`readTar(source: ByteView, limits: ArchiveLimits): Array<ArchiveEntry>` 检查头校验、零填充及结束块；TAR 本身不校验数据。
- `writeZip`、`readZip` 参数和返回值同上，另有 `codec!: ?DeflateCodec = None`。写入缺省 Store，传入时用裸 DEFLATE；读取 method 8 无 provider 抛 `IllegalStateException`。只接受单卷 ZIP32、同序且紧邻的本地记录和中央目录、ASCII 或标志位声明的 UTF-8 名称。检查长度与 IEEE CRC32。拒绝 ZIP64、加密、扩展字段、注释、数据描述符和其他方法。
- 不允许空名、绝对路径、空段、`.`、`..`、反斜线、冒号、NUL、重复名或链接。按原始拼写判重，不保证任意文件系统上的唯一性。读取先验证整个归档，TAR、Store 结果借用原存储，解压结果持有新存储。除名称与目录外，ZIP 写入最多暂存一个压缩条目，读取须容纳所有解压条目。总工作量随容器和内容长度增长。
- 格式或名称错误为 `IOException(InvalidData)`，限额或格式容量不足为 `LimitExceeded`，负限额为 `IllegalArgumentException`。读失败不返回部分条目。同步写入不接管目标，返回实际写入量，失败的 `transferred` 是已写归档前缀，不保证回滚。

### 从源码运行

使用指定 Linux Daily 和系统 zlib 开发包，在仓库根目录运行。`work` 须指向仓库外已创建的独立目录，两个归档子目录须尚不存在。

```bash
export OROS_NATIVE_DIR="$work/native" OROS_ZLIB_DIR="$work/zlib"
bash src/platforms/linux/build_native.sh "$OROS_NATIVE_DIR"
bash src/platforms/linux/oros_linux_zlib/build_native.sh "$OROS_ZLIB_DIR"
(cd examples/bundle && cjpm build --target-dir "$work/app")
python3 tests/consumer/interop/bundle_interop.py "$work/app/release/bin/main"
```

成功输出 `PASS bundle gzip zlib raw tar store zip`。`pack FORMAT OUT VERSION LOWER UPPER GLOB [FILES...]` 只读取匹配的显式输入，输出批次 UUID、版本和文件数；`inspect FORMAT IN SEED` 抽取至多三个条目，列出名称的十六进制、长度、CRC32C 和 XXH64。`convert FROM TO IN OUT` 仅重封装，格式为 `tar`、`store` 或 `zip`。`encode`、`decode` 接受 `gzip|zlib|raw IN OUT`。示例限制 1024 个文件、16 MiB 内容、20 MiB 容器；请用新的输出路径。

## 终端输入和输出

- `oros.text.scanUtf8(source: ByteView, from!: Int64 = 0): Utf8Step` 从字节偏移检查至多四字节。`Scalar(rune, width)` 表示完整标量；空尾或仍合法的短前缀返回 `NeedMore`；`Invalid(required)` 表示已经判错，参数是首字节要求的宽度（非法首字节为 1），不是恢复步长。偏移不在闭区间 `[0, source.size]` 抛 `IndexOutOfBoundsException`。调用期间借用，不消费、不保存输入。[独立消费](../../examples/text/src/main.cj)。
- `oros.encoding.Utf8ReplacementDecoder()` 每条推送流使用一个实例，串行调用 `feed(chunk: ByteView): String`。非法序列逐字节替换为 U+FFFD，空块不冲刷；至多保留三个未完成字节的副本。`finish(): String` 对残缺前缀只返回一次 U+FFFD，之后可复用。单次输出超过 SDK 字符串上限抛 `IllegalArgumentException`，保留调用前尾状态。严格读取仍用 `Utf8Reader`。[独立消费](../../examples/encoding_stream/src/main.cj)。

### 借用标准流

`oros.io.readStreamToEnd(from: InputStream, maxBytes!: Int64): Array<Byte>` 同步读到 EOF。负限额在读取前抛 `IllegalArgumentException`，短读继续；为区分恰好到限和超限，最多多读一个可表示的字节。超限报 `IOException(LimitExceeded)`，进度为实读量；非法计数报 `IllegalStateException`，底层异常原样传播。限额约束结果长度，不约束数组容量。

`oros.io.asOutputStream<W>(writer: W): OutputStream where W <: Writer & Flusher` 把短写补成整写。零进展和失败保留 `writeAll` 的累计前缀；仅显式刷新时调用 `flush`。两个适配入口都不接管关闭权，见[同步消费](../../examples/sync/src/main.cj)。

### 值工具

- `oros.text.parse.integerLiteral(text: String, start: Int64, end: Int64): Int64` 在半开字节区间接受可选负号、十进制或 `0b`、`0o`、`0x`（大小写均可）。不接受空白和正号。下划线只能分隔同进制数字，起始零后不能紧接下划线。`ParseError` 报原串绝对偏移：范围错指边界，缺数码指区间末端，非法分隔指下划线，尾随和溢出指首个出错字节。[解析消费](../../examples/tools/src/main.cj)。
- `oros.env.expandUserHome(text: String): String` 仅为 `~`、`~/` 前缀查询一次系统主目录，保留其后拼写，传播系统错误。不会规范化或检查文件。
- `oros.text.CaseInsensitiveQuery(needle: String).matches(text: String): Bool` 等价于两串按 SDK 整串小写后做包含判断，空查询为真。可复用，不做 Unicode 规范化或位置映射。全 ASCII 最坏 O(n×m)，不复制候选。[搜索消费](../../examples/text/src/main.cj)。

### 单命令受管执行

`oros.process.ToolRunner.runTool(program: ToolProgram, environment: Environment, input: ByteView, limits: ToolLimits, options!: IOOptions): ToolResult` 仅用于显式选择的进程引擎。在 `spawnScoped` 中传同域绝对期限。`Absolute(Args)` 使用绝对路径，`SearchPath(Args, base)` 按显式 `PATH` 逐个启动裸命令，空项和相对项以绝对 `base` 为基准。不切换目录，不隐式启动 shell。启动前拒绝、`ProcessLaunchError` 和 `ProcessWaitError` 不伪造退出值。

`ToolLimits(retain, stdoutLimit, combinedLimit)` 的两个观察上限非负且前者不大于后者，保留量不能超过相应上限。`ProcessCaptureBuffers.forTool(input, limits, chunkBytes, onLimit)` 在两路中只通知一次，回调不得阻塞；同一字节同时超限取 `OutputLimit`。普通捕获仍只截留。`ToolResult(end, capture, controlError)` 的 `Finished` 不代表退出成功，还需检查真实退出、各路结束和释放。`Cancelled`、`TimedOut`、`StdoutLimit`、`OutputLimit`、`DrainTimeout`、`EngineStopped` 分别记录中断原因。主动清组不交付完整成功；截止触发收尾，不限定回收耗时。[纯策略](../../examples/process_policy/src/main.cj)和 [Linux 消费](../../examples/process/src/main.cj)。

### 可信父目录内的单文件操作

`oros.fs.FileSnapshotSource.readFileBytes(name, maxBytes, options:)` 按打开时的普通文件长度读取，不承诺版本一致。`AtomicFilePublisher.writeAtomically(name, source, mode, beforePublish, options:)` 借用 `ByteView`，同步写完并关闭暂存文件后调用复查，失败保留原目标。`FilePublishMode.CreateOnly` 拒绝覆盖，`Replace` 允许替换普通文件。受管作用域内调用，元数据可能阻塞，进度是暂存已接受量而非提交证明。见[名字、停止和发布限制](fs.md#单文件事务候选)与 [Linux 消费](../../examples/linux_file/src/main.cj)。

Linux 暂存获取失败保留原始 `nativeStatus` 和零进度；清理也失败时，`causes` 先列主错，再按清理顺序列出次错。身份无法确认时不会仅凭名字删除；可能残留暂存项。见 [TC-09g](fs.md#单文件事务候选)。

Linux `beforePublish` 抛出 `Exception` 且撤销也失败时，捕获到的仍是原异常；从 `causedBy` 读取撤销的 `IOException`，再往下是原原因链。不要并发复用该异常。`Error` 无此通道，仍原样传播。见 [TC-09h](fs.md#单文件事务候选)。

## 选择要链接的库

| 需要 | 选择 | 运行边界 |
|---|---|---|
| 内存字节、文本、同步 I/O、JSON、CLI、URI、HTTP/1.1 协议 | `src/core/` 的 `oros` 静态源码，或纯库 combined 的 `liboros.so` 和同版 `.cjo` | 不创建 Linux I/O 引擎；不提供 TLS、系统 DNS 或子进程实现。 |
| 编写可控时钟或短 I/O 测试 | 静态源码，显式 `import oros.testing` | 测试支持不是普通库的依赖，不在 combined 中。它不同于只在验收时替换的原生资格钩子。 |
| 已存在文件、TCP、OS pipe、UDP、进程或系统解析 | 静态 `oros` + `oros_linux`，显式选择所需能力，并链接所附 native 归档 | 安装及重定位命令见制品 `README.txt`。文件的 M1–M36 不授予流、网络、进程或解析器。已打开端点见[移交已有描述符](#移交已有描述符-adopt-与-adoptstream)。 |

### 有界双工测试（`oros.testing`）

在 `spawnScoped` 中使用 `MemoryDuplex.pair()`。两条管道各有 `capacity` 字节（默认 4096），每次最多传 `maxChunk` 字节；两者必须为正。一读一写可并行，同向重叠报 `Busy(0)`。`shutdownWrite()` 只结束写向，接收方读完前缀后得到 EOF；`close()` 关闭两向，`abort()` 中止管道。关闭会唤醒本端正在等待的延迟步骤，等待在途操作退出。双方使用传入的同一时钟。

- `readSteps`、`writeSteps` 各自最多 1024 步，构造时复制，仅作用于返回的第一端。空操作不消耗步骤。`TransferStep.Short(n)` 限制一次传输（`n > 0`）；`Failure(error)` 原样抛出零进度异常，`Reset(error)` 还中止双向，对端按管道规则收到 `BrokenPipe`。`Eof` 只能放在读脚本末尾。非法脚本或非正容量抛 `IllegalArgumentException`。
- `Delay(gate)` 在 `TransferGate(capacity: 64)` 排队。`awaitPending(count, clock, options: ...)` 等待 `1..=capacity` 个在排操作，`pendingCount` 是当前数量。`releaseNext()` 按 FIFO 放行一个，空队列返回 `false`，不预存许可。队满报 `Busy(0)`，停止会移除等待者。
- `MemoryListener(backlog: 16, maxDeferred: 16)` 的 `connect()` 返回客户端，服务端由监听器持有直至 `accept(options: ...)` 成功。`connect(deferred: true)` 另占延迟名额，`publishNext()` 按序发布一个，空时返回 `false`。`queuedCount` 包含未发布的 `pendingCount`；队首不可越过。满额或第二个并发 `accept` 报 `Busy(0)`。取消或超时不领取连接；`close()` 唤醒接受者并中止未领取端，不关闭已交接端。放行、取消移除及领取最坏按队列长度线性处理。

### 反向搜索与环境设置

- `oros.bytes.lastIndexOf(haystack: ByteView, needle: ByteView, from!: Int64): ?Int64` 返回最后一个起点不超过 `from` 的匹配，允许重叠；找不到返回 `None`。偏移相对当前视图，以字节计。`from` 必须在 `0..=haystack.size`，越界抛 `IndexOutOfBoundsException`。空模式匹配 `from`。只在调用期间借用两个视图，不分配副本；最坏时间为两者长度的乘积。
- `oros.env.nonEmptyVariable(name: String): ?String` 每次只读当前进程的一个设置，未设置或值为空返回 `None`，不去除空白。名称含 NUL 抛 `IllegalArgumentException`，其他读取错误原样传播。需要区分空值与缺省时使用 `std.env.getVariable`；需要固定多次查询结果时用 `Environment.current()`。

### 协议字段和可选能力

- `oros.text` 的 `asciiLower`、`asciiUpper` 只转换 ASCII 字母；`isAsciiLetter`、`isAsciiDigit`、`isAsciiAlphanumeric` 按单字节判定，`asciiHexValue` 对非十六进制字节返回 `None`。`asciiCasePrefix` 和 `asciiCaseEquals` 不做 Unicode 折叠；`asciiCaseEquals(text, start, end, literal)` 比较半开字节区间，越界抛 `IndexOutOfBoundsException`。
- `oros.text.parse.unsignedExact(text, start, end, maximum: UInt64.Max)` 只接受非空十进制数字，允许前导零，拒绝符号、空白和尾随字符。`ParseError.position` 是原串字节偏移；超过含端点上限时指向首个会溢出的数字。
- `oros.binary.getU24`／`putU24` 显式指定 `Endian`，值为 `UInt32`，范围 `0..=0xffffff`。`ByteCursor.u24` 和 `ByteWriter.u24` 默认大端。`appendU16BE` 和 `appendU24` 直接追加到调用方的 `ByteBuffer`。字段越界或值过大抛 `BinaryRangeError`，不推进游标或部分写入。
- `oros.encoding.isCanonicalBase64` 原地扫描标准 RFC 4648 字母表、必要填充和未使用的尾位；空串有效，不忽略空白，不生成解码数组。`oros.hash.Crc32` 使用 IEEE 多项式，`update` 接受单字节或借用的 `ByteView`，读取 `value` 不终结，`reset()` 恢复空输入的零值。并发修改须自行同步。
- `CookieJar(clock: ...)` 借用 `oros.time.UtcClock`。`nowUTC()` 返回 `DateTime`，默认由 `SystemClock` 提供；共享实现须支持并发读取。到期时刻即失效，`Max-Age` 优先于 `Expires`。I/O 截止仍用单调时钟。
- `oros.crypto.SecureRandom.randomBytes(size)` 成功时返回独占的等长数组。`oros_linux.net.LinuxSecureRandom` 接受 0 至 256 字节，越界抛 `IllegalArgumentException`；非空请求同步读取系统设备，短读失败，不回退到伪随机。`TlsProvider` 复用 `fillSecureRandom`，关闭后拒绝请求。`WebSocketCrypto` 同时提供 `Sha1Base64Digest.sha1Base64`，仅用于 RFC 6455。选择 AWS-LC 的调用方可将 provider 匹配为 `Sha256Digest`，`sha256` 借用输入并返回独占的 32 字节，失败抛 `TlsException`。接口变更后请同版重编 provider 和使用者。

### 静态 hosts 与显式 DNS 组合（D-054）

`DnsHostsFile.load(path: …)` 捕获一次文件。只查本地时用 `hosts.lookup(host, options: DnsPolicyOptions(...))`，不读取系统配置、不发包。名称使用 DNS 规范拼写，不合法抛 `IllegalArgumentException`。未收录名称抛 `DnsError(NameNotFound)`，有名称但指定族无地址抛 `DnsError(NoData)`；两者无名称服务器、非缓存、零进度。只需要空数组时仍可用 `hosts.addresses`。

`HostsLookupResult` 类型即静态来源。`canonicalHost` 是规范查询名，`expiresAt` 为 `None`。先过滤地址族，再按文件顺序保留至多 `maxResults` 个唯一地址（默认 16，范围 1–64），`candidateCount` 是返回数量。`duplicatesRemoved` 只计返回的名称地址对在快照中去除的重复项，别名单独计算。捕获达到 4096 个唯一对后停止统计。查询最多扫描一遍快照；每次读取 `addresses` 都复制结果数组。快照和结果可并发读取。

需要未命中时查询 DNS，用 `let route: Resolver = hosts.withDns(client)`。借用 `DnsClient` 和它的时钟；调用方管理客户端关闭。`route.resolve(host, port, options: …)` 先检查参数与停止，字面量和精确 hosts 命中不访问 DNS，即使客户端已关闭也可用。只有合法名称未命中才可能等待网络，沿用原名、端口、取消令牌、绝对截止和客户端策略。尾点禁止搜索扩展。不会额外选择系统解析器。`HostsFileResolver` 仍只用本地快照。使用新版快照布局时同版重编依赖。

### DNS 与 TCP 观测

- `DnsError.localAddress: ?IPSocketAddress`（D-058）在 UDP 发送、等待接收或 TCP 回退读写失败时报告该次传输的本端。UDP 可能是通配绑定，不能据此推断出口地址。工厂或拨号失败、缓存答复及交换前的停止没有本端。`nameserver` 仍是尝试目标，线端进度保留在原始 I/O 原因中。

- `IPSocketAddress` 的字节构造只接受 4 或 16 字节。IPv6 区域标识使用十进制 `UInt32`；不解析接口名称。地址文本不合法时 `IPAddress.tryParse` 返回 `None`，`IPSocketAddress` 文本构造抛 `IllegalArgumentException`，错误不推迟到发包时。
- `dnsCanonicalName` 和 `dnsEncodeQuery` 接受根 `.` 和含下划线的 DNS 标签（如 `_https._tcp.example.com`）。这不是 HTTP 主机名校验。空串、空的中间标签、首尾连字符及 URL 拼写会触发 `DnsWireError`，问题类型为 `InvalidName`。

- `DnsClientConfig(nameservers: …)` 保存独立快照，保留尝试顺序；IPv6 数值作用域 `0` 与未指定作用域使用同一端点标识。显式列表仍限制为八项，不自动合并重复尝试。
- `DnsClient.close()` 封存接纳并唤醒排队者。封存时仍在排队的查询以 `DnsResolveReason.Closed` 退出，不会访问名称服务器。已占工作名额的查询由关闭发起取消；若该取消胜出，报告 `Cancelled`。关闭等待两类查询退役后才返回。

- `TcpConnector(dialer, resolver: …, timeouts: …, observer: …, race: …).connect(host, port, options: …)` 是已配置的 DNS＋TCP 路由；明文和认证 HTTP 装配共用它。只对主机名调用显式 resolver，DNS 与 TCP 阶段各从同一调用选项收紧，互不消耗对方的阶段限额。停用或异域选项在解析、拨号及观测前拒绝；竞速及要求作用域的底层 dialer 必须在调用方的 `spawnScoped` 内使用。
- `connector.withResolver(resolver)` 返回只替换解析器的新 `TcpConnector`；原连接器的解析器及两者的拨号、超时、竞速和观察者配置不变。它不会修改运行中 HTTP 池的配置。
- `connector.withDialCancellation(owner)` 照常报告 DNS 与 TCP 结果；每个顺序或竞速候选真正提交给 dialer 前直接检查 `owner`，拒绝为 `Cancelled(0)`。这不通知或等待已经启动的操作；调用方通过 `IOOptions` 传递普通停止并汇合原工作。需要跨层保留竞速清理证据时，为那一次 `connector.connect(host, port, TcpDialRetirement(), options: …)` 保留凭据引用：调用结束后若 `hasUnconfirmedDisposal` 为真，不得将相应开口计为已退役。该凭据不持有 socket，不能用于恢复或重试关闭。
- 退役拥有者可用同一个凭据的 `isCurrentDialWorker()` 在等待前识别该竞速的当前工作线程；不能从同一工作线程等待它自己的开口退役。此检查不涵盖互不相干的开口或应用自行建立的等待环。
- 显式传入 `NetworkObserver` 才发事件。`TcpConnector` 的 `connectionId` 在入场后为本次路由保留，贯穿 DNS、候选尝试及交付；它是观察者内的关联标识，直到 `TcpConnected` 之前不表示有可用连接。`attemptId` 区分 DNS 与各候选；胜出候选使用从 1 开始的序号，竞速落选先退役。不经 `TcpConnector` 而直接对已解析候选拨号时，只在交付事件上分配 `connectionId`。
- 胜者交付前，尚未创建拨号任务的竞速候选按序报告 `ConnectAttemptCompleted(NotExecuted)`，携带候选序号而不附错误码。失败或停止的竞速不产生这类成功路由的跳过事件。
- 数值路由只发 `DnsCompleted(NotExecuted)`，时间取拨号器的时钟，不调用 resolver 或应用 DNS 阶段预算。单独调用 `resolveEndpoints` 时，数值地址的跳过事件仅在同时提供 resolver 与观察者时生成；不为纯数值投影隐式创建时钟。

- 显式 Linux `LinuxSystemResolver` 在原任务退役后报告已决定的系统解析错误。`NetworkIOException` 的阶段为 `Dns`，分类包括 `TemporaryFailure`、`NameNotFound`、`NoData`、`UnsupportedFamily`、`SystemFailure`；`nativeStatus` 保留 libc 的原始 EAI 结果。`EAI_SYSTEM` 的独立 syscall `errno` 作为 I/O 原因保留。未知结果没有可重投分类；取消或到期已经胜出时，晚到的 EAI 不会改写停止或授权重投。
- `LinuxSystemResolver.resolveDetailed(host, port, family: …, maxResults: …, options: …)` 沿用 `resolve` 的任务作用域和退役。默认任意地址族，结果上限继承构造配置；单次选项可收紧为 1–32 项，超过实例上限报告 `LimitExceeded`。`SystemResolverResult` 保留原查询名和首见顺序，按地址族、地址、端口及 IPv6 scope 去重；`duplicatesRemoved` 只计形成返回前缀时跳过的重复。`addresses` 返回独立快照，`expiresAt` 为 `None`，因为 libc 不提供 TTL。
- `BoundedNetworkEventSink(exporter, config: …)` 显式启动有界后台导出。`emit` 不等待导出；队列满时丢弃新事件。失败批次单独计数，不重试、不保留异常文本。`flush` 等待已接纳事件结算；`close` 停止接纳，成功表示 worker、取消派发及其作用域的工作已退出。等待和导出预算使用系统时钟；只需内存缓冲时用 `NetworkEventBuffer`。

### I/O 生命周期与错误

- 需在持有资源锁时发布取消、在门外通知时，先用 `CancellationSource.preparePublication()` 分配凭据。在门内 `publish()`；仅当返回 `true` 时在门外负责编排一次 `deliver()`。二者沿用[原取消注册与注销](foundations.md#4-cancellationsource)，不是清理或退役凭据。
- `ByteBuffer.takeArray()` 移交当前有效区间并清空缓冲；不再从缓冲借用这段存储。调用前取得的 view 仍可能指向同一数据；需要隔离时显式复制。
- `ByteView.byteAt(i)` 用视图相对下标读取：负数及越界返回 `None`，合法零字节返回 `Some(0)`；与 `view[i]` 的抛错语义不同。它不改变游标，也不产生数据快照。
- 同步 UTF-8 读取以 `BufferedRead` 接入。直接使用 `readRune`、`readLine`，不再要求实验期的 `ByteSource`、`RuneTaker`、`LineTaker` 标记。包装器发生真实的部分读写失败后，后续调用报告故障，不返回臆测进度。
- `ProviderEngine` 的有效 deadline 关闭先锁存终结，再读取时钟。不同域的 deadline 在改变资源前被拒绝。同域时钟读取失败不免除释放，重复观察同一异步操作保留原异常；操作结果的封存不等于额度已归还。通过 `spawnScoped` 提交；丢弃句柄不把退役责任转给观察者。
- 不要在 `Clock.now`、`scheduleWake` 或 `WakeToken.cancelWake` 的同步回调中等待依赖该回调退役的未决操作或宿主；这种自等待抛 `IllegalStateException`。这不禁止另一个任务加入关闭，也不阻止读取已完成的结果。终结的 I/O 失败在顶层报告零进度，各子原因保留真实进度及发生顺序；非 I/O 的程序错误保留原对象。
- 首次终结的时钟登记还有一个保守边界：若宿主尚未记录同绑定读写的决定，该请求还可能收到本次 `Closed`，即便 provider 将在别处完成它，也不能在该回调内同步等待。返回回调后，仍可在独立任务观察原读写。已封存而仅待权威归还的请求不受此限制。
- Linux 文件选择 `ReadWrite` 打开既有文件；其余模式不能以读写打开代替。失败的 `IOException.nativeStatus` 来自原生入口，未转移数据时 `transferred == 0`。停止整个引擎只调用 `shutdown()`；引擎关闭后指标为终态快照。
- 对 `IOException.kind: IOErrorKind` 用枚举匹配；取消、超时、关闭、忙和其他失败不是任意整数。`transferred` 是本操作已交付的准确进度；`nativeStatus` 是独立原生诊断，不能用它与枚举值直接比较。`IOException(IOErrorKind.Closed, 0)` 可构造，`IOException(-3, 0)` 不可构造。
- `IOFailureReason.LocalReadRetired` 只随 `Closed(0)` 表达由资源自身优雅收尾退役的应用读。它不是对端 EOF、TCP reset 或 TLS 密文进度，也不证明完整资源已经退役。
- `IOFailureReason.FileAcquisition` 区分 provider 的路径获取结果与调用方回调失败；HTTP 文件门面只转换前者，时钟异常保持原对象。
- `NetworkIOException.endpoints` 若有值，分别报告进入内核的 `attemptedLocal`／`attemptedRemote` 和实际取得的 `observedLocal`／`observedRemote`；`None` 不表示通配或 Unix `Unnamed`。Internet 保留原地址、端口及 scope，Unix 保留原始名称字节。Linux 已分类的 TCP 拒接等失败保留实际尝试的远端，不把它当成已建立连接的对端；停止仍使用原 `IOException` 分类，流错误不为增加端点而重包。顺序多次拨号的外层证据取末错，具体各次在原 `causes` 项中；单次仍抛原异常对象。
- `options.withAdditionalBudget(other, clock, body)` 在 `body` 内叠加两个预算：保留两路停止，使用同域较早的绝对期限，不重开计时。不同域在进入 `body` 前拒绝。合成选项仅在回调期间有效；不返回或保存给之后的操作。
- `options.withAdditionalCancellation(owner, body, duringNotify: guard)` 保留原父停止、任务作用域和绝对期限。两个令牌都经同一个合成令牌转发；任一路可能在登记时同步通知，两个 `guard` 调用可并发。`guard` 每次必须同步执行传入动作恰一次，不得保存动作、吞掉或改写其失败、等待依赖本通知退出的工作。退出 `body` 时注销并汇合两路通知。省略 `duringNotify` 时直接执行动作。
- 安全装配的 `HttpClientSecurityPins` 只仲裁客户端配置 pin：`reserve()` 不授权连接，`activate()` 才允许 `requireActive()` 通过；放弃保留不封候选。`seal()`、归还最后一个已激活 pin 均永久封口；`release()` 幂等。`retirementReady()` 只表示所有配置 pin 已还，提供者仍须等待自己承认的实际引擎／传输使用才能清除凭据。该入口不装配 TLS 或 TCP。
- 对尚无 `AdmittedRequest` 的 provider 获取，`opts.registerInheritedStop(offer, notify)` 只连接已有父停止，无父返回 `None`。两路回调须线程安全、不抛，可在登记返回前执行，也可能重复。`offer(kind)` 可在父锁内执行，只能有界地向本请求提出停止，禁止等待、I/O、读父状态或重入；`notify(kind)` 在父仲裁外按同一规则重采有效类别并唤醒，不能等待依赖本回调退出的工作。没有同步提议能力的父仅经 `notify`。取得的 `InheritedStopRegistration` 由一个所有者在原获取退出后、且不持请求锁时 `unregister()`；它汇合已进入的回调，不得从回调自身调用。调用 scope、token 和 deadline 仍分别由原获取登记与归还。
- 协议组合可用 `opts.trackingDeadline()` 标识当前期限，随后用 `opts.deadlineCaused(error)` 检查该期限是否赢得一次 `checkActive` 或受管普通 I/O 决定。不根据错误种类或时钟已经走过期限猜测；关闭、任意第三方实现的底层超时、次要原因不自动归因。保留期限的选项组合也保留标识；不同的更早期限替代它，相等时保留调用方。`error.rebasedTransfer(count, causes)` 在新边界报告精确进度，保留主错误的期限归因，不从传入原因提升归因。
- `opts.scheduleTrackedDeadline(clock, onExpiry)` 为已标识期限登记一次唤醒；从登记方捕获任务作用域，不使用唤醒线程的作用域。调用方负责取消并汇合返回的 `WakeToken`，不能在回调中等待该令牌或依赖回调退出的操作。没有标识时返回 `None`，不登记。
- 提供者侧 `opts.scheduleProviderDeadline(clock, onDue)` 只登记原期限的闹钟，不在回调中重新读时钟。回调收到的可选见证只是停止提议；确认该提议在原生决定或对象交付中胜出后，才用 `opts.projectDeadlineFailure(proof, result)` 将见证与精确进度、native status 及原因合并。原生 `ETIMEDOUT`、后到唤醒及父停止均不得借用该见证。
- `spawnScopedAfterDrain(body, notify)` 在本任务的登记全部退役后、任务结果可 join 前调用一次 `notify`。通知必须有界、不抛异常且不等待本任务；它不能代替 `await()` 的汇合或覆盖 `body` 的失败。
- 仅在对接 provider 状态协议时用 `kind.statusCode` 与 `IOErrorKind.fromStatusCode(status)`；0 表示成功，不能转换成错误，非零未知状态归 `Other`。`RequestAuthority.install` 以 `None` 表示尚无停止，`offerStop` 接收 `IOErrorKind`。外部穷举见 `examples/sync/src/typed_errors.cj`。
- 提供方发布成功读写记录时填 `Completion(0, transferred: n, value: n)`；非空写入须有正进度。计数不符或非空写入成功却无进度会使引擎进入故障状态。`status == 0` 只排除状态码型失败，不能排除 `raised`、`raisedError`、关闭或定位失败。
- `Completion.forIOFailure` 要求首因及每个已提供的后因均为非零状态，进度非负，后因不得超过总进度。未知的非零码（包括 `Int32.Min`）是 `Other`；只有 `Completion.seekOutOfRange()` 表达动态 seek 参数越界。普通成功仍用 `Completion(0, ...)`。
- `Completion.laterCauseCount` 只计实际填写的后因，可用 `0..laterCauseCount` 迭代 `laterCause(i)`。负数、未填写位置和超大下标一律抛 `IndexOutOfBoundsException`，不会返回空槽或重复最后一项。

### 同时停止多个 HTTP 客户端接纳（D-046）

创建 `HttpAdmissionGroup(maximumWaiters)`，把**同一个实例**传给 `Http1PoolPolicy(group, base: physical)`、`Http2PoolPolicy(group, base: physical)` 和 `HttpBufferBudget(group, maximumBytes, maximumWaiters: localLimit)`。池的 `base` 可省略；可先后组合逻辑请求策略和组，重新绑定已有组的策略抛 `IllegalArgumentException`。自适应池的两个协议共享绑定。原构造方式不加入组。

组上限为 0..65536，越界抛 `IllegalArgumentException`，零仅允许立即接纳。池、逻辑请求和内容预算保持各自限额及排队次序。组满报 `Busy(0)`；局部也满时保留局部错误（HTTP/1 物理队列为 `MessageFailed`）。沿用调用方取消和截止，已胜停止优先于封存，封存优先于容量拒绝。HTTP/2 首 SETTINGS 等待响应封存但不占等待额，首流等待对端并发槽只计组额。已经持有流的 HTTP/2 gzip、SSE 对组内预算不排队，无法立即扣费时返回 `Busy(0)` 并收回该流。HTTP/1 内容仍可在发送前排队。

调用 `seal()` 永久拒绝新的接纳并唤醒等待者，失败为 `Closed(0)`。已获得的许可继续有效；需要新许可的重试、重连和开流仍须重新接纳。封存不取消已启动的 I/O，不等待清理，不替调用方关闭池、预算、响应或流。关闭其中一个资源不封组。不得在持有其他等待者释放资源所需的租约时反向等待。

`seal()` 可并发、重复调用。`snapshot(): HttpAdmissionSnapshot` 在组锁内一次读取 `isSealed`、可获准的 `waiting` 和 `highWaterWaiters`，成本为常数。封存后 `waiting` 立即为零，不代表通知已经注销或资源已退役。参见[独立消费示例](../../examples/http_core/src/main.cj)。

### 跨池限制连接、请求和 HTTP/2 流（D-047）

`HttpAdmissionGroup(resources, maximumWaiters)` 在 D-046 的接纳组上启用分层计量。`resources` 使用 `HttpResourcePolicy(connections, requests, streams, maximumOwners)`；前三项各是独立的 `HttpResourceCaps(total, perOrigin, perRoute)`，依次为组总数、每源站数、每源站同一路由数。三个 `Int64` 满足 `1 ≤ perRoute ≤ perOrigin ≤ total ≤ 65536`，`maximumOwners` 为 1..65536 个非空路由行。越界抛 `IllegalArgumentException`。例如 `HttpResourceCaps(3, 2, 1)` 允许同源直连与代理各一条，换客户端不会重置这两个上限。

把同一计量组传给各池策略，并组合 `HttpRequestPolicy`。缺少逻辑请求策略或不能证明传输退役的装配在客户端构造时抛 `IllegalArgumentException`，不接管 TLS 绑定。未绑定计量组时保持原行为。组只统计池物理槽，不把 TCP 竞速的多个候选当作独立连接；完整请求从逻辑接纳到最终释放计一次，重定向保持初始源站和路由。每次实际拨号及主动 H2 开流按当次目标计，分配流号前检查额度。预留计入上限，连接装配完成（H2 首 SETTINGS 就绪）和流首 HEADERS 提交后分别转为活动。空闲、正在排空、仍在隔离或已移交给升级协议的物理槽在确认退役前继续计费。收到 FIN 不代替关闭应用流。独立直连、推送、服务端和内容字节不计入这三类资源。

计量额满时，若同池空闲连接足以解除限制，客户端自动认领并退役它们，再按原截止重判。腾出路由行须该行全部占用都可由本池回收；不驱逐其他池、已借出或未确认退役的资源。回收不保证下一次申请成功，其他调用可先取得空出的组额度。逻辑接纳和当次物理接纳分别最多回收一批；不能满足时返回 `Busy(0)`，真实清理失败按原失败报告，不因此重发 HTTP。跨源重定向仍持有初始逻辑行，不能通过关闭其空闲连接来删除该行。

`resourceSnapshot(): ?HttpResourceSnapshot` 在未配置计量时返回 `None`。启用后一次读取组总量 `total`、源站行 `origins: Array<HttpOriginUsage>`、路由行 `routes: Array<HttpRouteUsage>`、`isSealed`、`waiting` 和系统单调时点 `sampledAt`。`origin` 只含协议、小写主机和有效端口；路由的 `proxy` 为代理端点标识或直连的 `None`。请按敏感网络信息管理。行的 `counts` 和组总量均为 `HttpResourceCounts`，含 `reservedConnections`、`activeConnections`、`activeRequests`、`reservedStreams`、`activeStreams` 及 `highWaterConnections`、`highWaterRequests`、`highWaterStreams`。峰值包含预留；组峰值保留，行峰值随空行回收。查询为 O(当前行数)，不保证顺序；修改返回数组不影响计量。参见[同池自动回收示例](../../examples/http_loopback/src/resource_policy.cj)。

### 完整请求的额度和事件（D-037）

`HttpClient` 使用 `Http1PoolPolicy(requests, base: physical)`；`Http2Client` 和 `HttpAdaptiveClient` 使用 `Http2PoolPolicy(requests, base: physical)`。`base` 可省略，保留对应池的物理默认值。未选配时 `requestSnapshot()` 返回 `None`，不会排逻辑请求队列。策略可复用，账本按客户端隔离；自适应客户端的两个协议共用一份。

`HttpRequestPolicy` 的命名参数为 `maximumRequests`（默认 128）、`maximumRequestsPerOrigin`（16）、`maximumOwners`（128）、`maximumWaiters`（256）及 `observer: ?NetworkObserver`（`None`）。上限均为 65536，只有等待数可为零；单源上限不得超过总数。越界抛 `IllegalArgumentException`。源站按协议、ASCII 不区分大小写的主机和有效端口区分。重定向仍占初始源站的一份，重试不重复申请。隧道、升级和低层 `openRequest` 不计入。

额度不足按可接纳源站轮转，同源先进先出，等待继续使用原 `IOOptions`。队列满返回 `Busy(0)`；停止、超时、池封存分别为 `Cancelled`、`TimedOut`、`Closed`，不占用新连接。完整请求执行中或事件回调内，同线程重入同一客户端的完整请求抛 `IllegalStateException`。请求失败立即归还；成功后必须释放最终响应或关闭流，仅读到 EOF、收到取消或关闭池不会代替归还。

`requestSnapshot(): ?HttpRequestSnapshot` 在池锁下读取 `activeRequests`、`owners`（有活动请求的源站数）、`queuedRequests`、`highWaterRequests`、`rejectedRequests`（只计容量拒绝，饱和于 `Int64.Max`）和 `isSealed`。接收器在锁外同步执行，可查询快照，不得阻塞请求进展。`RequestStarted` 到 `RequestCompleted` 共享请求 ID；每次尝试有一对独立关联的 `AttemptStarted` 和 `AttemptCompleted`。交付后 `BodyStarted` 到 `BodyCompleted` 跟踪正文，未消费完即释放记 `Discarded`。HTTP/2 交付和正文事件的流号以连接 ID 为作用域。接收器抛错不改变请求结果。

### HTTP/1.1 连接的使用与归还

源码消费可在构造 `HttpCleartextAssembly(dialer, timeouts, resolver: …)` 时传入 `oros.net.NetworkTimeoutPolicy`。`dns` 限额仅对实际解析生效；`tcpConnect` 限额覆盖整组地址，不会因一次拒绝连接而重置。两者都是可选的正时长，不能延长调用者 `IOOptions.deadline`。单次拨号失败保留原异常；多次失败以最后的类别和实计量报告，`causes` 先列末错，再列此前按尝试顺序出现的异常。该入口是顺序尝试，不是 Happy Eyeballs。

`client.request(url, req)` 只进行一跳，3xx 正文仍由调用方读取并 `release()`。显式 `client.requestFollowingRedirects(url, req, policy: HttpRedirectPolicy(...), options: ...)` 才跟随。各跳沿用同一份 `IOOptions`；前一响应在可设的载荷预算内排空，未证明消息边界的连接不复用。307/308 不重放一次性正文；跨源不转发认证和 Cookie；未配安全路由不明文重试 HTTPS。`examples/http_loopback --url <url> --follow-redirects` 为 Linux 数值端点的消费入口。

`HttpCleartextAssembly(connector)` 复用调用方已有的 `TcpConnector`。在 `HttpRoute(..., proxy: …, proxyTransport: …)` 中显式提供同一时钟域的代理装配，就能让代理和直连分别使用各自的解析、拨号和超时策略；`NO_PROXY` 只走直连。选中的代理装配适用于转发请求及 CONNECT，包括 TLS 或 HTTP/2 的底层 CONNECT。省略时继续使用原直连装配拨代理。

`client.connect(url, headers: …, options: …)` 发起一次独立的 HTTP/1.1 CONNECT；不借用可复用连接。选择代理时只向代理发一次目标 authority，无需 HTTPS 装配；代理的 `connectTimeout` 限制这次写头和读头。2xx 移交保留预读字节的 `HttpUpgradedDuplex`；非 2xx（包括代理 407）返回可读响应，该连接不可复用。如果取消或截止先于移交，调用方不会收到隧道。移交后，原配额保留到隧道物理退役；客户端关闭不收回它，每次隧道读写由调用方独立传入 `IOOptions`。

服务端收到请求后，用 `sendInformational(response, options: …)` 写入无正文的 `100` 或 `103` 等中间响应，再用 `sendResponse` 发一次最终响应。`101` 不走此入口：发出有效切换响应之后，由 `completeUpgrade` 移交双向传输。最终响应不是独立于请求正文的后台任务：正文回调可以同步读取该请求体。

`Http1ServerConnection.sealRequests()` 停止接纳新请求，并唤醒正在等下一请求头的读取；被中断的读取保留原 I/O 错误。已经接纳的请求仍能发完响应；若许可发头时已封口，响应会声明 `Connection: close`。更晚封口不改写已许可的头。调用方仍负责空闲连接的 `close()`；借用或已移交的传输不会被该入口接管。

连接终结先停止该交换和在途正文读写，再等待它们归还借用。`Owned` 负责终结所拥有的传输；`Borrowed` 不关闭调用方的端点，原所有者在归还后可继续读写。旧正文视图不能在归还后使用，包括空读。不要从活跃正文回调同步等待自己退役。

### Internet socket 失败诊断（D-059）

网络层直接报告的 `NetworkIOException` 通过 `socketFailure: ?SocketFailure` 给出一次失败的上下文。`stage: SocketFailureStage` 表示生命周期位置，`operation: SocketOperation` 是具体操作，`cause: IOException` 是原异常对象，保留精确进度、原生状态、结构化原因和嵌套错误。`endpoints: ?SocketEndpointEvidence` 区分尝试目标和实际观测。接纳拒绝、停止先胜或无法确定操作时，`socketFailure` 为 `None`，不能靠 errno 猜测。`phase` 和 `code` 仍用于网络分类，不授权自动重试。

|生命周期阶段|合法操作|示例|
|---|---|---|
|`Creation`|`Create`|底层 socket 创建时描述符耗尽，`ResourceExhausted`|
|`Configuration`|`SetOption`|交付前显式配置不受支持，`Unsupported`|
|`Binding`|`Bind`、`Connect`、`GetLocalAddress`|首次绑定保留尝试地址。Linux UDP 锁定临时端口时的 `connect(AF_UNSPEC)` 和再次绑定不冒充首次绑定|
|`Listening`|`Listen`、`GetLocalAddress`|建立监听失败不同于同 errno 的绑定失败|
|`Connecting`|`Connect`、`GetOption`、`GetLocalAddress`、`GetPeerAddress`|查询 `SO_ERROR` 本身失败为 `GetOption`；成功查询到超时为 `Connect`、`TimedOut`|
|`Accepting`|`Accept`、`SetOption`、`GetLocalAddress`|接受后初始化子 socket 失败为 `SetOption`，不是 `Accept`，也不是普通创建配置|
|`Active`|`GetOption`、`SetOption`、`Receive`、`Send`、`Shutdown`、`Connect`、`GetPeerAddress`、`GetLocalAddress`|已交付的 UDP 修改默认对端、核验地址时仍属 `Active`，不属于建立 TCP 连接的 `Connecting`|
|`Closing`|`Close`|释放失败与资源退役分开，不能重试底层 `close`|

已交付 TCP 的通用流仍抛原 `IOException`。在捕获处调用 `connection.failure(operation, cause): SocketFailure`，传入实际执行的操作；只接受 `Receive`、`Send`、`GetOption`、`SetOption`、`Shutdown` 和 `Close`，其余抛 `IllegalArgumentException`。方法不访问底层 socket，不改变状态，关闭后仍能读取交付时的 `observedLocal`、`observedRemote`。这是调用方显式标注，不是对失败来源的自动推断。

提供方使用 `SocketFailure(stage, operation, cause, endpoints: …)`，非法组合抛 `IllegalArgumentException`。用 `NetworkIOException((phase, code), failure)` 传播；顺序拨号聚合保留末次诊断和所有尝试的有序原因。Linux 已绑定 UDP 控制的本端取自绑定快照，不从组播组推断远端。并发加入同一端点关闭的调用方共享释放失败，退役后的新关闭为空操作。

迁移：删除 `socketStage` 和 `Control`，改读 `socketFailure` 的两个维度。`NetworkErrorCode` 增加 `InvalidArgument`，穷尽匹配须更新。核心、Linux 原生归档和消费者需同版重建。

### Linux TCP 创建选项

`LinuxNetworkEngine.connect(peer, TcpSocketOptions(...), options: …)` 在第一次 `connect` 前配置新 socket。启用该重载默认 no-delay 开、keepalive 关；显式启用 keepalive 使用空闲 45 秒、间隔 5 秒、5 次探测。收发缓冲区分别接受 `1..Int32.Max` 字节的内核请求值，不承诺内核的有效值等于请求值。

`LinuxNetworkEngine.listen(local, TcpListenOptions(...), backlog: …)` 在 bind 前应用地址复用、端口复用、IPv6-only 和缓冲区设置，`accepted` 可提供独立的 TCP 选项。显式 IPv6-only 在 IPv4 上以 `IOException` 的 Linux `EOPNOTSUPP`（95）拒绝。若在新连接移交前配置失败，失败返回原错误，描述符不交给调用者；若关闭监听先于移交，接受者得到 `Closed(0)`。移交后的连接不会被监听关闭撤回。省略选项的入口保持以往行为。

已显式装配的 Internet TCP 连接（拨号或接受）通过 `TcpConnection.socketOptions` 提供 `TcpStreamOptions`。`get` 返回 no-delay／keepalive 的实际 0 或 1，以及内核有效缓冲字节数；`configure` 先校验整批和重复项，再按顺序应用，停止或内核错误不撤销已生效的前缀。选项调用仍由连接的 `IOOptions`、任务作用域与绑定所有者管理；与在途非空 I/O 或首次写半关闭竞争返回 `Busy(0)`，已完成的写半关闭不影响选项查询或配置。普通流装配不提供这个能力。

**选配读半关闭（D-048）。** Linux Internet TCP 拨号或接受后，用 `TcpConnection.readShutdown` 取得 `Option<TcpReadShutdown>`。`LinuxStreamEngine.adoptTcp` 和 `LinuxCombined.adoptTcp` 返回的视图使用 `oros.net.tcpReadShutdown(views)`。普通 `adopt`、管道及不支持该操作的绑定返回 `None`。查询不做 I/O。能力借用原绑定和时钟，无独立终结权。只在仍独占裸传输时调用，不能绕过已经接管连接的 HTTP、TLS 或缓冲读取器。

在 `spawnScoped` 内调用 `shutdownRead(options: IOOptions())`，协作等待并丢弃未来输入。它不发送 FIN，也不撤回已交付的字节。与在途读、首次读半关闭或连接选项操作互斥，冲突或普通额度不足立即报 `Busy(0)`；要中断旧读，请先取消并等待其退役。写向仍可用。成功后重复调用无操作，原 Async 和 Direct 读入口即使传空数组也报 `Closed(0)`，不同于自然 EOF。两向均结束仍须 `close` 或 `abort`。未读数据可能使最终关闭表现为对端复位。

停止在内核认领前胜出时不关闭读向。认领后，即便调用报告取消、超时或注销失败，内核也可能已经成功关闭读向；可在仍开放的连接上用有效上下文重复调用。系统调用失败保留原生状态，不自动重试。整连接终结后调用报 `Closed(0)`。

`LinuxTcpListener.accept(options: …)` 允许同一监听器并发接收。每次接收单独占用引擎额度，容量耗尽报 `Busy(0)`。成功的调用各自移交一条连接，不保证调用顺序与连接到达顺序一致。

`LinuxTcpListener.getOption(name, options: …)` 在活跃作用域查询监听器的地址／端口复用、两个缓冲和 IPv6-only；后者只适用于 IPv6 监听器。查询与该端点的 accept pin 互斥，不读取或改变已移交的 TCP 流选项。布尔值是实际 `0`／`1`，缓冲值以字节计；IPv4 的 IPv6-only 查询无系统调用，以 `UnsupportedFamily(0)` 拒绝。

`LinuxNetworkEngine.listen` 两种入口在实际 `bind` 失败时抛 `NetworkIOException`，阶段为 `ServerAccept`。`AddressInUse`、`PermissionDenied` 或 `SystemFailure` 保留原 `IOException` 为直接原因，进度为零，`nativeStatus` 为原 errno。`endpoints` 仅有 `attemptedLocal`，端口零仍为零。接纳、配置、`listen` 调用及停止错误不据 errno 推断绑定失败。`LinuxTcpListener.close()` 无需停止选项；唤醒接收并等待退役，不影响已交付连接。

### Linux UDP 控制和数据报

`UdpReceiveResult(datagram, payload)` 现在复制传入 `ByteView` 的精确范围；修改原数组不再影响结果。`payload.size` 必须等于 `transferred`。`UdpReceiveResult.takeOwnership(datagram, storage)` 不复制，要求数组至少容纳 `transferred` 字节。成功后调用方必须放弃全部可写别名（含切片），失败时仍归调用方。非空前缀保留整个数组。两个入口都拒绝 IPv4 `datagramBytes` 超过 `UdpReceiveResult.MaximumIpv4Payload`（65507），参数不合法抛 `IllegalArgumentException`。Linux 发送和分配接收容量仍限 0–65507；IPv6 截断时报告的原长可以更大。接收空报文和零容量截断用 `datagram.truncated` 区分。

`LinuxNetworkEngine.bindUdp(local, configuration: UdpBindOptions(…), options: …)` 返回 `LinuxUdpSocket`。`connect` 只选择同地址族、非零端口的内核默认对端并筛选新到的报文，不进行对端握手；`remoteAddress` 反映实际内核选择。`send` 使用默认对端，未连接返回 `NotConnected(0)`；`sendTo` 指定本次目的地，不改变默认选择。`disconnect` 清除对端、保留原绑定；控制尚未发出时停止不改变状态，已发出而结果无法确认时退役 socket。UDP 控制通过静态参数检查后先检查停止，再检查关闭。

收与发可独立占用各自的 Direct lane；同方向或与 socket 控制竞争返回 `Busy(0)`。`receiveFrom` 到调用方存储，`receive(capacity)` 返回独立拥有的只读正文前缀。容量单位为字节，允许零；每次只消费一个报文，超出容量的尾部不留给下一次读取。`configure` 先核对整批静态参数；内核拒绝只保留此前成功应用的前缀。`getOption` 返回内核有效值，IPv4 组播接口只能设。组播按组地址和接口键控，最多 16 项；接口 `0` 表示默认接口，不能与同组的显式接口并用。`close()` 收拢本 socket，不停止共享 engine。

### Linux Unix 流

`oros.net.UnixEndpoint.pathname(path)` 接受 `String` 或 `ByteView`。保留原始拼写或快照精确字节（包括非 UTF-8），长度为 1～107 字节，不接受 NUL；不访问文件系统或做词法归一化。`abstractName(ByteView(...))` 快照 1～107 个任意字节，保留内嵌和尾随 NUL，不含内核命名空间的开头标识。`unnamed()` 是可观测值，不是主动绑定或拨号的目标。`kind` 和只读 `name` 区分地址形态；比较按形态和精确字节。

`LinuxNetworkEngine.connectUnix(peer, options: …)` 接受已命名的 Unix 端点，须在活跃的 `spawnScoped` 内执行。它不解析主机名或自动清理 pathname；停止、期限及引擎关闭均由原获取记录仲裁。成功的 `UnixConnection` 保留内核报告的 `localAddress`、`remoteAddress`（可能 unnamed）和由同一流宿主接管的 `views`。失败不交付描述符，获取没有数据传输量，实际原生错误仍携带 errno。对 pathname 的关闭和停止不 unlink，即使 bind 已完成但端点未交付也由路径所有者清理。交付资格以 [D-011 证据矩阵](wirestack-matrix.md) 为准。

`LinuxNetworkEngine.listenUnix(address, backlog: 128, options: …)` 同样需要活跃作用域；backlog 为 `1..65535`，不接受 unnamed。Linux pathname 查找可在内核等待：绑定与 pathname 拨号共享单个 worker 槽；槽正在使用时返回 `Busy(0)`，不排入第二项。取消会阻止尚未获得执行许可的绑定；如果 VFS 已接纳，等待同一调用的真实返回，收回晚到的描述符，不撤销内核已创建的节点。`LinuxUnixListener.accept(options:)` 返回 `UnixConnection`，原生 stop／移交和其它流相同。`close()` 拒绝并退役未移交的获取；已接管的连接独立关闭。

### 按需观察解析器和服务端（D-041）

`DnsClient.resourceSnapshot()` 和 `LinuxSystemResolver.resourceSnapshot()` 均返回不可变的 `oros.net.ResolverResourceSnapshot`。可并发读取，不执行查询，也不调用应用时钟。`ownerId` 在进程内标识一个解析器；`sampledAt` 使用系统单调域，不可拿来延长查询截止。`activeQueries` 包括 `queuedQueries` 和 `runningWork`。DNS 的运行数为占用工作名额的调用，`cacheEntries` 为保留条目数，不保证每条尚未过期。Linux 的活动数从原生准备至确认或回滚，运行数从工作线程出队至发布完成，排队数不含在途和待确认结果；取消不提前退账。`rejectedQueries` 仅计超过接纳容量的拒绝，饱和于 `Int64.Max`。关闭排空后 `isLive` 为 `false`，后续读取保持原值，不代表工作线程已经成功退出。

自有解析器可为每个实例创建一个 `ResolverObservation()`。在同一个接纳锁内调用 `recordRejection()` 和 `sample(active, queued, running, cached, live: ...)`，自行保存关闭样本。不一致或负计数抛 `IllegalArgumentException`。Linux 消费者须同时更新 native 归档，旧归档没有 `ol_resolver_work_snapshot`。

`oros.http.secure.HttpServer(listener, handlers, observer: Some(observer))` 借用 `NetworkObserver`，默认关闭观察。HTTP/1、HTTP/2 在调用应用处理器前后同步发出 `RequestStarted`／`RequestCompleted`；同一对事件共享 `requestId`、`connectionId`，仅 HTTP/2 有 `streamId`。`Succeeded` 表示处理器正常返回，不保证响应已发出；应用异常即使转为 500 也报告 `Failed`。接收器可读取 `resourceSnapshot()`，不得阻塞服务或等待自身退出。观察失败不覆盖应用结果，事件可能丢失。事件不携带 URL、头或正文。调用方需同版重编。

### Linux Unix 数据报

`LinuxNetworkEngine.bindUnixDatagram(address, options:)` 绑定同一 Linux 网络宿主中的 `LinuxUnixDatagramSocket`。只允许已命名地址，路径仍由调用方拥有。每个 `send`／`sendTo`／`receiveFrom`／`receive` 处理一条报文；空报文不是 EOF，零容量读取也消耗一条。`UnixDatagram` 分开报告实际源（含 unnamed）、已复制字节、原报文长度和是否截断；`receive(capacity:)` 返回限额内自有的只读前缀。容量上限来自宿主配置；native 仍可拒绝超出该 socket 能力的发送。

`connect(peer:)` 安装内核接收过滤并选择内核默认发送对端。`send` 未连接时拒绝，已连接时不按缓存路径重新解析；`sendTo` 不改变默认对端。`remoteAddress` 是最后成功交付的内核观察；已确认没有副作用的失败保留它，已改变内核选择但无法交付的失败则封闭并退役该端点。收发各占一槽，peer 变更独占二者；`close` 不需要数据额度，不 unlink，等待原生退役。报文操作须在活跃作用域中执行，停止保留本条报文的已确认进度。

若自定义时钟在登记 wake 时同步调用会等待其原请求 pin 的 `close`／`shutdown`，或在清理 wake 时同步等待尚欠该调用的引擎额度，API 在改动关闭状态前拒绝自等；不延迟或伪造原生退役。

### HTTP/1.1 `Expect: 100-continue`

带 `Expect: 100-continue` 且正文非空或分块时，客户端先只写头；收到 `100` 或短等待到期才可打开正文。使用 `Http1ClientRequest(method, continueWait, headers: …, body: …)` 指定正的等待时长，省略时为 1 秒。短等待到期不取消接收，也不延长 `IOOptions` 的截止时间。最终响应先于正文提交时，正文不被打开，响应仍可读取，但该连接在归还时不复用。已接纳的上载没有自动重放。自定义 HTTP 双工能力须能同时挂起一个读和一个写。

在 `Http1ClientRequest(method, timeouts, continueWait: …)` 上可显式用 `NetworkTimeoutPolicy` 限制 `requestWrite` 与 `responseHeaders`。HTTP/1 中，前者从写请求头起算，用同一绝对期限约束之后需要发送的正文；后者从普通上传完成或 `Expect` 请求头提交后起算，跨全部临时响应及软等待，不限制最终响应的正文。阶段期限不延长调用预算；与调用期限相等时仍归调用方。

阶段胜出抛 `Http1StageTimeout`，`stage` 为 `RequestWrite` 或 `ResponseHeaders`。`transferred` 是该阶段的 HTTP 正文进度，不计首部、成帧、TLS 密文或 TCP 字节；响应头失败为零。响应头限额触发时并行上传先退役，再报告其可证实的精确接受前缀 `interruptedUploadBytes`；未进入写入时为 `None`。独立传输超时和取消保留原身份。借用的正文源不关闭；异域正文源不接收派生的写期限，仅接受其取消通知，原调用选项的时钟约束不变。

服务端只在读取正文确实需要从双工传输入读时自动发出 `100`；空读和完全已经缓冲的正文不触发。同一请求的显式 `100` 满足这一条件，`103` 不满足。不读取正文就发最终响应时，不另发 `100`。部分写出的 `100` 会终止连接，请求读取报告零正文进度，实际写前缀保留为下层原因。

### TLS 结束与退役

`TlsSession.read` 在对端发出 `close_notify` 后返回 EOF。此后非空应用写以 `TlsErrorCode.Closed`、零进度拒绝。调用方仍须 `close` 发送本端告警或 `abort` 放弃握手。只有双向关闭完成才报告 `TlsClosureEvidence.CloseNotify`；读取或关闭期间，底层在 TLS 仍需要记录时返回 EOF 则报告 `PeerClosedWithoutCloseNotify`，清理不会把截断改写成主动中止。`closureEvidence` 不证明底层物理资源已退役。

### TLS 外部私钥操作

用 `TlsPrivateKey.external(provider, spkiDer, algorithms, signer, decryptor: …)` 构造引用，再与证书链组成 `TlsLocalIdentity`。有序签名列表须非空、无重复；构造 `TlsLocalIdentity` 时，实际 provider 校验 SPKI 与叶证书一致，不等待拨号或握手。上下文保留该绑定；关闭构造它的引用不会关闭调用方拥有的服务。固定上下文不允许以握手参数替换服务，SNI 使用所选上下文的绑定。`withPkcs8` 不导出外部密钥。

`TlsSignatureRequest.inputBytes()` 返回确切待签字节的独立副本，取代可变数组字段；输入 1～65,536 字节，签名结果 1～16,384 字节。`TlsDecryptionRequest` 只表示 `RSA_RAW`，密文为 1～1,024 字节；`ciphertextBytes()` 返回副本。解密仅用于显式配置 raw RSA、允许 TLS 1.2 且声明 RSA 签名方案的服务器。解密方交还等长的模数块并移交数组所有权；provider 必须同步消费或复制它，随后原数组会被覆盖。填充验证及去除由 provider 负责。

回调在握手所有者任务运行，不持有 provider 或传输锁；`sign` 和 `decrypt` 直接接收原 `IOOptions`。取消不强行停止回调，也不证明借用已归还。提交前观察到停止便拒绝待决操作；提交成功后的停止阻止会话移交，但不撤销已完成的操作。停止类别依 `IOOptions` 的检查优先级。没有停止时，回调的 `Exception` 以 `TlsException(PrivateKeyFailure)` 携带原原因，仓颉 `Error` 原样传播；原生失败保留 `providerStatus`。仅配置签名的 RSA 身份若遇到需要解密的静态 RSA 握手，握手拒绝，不用另一条连接回退。

### HTTP/2 逻辑流与安全装配

TLS 客户端必须显式配置可用的信任策略。省略 `.trust(...)` 或传入 `TlsTrustPolicy.system()` 都不会自动查找系统根。缺少系统信任能力时 `build()` 抛出 `TlsContextException(UnsupportedCapability)`；有能力但缺少快照时，改为在 `build()` 抛出 `MissingTrust`，不再推迟到创建引擎。请传入 `TlsTrustPolicy.systemSnapshot(source)` 或 `TlsTrustPolicy.customRoots(chain)`。服务端验证客户端证书时同样检查系统根快照。证书内容仍由 provider 在创建引擎时验证。

首部字段数超限但能完整解码时，仅以 `PROTOCOL_ERROR` 拒绝相应流，其他流继续使用同一压缩上下文。非法压缩表示、压缩块或解码列表的硬字节上限仍在连接层处理。

源码模式用 `Http2Client(HttpRoute(...))` 打开受池保护的逻辑流，或用 `Http2Connection.client(duplex)` 接管一条已组装的连接。每条流须显式关闭；一次流关闭不转移、不结束仍由兄弟流使用的 TCP。池的 `retire()` 停止借出并允许当前流结束，`close()` 强制收拢剩余所有者。`Http2HealthPolicy` 显式选择；`pollHealth()` 评估一次，不启动后台定时器。

`Http2Connection.awaitReady()` 等待对端首组 SETTINGS 应用且 ACK 已排队。在线路读失败先于首组设置时，它保留原 `IOException`（包括 TLS 告警及原来的进度），不把真实错误改写为普通 `Closed`。调用者取消／到期、已观察到的 GOAWAY 或本地排空仍依原优先级处理；该规则不改变就绪后的逻辑流终结。

`connect(Http2ConnectTarget.Authority("host:port"), …)` 只发送普通 CONNECT 的 `:method` 和 `:authority`；IPv6 端点写作 `[address]:port`。`Extended(url, protocol)` 按 RFC 8441 提交，必须已有对端启用设置；`Http2Client.connect(url, target, …)` 的 `url` 是物理连接源站，扩展目标必须同源。服务端通过 `Http2ServerConfiguration(allowExtendedConnect: true)` 显式开启，明文 `.server` 与 `acceptHttp2Tls` 使用同一配置。

`Http2ConnectResult.Connected` 和 `Rejected` 都持有同一个种类的 `Http2Stream`。前者的 `reader()`、`output()` 和 `endLocalStream()` 操作隧道；后者保留可读响应、正文及 trailers，不可再向请求方向写数据。等待结果使用原 `IOOptions`；移交后每次读写用调用方新给的选项。服务端先提交最终响应头再发送隧道字节，不把 TLS 密文或 HTTP/2 帧头算为明文进度。

`Http2TlsConnector` 只接受经过认证的 `h2`。另一个显式入口 `HttpTlsProtocolSelector` 使用 `TlsClientContext.builder(...).trust(policy).alpn(["h2", "http/1.1"]).optionalAlpnSelection()`，一条 TLS 会话只选择一次，再移交给 `intoHttp1()` 或 `intoHttp2()`。只有未选 ALPN 的成功认证可走 HTTP/1.1；任何告警、身份拒绝或未支持的选值不触发第二次拨号。选配制品见 [AWS-LC 构建与证据](wirestack-tls-native.md)。

服务端用 `oros.http.secure.acceptHttpTls(provider, context, wire)` 接管已接受的双工传输。上下文负责客户端证书策略；一次认证握手后返回已拥有的 `Http11(Http1ServerConnection)` 或尚未启动的 `Http2(Http2Connection)`。设置空的服务端 ALPN 列表即选择传统 HTTP/1.1；非空列表要求实际协商出其中的协议。告警、身份失败及未启用的选值不回退。`acceptHttp2Tls` 保持只接受上下文与实际协商均为 `h2` 的严格契约。

`oros.http.secure.HttpServer(listener, handlers, tls: …)` 成功后接管已绑定监听器并拥有凭据副本，借用显式 TLS provider。省略 TLS 只接纳明文 HTTP/1.1。`serve` 在调用方的 Oros 作用域中运行；无作用域的 `rotateTls`／`close` 使用一个内部作用域执行终结，不得从依赖这次汇合的协议或处理器回调调用。`serve` 保留监听器已经裁定的失败；由并发关闭唤醒时也可能报告 `Closed`，`close` 单独报告终结结果。`maximumConnections` 为 1–4,096，同时计入尚未证实退役的端点。`resourceSnapshot()` 返回连接、运行中处理器及保留凭据代次的计数，不接管任何资源。

`rotateTls(candidate, policy: …)` 先独立验证候选再发布，同一监听器继续工作；成功返回新代次，不表示旧代已退役。优雅替换允许已接受的 TCP 端完成原 TLS 握手，已经接纳的 HTTP 工作可完成，不允许旧连接再接纳交换；H2 使用 GOAWAY。安全替换撤销所有旧代并取消在途处理，不能撤回已认领的线缆写入。保留代次上限为 64。`close()` 停止接纳、撤销会话并汇合受管协议工作；物理退役未确认时不报告成功。

安全装配可用 `TlsConnectRetirement(claimEngine)` 在客户端、固定上下文服务端或 SNI 路由服务端的 TLS 工厂前执行一次有界同步接纳。先校验本次期限和停止；接纳抛出则不创建引擎，已接管的原始双工仍须退役。接纳成功只允许进入工厂，不保证后续握手或公开交付。HTTP/2 外层所有者在发起外部终结前用 `checkRetirementWaitAllowed()` 拒绝自等，用 `retirementConfirmed()` 检查原协议任务及启动已汇合，另检查实际传输的退役凭据。

`Http2ConnectionStateMachine.tryBeginDrain()` 在原状态机仲裁点发起默认 `NO_ERROR` GOAWAY；终态已发布时返回 `None`，不产生帧、不改变原终结结果。需要指定流号、错误码或调试数据时用 `beginDrain`。

`Http2PoolPolicy(outboundLimits: …)` 作用于一个严格或自适应客户端的全部 HTTP/2 连接。`Http2ServerConfiguration(outboundLimits: …)` 在使用 `HttpServer` 时作用于同一监听器的所有代次；直接使用 `Http2ServerAdmission` 时传入同名选项。`Http2OutboundLimits(dataBytes!: UInt64, ordinaryControlBytes!: UInt64, dataBytesPerOwner!: UInt64, maximumOwners!: Int64)` 的客户端默认分别为 119 MiB、1 MiB、32 MiB、8192；监听器默认为 63 MiB、1 MiB、16 MiB、8192。额度为正，单一所有者的 DATA 不得超过总 DATA，DATA 与普通控制额度之和不得溢出 `UInt64`，所有者数量须在 1–65536。

`Http2OutboundLimits(managedData: Some(Http2ManagedDataLimits(receiveBytes: …, bytesPerRoute: …, bytesPerOrigin: …)))` 可配置受管 H2 的接收及双向 DATA 限额。缺省：客户端接收 8,388,480 B、每路由／每源 32／64 MiB；监听器接收 67,107,840 B、每路由／每源 16／32 MiB。三个值必须为正，每源不小于每路由。双向限额不替代原出站、普通控制或连接终结额度。客户端路由为实际直连或选用的 CONNECT 代理；服务端按验证后的 authority，旧代和新代共用额度。接收按整帧 payload（含填充）计费，部分读取仍保留整块；协议流量信用独立。合法且需保留的 DATA 超出接收或双向限额时仅终止该流，返还已计入的线信用；先报告原协议或消息错误，不授权重投。独立 `Http2Connection` 不使用共享账本。

出站 DATA 按含 9 字节帧头的已接纳帧字节收费，直至该写入确实退役。客户端按规范化源站收费，监听器按请求校验后的有效 authority 和接入 scheme 收费；跨连接、跨监听器代次不会重新获得同一所有者的额度。普通控制单独限额，出站容量不足时提交立即报 `Http2WriteQueueFullException`。受保护的有限退役控制不占普通控制额度。上述限额不统计 TLS 密文或 TCP 缓冲区。

经代理或已有清晰路由时，`HttpRoute(..., adaptive: Some(HttpAdaptiveTlsAssembly(provider, context))).selectProtocol(url)` 由路由只获取一次传输，再对原始 HTTPS 源站认证。返回 `HttpAuthenticatedSelection.Http1` 或 `.Http2` 后调用方只移交一次，或直接关闭其 duplex。它不是自动连接池；既有 `HttpClient`／`Http2Client` 不会因配置该选项而改变协议。

`HttpRoute.withResolver(resolver, side: HttpDnsRoute.Origin | HttpDnsRoute.Proxy)` 返回独立路由，原路由以及另一条腿不变。所选腿必须使用 Oros TCP 连接器并与 resolver 同时钟域；代理腿必须已有代理配置。替换直连 HTTPS 的 resolver 时，安全装配必须能在已打开的双工上传输，只在原始源站的认证完成后交付，保留原 TLS 配置。此方法不改变已建客户端或池的配置。

`Http2Client.rotateResolver(resolver, side: …)` 和 `HttpAdaptiveClient.rotateResolver(resolver, side: …)` 在原客户池发布其中一条 DNS 腿。返回同一 `HttpResolverPublication` 形状：新代次及旧腿退役回执；发布后的清理由 `checkCleanup()` 报告。另一腿、TLS 配置、普通 I/O 配额和应用层时钟不变。已开始的旧交换可以完成；未开始的旧代理鉴权结果、等待或重投不切换到新腿，也不使用旧腿开始新传输。旧 H2 从已授权头批次之后优雅排空；自适应 H1 旧连接不回闲池。回执在实际归还旧计划、所有通知、物理和应用租约前保持未完成。本操作不等同 TLS 安全替换。

`HttpClient.rotateResolver(resolver, side: …, options: …)` 在现有 HTTP/1.1 池内优雅发布一条 DNS 路由。新接纳使用新配置；已获启动资格的交换沿用旧配置，旧连接不能回到空闲池。旧连接、未退役开口及已移交 CONNECT／Upgrade 都保留原收费，容量不随代次重置。结果的 `previous` 是被替换路由的退役回执，`checkCleanup()` 单独报告发布后的清理失败。它不改变 TLS 凭据，不等同安全撤销，也不改变同台客户端的另一条腿。

严格 HTTP/1.1 可显式传 `mode: HttpPoolRetirementMode.SecurityReplacement`。替换覆盖同一腿所有仍未退役的前置代，停止池拥有的旧工作；被撤销的正文不能开始新的读取。已经移交的 CONNECT／Upgrade 仍由调用方拥有，退役回执等其真实终结。原停止先于门外通知发布；发布不等于已归还槽位。若同步清理会等待调用线程自己的交换或正文回调，在发布前拒绝。自定义装配若不使用受管拨号／已打开传输接入，池只能拒绝旧结果交付，不能控制其内部拨号或握手。另一条腿、TLS 配置与调用方绝对截止时间不变。此模式尚不适用于 `Http2Client` 或 `HttpAdaptiveClient` 的 DNS 替换。

`HttpClient.requestAttempt(origin, request, options: …)` 只执行一次。失败值保留原异常；只有对应原尝试已确认退役且没有覆盖该归因的清理失败，才附上可证实的阶段。缺少阶段不能作为重试依据。

`HttpClient.request` 和 `requestFollowingRedirects` 可显式传 `retry: Some(HttpRetryPolicy(...))`。默认不重投；尝试数（1–10，含首次）在每个重定向跳分别计数，但继续使用原绝对期限，且不会切到已替换的 DNS 代。默认只允许幂等方法；`ExplicitlySafe` 是调用方对该操作及允许的保留方法重定向的重放保证。两种模式均拒绝重开 one-shot body。HTTP/1.1 重投要求原尝试已退役，并有暂时 DNS／结构化 TCP 建连失败，或请求头、正文写入、响应头阶段明确的 socket 失败或局部阶段到期。请求正文重投从第一个字节重新打开，不从失败偏移续传；已接受的正文与分块帧开销独立计数。`Expect: 100-continue` 必须先汇合原读写；已看到最终头的交换、应用正文生产失败、未分类错误、已交付响应及其后续失败不重投。该入口不改变 H2 流、CONNECT、Upgrade 或低层单次尝试行为。

`Http2Client.request(url, request, options: …, retry: …)` 等待最终响应头后才移交 `Http2Stream`。显式策略在原始 DNS／TCP 建连失败有分类且原槽已归还时可以重试。已经接纳流后，必须是同一流被 GOAWAY 排除、尚无信息或最终响应头，且原发送和逻辑租约均已结算。若排除发生在正文打开前，不调用旧正文工厂；正在借用的正文正常返回后可丢弃尚未写出的内容，清理成功后从头打开新正文。生产者自身的失败及清理失败不授权重投。两类可重投失败共用尝试上限、物理池和原绝对期限。握手／证书／ALPN、代理拒绝、H2 启动失败、普通 RST_STREAM、停止及已移交的流也不授予重投。`openRequest` 仍只开一个由调用方直接管理的流。

HTTP/2 每流最多接收 16 个信息响应，最终头的 `informational` 保留已接收个数。第 17 个在交付最终头前以 `PROTOCOL_ERROR` 重置该流，同一连接的其他流不受影响。`101` 不用于 HTTP/2。

走 HTTP/2 的完整请求只允许一个与 URL 等效的 `Host`，校验后把原值写入 `:authority`，不再发送普通 `Host`；URL 仍用于拨号、SNI 及连接池。`Trailer` 的出站请求声明与入站首部声明必须是逗号分隔的非空字段 token，不可声明路由或成帧字段。入站语义失败只重置该流。

`HttpAdaptiveClient.request(url, request, options: …, retry: …)` 默认一次。显式重投按首次及每个后续尝试的实际协议判定证据；绝对期限、HTTPS 源、认证配置及物理池均不变。新的成功 TLS 协商可以选中同一 offer 的另一个协议（含允许无选值的 HTTP/1.1），但握手／证书／ALPN 拒绝不能触发下一次拨号。仅在原请求的逻辑租约以及按阶段应退役的所有者归还后才尝试重投。

这两个完整请求入口实际使用 HTTP/2 时，也接受 `Http1ClientRequest.timeouts` 的 `requestWrite` 与 `responseHeaders`。写入限额从提交 HEADERS 起，约束确认、正文和打开的发送方向的 END_STREAM。等响应最终头从原调用选项重新收紧，不沿用局部写入截止，也不影响已经移交的响应正文。写入／响应头局部到期返回 `IOException`（`TimedOut`），报告本请求已接受的 DATA 字节，不计帧头或 TLS/TCP 字节。它们不授权重投、不限制物理退役所需时间。低层 `openRequest`／`connect` 仍只接收调用方传入的 `IOOptions`。

`oros.http.secure.HttpTlsRouteProfile.prepareHttp11`、`prepareHttp2` 和 `prepareAdaptive` 要求 provider 提供可选的 `oros.tls.TlsClientContextPreflight.validateClientContext(context: TlsClientContext): Unit`。未实现该接口时，在复制身份前报告 `TlsErrorCode.UnsupportedCapability`；普通 `TlsSession.connect` 不要求此接口。校验候选信任、身份、协议角色和 `TlsSecurityProfile` 时，同步借用上下文，并在正常返回或抛错前释放所有临时资源及借用。不解析、拨号、握手、调用外部签名／解密服务或访问会话票据。失败保留原诊断，只清理由这次准备创建的凭据副本。

每份候选有新的会话代次，不能命中其它代次的 TLS ticket；同一代次仍可复用票据。`pin()` 返回租约；装配在连接发起前及取得传输后、进入 TLS 工厂前均检查原租约。租约失效先于工厂接纳时，不创建引擎，已经取得的传输照常退役。已进入工厂的工作仍持有该代凭据，不由租约释放强行回收。`retire()` 封闭接纳，并重试仍未确认退役的原传输；只有租约、使用和清理均归还才能返回 `true`。provider 和外部签名服务仍由调用方拥有。准备不会隐式替换现有客户端路由。

将 `profile.prepareBinding()` 与只提供受管 TCP 的 `HttpRoute` 一起交给对应角色的 `HttpClient`（HTTP/1.1）、`Http2Client`（严格 H2）或 `HttpAdaptiveClient`。不能混用含既有 TLS 装配的路由。绑定固定凭据代次与角色，只能提交一次；未提交时用 `discard()` 归还预留，不能释放池已接纳的绑定。路由、选项时钟或发布前的自等校验若在接管前拒绝，绑定仍由调用方处置；接管后发布失败由池归还候选。AWS-LC 等提供方仍独立选配。

三种客户端的 `rotateTls(binding, mode: …, options: …)` 在原池发布较新的对应角色绑定。默认优雅：旧连接不再接纳新交换，已获启动资格的旧交换可完成；H2 发 GOAWAY，已接纳的逻辑流仍可读写。安全替换撤销仍保留的所有较老 TLS 代：未进入工厂者不开引擎，已经进入者不得在撤销后提交新 HTTP 请求头或交付响应；仍归池的旧正文不得开始新读取。已经移交的 HTTP/1.1 升级双工仍由接收方关闭。明文 HTTP、明文代理 CONNECT、DNS 代次与连接容量不变。

`HttpTlsPublication` 提供公布的池代次与 `contextVersion`。`checkCleanup()` 报告同步的发布后清理诊断，不撤销已经发生的发布；`previous` 等所选旧代的真实传输终结、租约和凭据绑定归还，`awaitRetired` 可报告该代的迟到清理诊断，不会把失败的清理登记为已退役。终结物理连接不等于归还尚由调用者持有的 H2 视图。

[D-031](../../DECISIONS.md#d-031h2-整池退役回执包含已接纳的-tls-绑定)：严格 H2 和自适应客户端的 `retireGeneration` 停止整个池，不发布后继绑定。优雅模式保留已获授权的 HTTPS 工作使用的绑定；最后一个 TLS 持有者归还后，即可清理绑定，不必等无关的明文连接终结。安全模式也会归还从未打开连接的绑定。整池回执须等现有绑定、物理连接和应用视图实际退役；凭据清理失败时，`isRetired` 保持 `false`，`awaitRetired` 报告原失败。

若装配失败且另有退役失败，`HttpProtocolAcquisitionFailure.primary` 保留装配错误；`checkTransportRetirement()` 和 `checkSecurityRetirement()` 分别重放各自清理失败。对保留的代理拒绝，`HttpProxyConnectException` 仍给出最终状态及正文排空错误，`checkTransportRetirement()` 单独报告传输清理失败。

`TlsServerContext.prepareReplacement(provider)` 使用支持 `TlsServerContextPreflight` 的 provider 检查服务端候选，返回独立的上下文及票据代次。检查不握手、不接受 TCP、不发布配置；失败不改动调用方持有的上下文。

`TlsSession.accept` 的 `retirement` 选项接收一次性 `TlsConnectRetirement`，支持固定或 SNI 路由上下文。成功交付的会话在真正终结前不会给出合并证明；失败也保留独立的 native 与原传输退役事实。`requireCombinedRetirement()` 核对两者；`retryCombinedRetirement()` 只重试仍被保留的原密文传输，不重新调用失败的 native 释放或签名服务。

`HttpsAssembly` 为 HTTP/1 池登记直连 TLS 建立前的原 TCP 所有者。自定义直连安全装配可通过 `HttpGuardedDirectSecuringAssembly` 在握手前交给池核对；不能用逻辑关闭代替物理退役。`HttpPhysicalRetirementRecovery` 只重试此前未确认且仍保留的原所有者，不改写先前终结的诊断。

对从未交付的失败装配，显式 `HttpClient.close()` 可重试尚未退役的原始传输；不会新拨号或重放 TLS 建立。若之前一次关闭已返回错误，重复调用仍重放原错误；物理退役成功后，独立的代次回执会推进。已移交的隧道不参与该清理。

`HttpAdaptiveClient(HttpRoute(…, adaptive: Some(…)), policy: …).request(url, request, options: …)` 显式启用 HTTPS 自适应池。`HttpAdaptiveResponse.Http1` 持有最终 `Http1Response`，`.Http2` 持有已取得最终头的 `Http2Stream`；读完并关闭该响应或流，才归还对应的租约。连接还未选协议或尚未确认退役时，也占同一物理限额。快照的 `availableStreams` 每个可借的空闲 H1 连接计 1。

该请求只尝试一次，普通交换不接受 CONNECT。使用 `Http1MessageBody` 描述任一协议的正文，不能另设 `Content-Length` 或 `Transfer-Encoding`。选定协议的校验先于打开正文；提供已知长度时只读取声明的字节，不探测后缀。零长度仍依正文规则认领，但不读取；未知长度读到 EOF。正文 reader 由调用方持有，不由客户端关闭。H2 上传中，完整应答后的 `RST_STREAM(NO_ERROR)` 结束本地发送并保留应答；其他复位仍是错误。接收方不根据零进度、复位或 ALPN 推断有资格重放请求。

`Http1MessageBody.snapshot(source: ByteView)` 在构造时只复制该视图范围，长度按字节计。复制期间不得并发写入源；返回后可以复用原缓冲区。每次 `open()` 从该私有快照的第一个字节开始，不再次复制正文；可重开不自动授权客户端重投。`bytes(source, ownership: …)` 保持借用、默认一次性；使用不可变字符串视图或需要零复制时可沿用。`MultipartPart(name, bytes: …)` 复制数组，之后修改输入不会改变编码结果。

`MultipartReader.next(options: budget)` 返回的部件在 `close()` 时沿用该预算读到下一处分隔符。单次 `body.read` 的选项只约束该次读取。丢弃期间取消或截止到期会终止解码并关闭自有源。若要直接放弃整个正文，关闭 `MultipartReader`，无需排空。编码流使用 `SystemClock`，不会为查询时钟提前打开部件。

### 双协议流式正文限额与 gzip 总超时（D-056）

`Http1MessageBody.bounded(maximumBytes, open, ownership: …)` 在两协议上都保留未知长度（`length == None`），不把上限写入 `Content-Length`。上限以字节计，`0 <= maximumBytes < Int64.Max`，非法值在打开前抛 `IllegalArgumentException`。默认只打开一次；选 `Replayable` 时工厂须为每次打开提供独立源。源始终借用，读取使用原时钟和停止选项，同一读端并发非空读取报 `Busy(0)`。

达到上限不表示 EOF。下一次非空读取可能等待，最多从源再消费一个字节；实际 EOF 才完成，额外字节不交付，报 `LimitExceeded`。探测失败不再重试，原失败在原因链中。HTTP 发送失败报告已发送的正文前缀，不计探测字节或帧开销。使用者应按消息边界隔离源，不要将下一条消息作为探测输入。额外存储为常数。

`GzipClient(client, Duration.second, buffers: Some(budget))` 对每次请求独立设置一秒总期限。第二个位置参数必须为正，否则抛 `IllegalArgumentException`。从申请缓冲额度前开始，与父截止取早，网络交换、原样透传及解码读取均不重置。缓冲解码仍按检查点报告本次交付的明文数。未读取时不安排自动清理，调用方仍须关闭响应。原构造方式不加期限；独立 `GzipHttp2Policy.attach` 继续使用调用方传入的选项。

### 共享 HTTP 内容缓冲额度（D-040）

创建一个 `HttpBufferBudget(maximumBytes, maximumWaiters: 0)`，把**同一实例**传给 `GzipClient(client, buffers: Some(budget))`、`GzipHttp2Policy(buffers: Some(budget))` 和 `SseSessionPolicy(budget, base: policy)`。可跨客户端共享，默认不启用。新增参数和策略字段要求同版重编。此额度不占用连接、逻辑请求或 HTTP/2 DATA 额度，也不限制应用持有的事件和输出数组。

- `maximumBytes` 为正 `UInt64`，等待上限为 `0..=65536`。`reserve(bytes, clock, options: ...)` 返回 `HttpBufferLease`，调用方用 `finally` 调用 `close()` 归还；并发重复归还只结算一次。零字节、超过总量、非法构造参数或异域截止抛 `IllegalArgumentException`。已有排队者时按 FIFO 等待，不能立即接纳且队满报 `Busy(0)`。取消和到期分别报 `Cancelled(0)` 和 `TimedOut(0)`。时钟回调同步重入同一预算的申请抛 `IllegalStateException`。等待者退出最坏线性移除；不要持有释放所需的资源再阻塞申请。
- `snapshot()` 在锁内一次读取 `reservedBytes`、`highWaterBytes`、`waiting`、`isClosed`。由预算所有者调用 `close()` 幂等封存；等待者和新申请报 `Closed(0)`，已发租约仍有效。关闭单个客户端不会封存共享预算。
- HTTP/1 gzip 在非 HEAD 请求发出前预留 `GzipLimits.maximumRetainedBytes`，不解码时立即归还；HTTP/2 在接收最终响应头后只为需解码的流申请。SSE 首次拉取正文前申请 `SseLimits.maximumRetainedBytes + readBufferBytes`，HTTP/1 在发出首个请求前申请，重连和退避保留一份。已打开的 HTTP/2 流被拒绝时只退役该流。解码结束、失败或关闭时先释放编解码缓冲，再归还额度；终态游标和重试元数据不计入。裸解码器和独立 `SseEventReader` 不自动申请。

### SSE 续传游标

`SseDecoder`、`SseEventReader` 和两种会话的 `lastEventId` 在事件块结束空行才更新。
同块取最后一个不含 NUL 的 `id`，无有效 ID 时继承原值。单独推进用 `id: 2\n\n`，清空用 `id:\n\n`，
两者不派发消息；`data:\n\n` 则派发空消息。合法 `retry` 行立即生效。
旧版会保留残块中已读完的 ID；现在 EOF 丢弃残块，可重试的读失败也只提交已验证前缀中的完整块。

`SseSession.oneShot` 不重投。启用重连的 `eventSource` 用已提交值发 `Last-Event-ID`，空值省略；
已提交值不满足首部限制时可在下一次 GET 前报 `InvalidMetadata`。请选用可无损写入首部的 ID，避免首尾空白。
游标在解析时提交，即使随后取消阻止事件返回，也不代表应用已处理消息。

### HTTP/2 内容与 WebSocket

`SseHttp2Session.resumeFields(lastEventId: …)` 生成 `Accept` 和可选的 `Last-Event-ID`；调用方用它打开不带正文的 GET，再用 `SseHttp2Session.attach(stream, lastEventId: …)` 移交一个逻辑流。干净 EOF 和 `204` 先归还流，再公布终态。H2 不自动重投；手动续传时将同一个已提交游标传给上述两个入口，使新流无 ID 的事件继承该值。

`SseWriter.sendHttp2Response(connection, stream, …)` 与 HTTP/1.1 共用有界生产者。服务端须先认领请求并消费完其正文；提交最终 HEADERS 后只移交这一条逻辑流。HEAD 只发最终头，不打开 SSE 正文。对端复位会唤醒正在等待下一事件的发送者，只终结这条流。正常返回时结束帧已写入；结束帧失败保留原始原因和此前已写正文的精确字节数，不计帧头。`sendHttp2StreamingResponse` 是通用入口，借用 `DirectReader` 而不关闭它；最终头提交前拒绝不会移交原流。

`WebSocketUrl.parse` 接受 1–8192 个原始 ASCII 字节的 `ws`／`wss` URL；拒绝 userinfo、片段、非法目标及非规范数值地址。`host` 为不带 IPv6 括号的小写主机；`authority` 保留 IPv6 括号和显式端口（含 80／443）。`toString()` 原样保留路径转义和查询。`WebSocketHandshakeRequest(url, …)` 在 H1 `Host`、转发代理的 absolute-form 和 H2 `:authority` 使用这个 authority；TCP、TLS 和连接池仍使用 `url.origin`。从普通 `HttpOrigin` 构建握手时沿用普通 HTTP authority。

`connectWebSocket(connectionOrClient, request, crypto, …)` 通过启用 RFC 8441 的现有 H2 连接或池创建一个逻辑所有者；未协商能力不回退 HTTP/1.1。`Http2WebSocketResult.Rejected` 保留非 2xx 的可读正文和 trailers；成功变体只公开 `WebSocketSession`。客户端随机源只用于掩码，不生成 HTTP/1.1 key 或摘要。服务端先 `acceptRequest()`，应用检查源站与身份政策，再 `acceptWebSocket(connection, stream, …)`；只可选择客户端明确提供的子协议，不协商压缩。优雅 Close 等双方的 END_STREAM 后释放该流；直接 abort 或等待停止取消该逻辑流。

`Http2PoolPolicy.connectionLifetime` 从取得物理槽位起算，不因复用重置。达到期限后不再分配新流；现有流可继续使用，最后一个租约归还时发起回收。若关闭在排空期间被取消，尚未退役的连接仍占物理槽，后续获取或显式关闭负责回收。

`WebSocketSession` 每个方向允许一个活动操作和一个等待者。等待者取消或到期只撤销自己的等待，不中止活动操作；同方向第三个请求立即得到 `CapacityExceeded`。活动传输因调用方停止而失败时返回 `ContextStopped`；若本地关闭先取得终结权，则返回 `Closed`。两者都通过 `cause` 保留底层 `IOException` 及其进度。

### 处理器异常和文件重放（D-038）

文件获取、读取及关闭可能等待 I/O，应在 `spawnScoped` 中执行。

`oros.http.secure.HttpServerHandlers(http1, http2)` 默认传播异常。显式指定 `http1Failure: Http1HandlerFailure.Respond500` 时，HTTP/1 处理器的普通应用异常改为固定的 `500 Internal Server Error`、`Content-Length: 0`、`Connection: close`；不返回异常文本，不接收下一个请求。`Propagate` 保持原策略。I/O、HTTP/1 解析、分帧、分块、装配异常和 `Error` 不转换；停止、代次撤销和发送失败仍按原协议处理。HTTP/2 不受影响。

`oros.http.HttpFileBody(root, path, maximumBytes: limit, options: budget)` 借用 `HttpFileRoot`，只接受安全相对路径和非负字节上限。构造时开关一次文件取得 `length`，不读取内容；负数抛 `IllegalArgumentException`，路径和上限拒绝分别为 `HttpFileException` 的 `UnsafeName` 和 `TooLarge`。每次 `open(options: budget)` 独立重开并返回调用方必须关闭的 `HttpFileStream`，最多读 `length` 字节。上限内长度改变抛 `InvalidData(0)`。同长度替换不能被识别，调用方必须保证文件稳定。

`file.withBody({ body => … }, options: budget)` 在同步回调内提供可重放的 `Http1MessageBody`，可用于 HTTP/1、HTTP/2 和自适应请求。按顺序使用，在回调内释放响应；每次重开前和退出时关闭前一条流。回调失败优先于清理失败。不得并发打开、保留读者或带出描述符，作用域结束后再打开抛 `IllegalStateException`。文件打开使用显式传入的预算，不自动继承协议阶段上限；重放能力不隐式启用重试。示例见 `tests/interop/websocket/src/file_replay.cj`。

### HTTP/1.1 文件服务与 WebSocket 服务端握手

`HttpFileHandler` 的 `maximumBytes` 限制单个文件的字节数，不包括 multipart 头和分隔符。上传的整个请求正文另受 `maximumBytes + maximumHeaderBytes × maximumParts + 4096` 限制，构造时拒绝总量溢出。声明长度或流式读取超限返回 `413`，不发布暂存文件。

`HttpFileHandler(mode, root, …)` 只有 `sendResponse(connection, request, options:) -> Http1Release` 这一个应答入口：处理器不返回响应值，因为下载会打开一条活的读流。连接按**请求身份**认领待答请求，然后在同一个 exchange lease 内先 `prepare`（获取文件、必要时读完上传正文），再写最终响应，最后 `retire` 读流；因此打开的流不会逃出处理器，也不需要第二次预留。上传首个正文读触发同线程 `100 Continue`，与最终正文开场走同一条既有规则。

`Content-Length` 只由连接写入：下载把长度放进 `Http1MessageBody`，`201`／`400`／`404`／`405`／`413` 无正文，字段各出现一次。`HttpFileReader.content` 类型是 `HttpFileStream <: DirectReader & DirectResource`，所以拿到流的人一定能关闭它。`HttpFileRoot.openRead`／`beginUpload` 与 `HttpFileUpload.commit` 都接受 `options!`，用交换预算发起获取与提交；`abort()` 在成功发布后是无操作。

Linux 选配：先用 `LinuxEngine.openDirectory(path)` 或 `LinuxCombined.openDirectory(path)` 打开可信配置目录，再把返回的 `LinuxDirectory` 交给 `LinuxHttpFileRoot(directory)`。显式为根、下载和 HTTP 流预留至少三个绑定；客户端和服务端若共用这一宿主，也要为客户端流预留一个绑定。`LinuxNetworkEngine(combined: …)` 借用组合宿主，先关闭网络获取引擎，再关闭组合宿主。配置根目录时会执行文件系统调用，不应置于请求热路径。

`LinuxDirectory.openRead(relativePath, maximumBytes, options:)` 在 Oros 作用域内接纳普通文件操作，返回只含顺序读与终结的外观及打开时的字节长度。解析不跟随符号链接，拒绝超界和非普通文件；增长不扩大已声明长度，提前 EOF 报 `UnexpectedEof`。关闭根拒绝新获取并在真实租约释放后归还目录描述符，不终结已交付的读流或已独立暂存的上传。

`LinuxDirectory.close()` 等待文件 dispatcher 观察到根退役；作用域外的调用会建立自己的作用域。该 dispatcher 调用 `WakeToken.cancelWake()` 时，同一线程发起依赖自身退休的根关闭会在封存之前抛出 `IllegalStateException`；外部调用仍可正常关闭。

使用文件服务时显式依赖 `oros_linux_http_files`，链接 ABI 2 的 `liboros_http_files_native.a` 及同一发行批次的 Linux provider。挂在依赖闭包上的选择为 `--cfg=orosProcess=disabled,orosHttpFiles=enabled`；若同时使用进程则将 `orosProcess` 设为 `enabled`。纯 `oros.http` 不需要这些制品。

对选配的 Linux 文件上传，同一个 staging 句柄一次只接纳一个 `write` 或 `commit`；在开放状态下的竞争调用立即返回 `Busy(0)`。`abort()` 封存新调用，等待在途动作及实际清理。已接纳的提交如果发布成功，之后的中止不删除已发布文件。

`acceptWebSocket(connection, request, crypto, subProtocol: …)` 接受一条 H1 `Upgrade: websocket` 请求，整个握手是一次**按请求身份**认领的事务：在任何响应字节之前依序检查方法恰为 `GET`、版本恰为 `HTTP/1.1`、`Upgrade` 为 `websocket`、无请求正文、唯一的 `Sec-WebSocket-Version: 13`、唯一的规范 `Sec-WebSocket-Key`，并在此阶段完成 accept-key 摘要与子协议选择。因此一个过期或外来 head 不会产出带别人 key 的 `101`，也不会把 `400`／`426` 发给另一个请求；`101` 写失败前不会遗留半截应答。客户端合法提出的 `Sec-WebSocket-Extensions` **提议**被忽略（RFC 6455 §9.1：服务端只是不选择它），本实现从不选择扩展；对端在响应里带回扩展字段则属违规。要求客户端未提供的子协议是调用方错误，抛异常且不写字节。成功时连接被 detach，升级后的 duplex 归返回的 `WebSocketSession`；若会话构造在该点之后失败，该 duplex 被中止而不是泄漏。应用自己负责源站与身份政策；本入口不做鉴权。

### HTTP/2 显式 Push

默认不启用。服务端用 `Http2ServerConfiguration(allowPush: true)`，且对端必须允许；`pushHttp2(connection, parent, url, …)` 在已认领且仍可发送的非 CONNECT 父流上发布同源无正文 GET。`Http2OutgoingPush` 只拥有子流的响应发送方向；先 `sendHead`，再写正文并 `finish()` 或显式关闭。父流结束不会自动结束已发布的子流。

直接客户端用 `Http2Connection.client(duplex, pushReception: Some(Http2PushReception(...)))`。`Http2Stream.pushes` 是请求独立的 `Http2PushSource`；逐项校验同源 GET 后，只在 `receive()` 的调用任务上运行策略，同一时刻只允许一个接收者。`receive()` 等最终头，受独立头部等待上限、调用预算和原请求绝对预算限制。关源只拒绝未接管的 offer；`Http2ReceivedPush` 是需单独关闭的只读响应，读取继续沿用原请求停止和绝对期限。普通池暂不提供自动 Push 接纳。每连接承诺总量、每请求累计承诺和待领 offer 分别有界。

### 同步转换与结构化数据

- [编码流](encoding-streams.md)：Hex、Base64、Percent、Form 均有 `Reader` → `Writer` 的双向增量入口；不会替调用方关闭端点。限额以字节计；短写只补未接受的部分。
- [JSON 与格式中立映射](#json-与格式中立映射)通过 `Reader`／`Writer` 解析或写出限额内的 JSON 文档，可使用显式字段策略绑定应用类型。
- `oros.csv.parse` 与 `render` 使用同一个 `Options.limits`：`maxItems` 限制记录行数（非空且有标题时包含标题行）；`maxTextBytes` 限制每个字段解码后的 UTF-8 字节数，标题字段亦同。引号转义与行结束符不计入字段预算；不是整份文档的字节上限。超限抛出 `CsvError`，`problem` 为 `LimitExceeded`。
- `oros.toml.render(value, limits: ..., maxOutputBytes: ...)` 接受记录根，支持文本、整数、布尔、嵌套数组及子表，不表示 `null` 或数组中的表。根深度为零，单键／字符串按解码后 UTF-8 字节计；超预算为 `LimitError`，不支持的形状为 `TomlRenderError`。这是有界整文档输出，不是流式 writer。注释和原始拼写不往返。
- `oros.cli.Command.subcommand` 声明分支，选项和位置参数归属叶节点。`parse(root, argv)` 不含程序名；`commandPath()` 返回选中路径。`complete(root, tokens, prefix: "--format=j", maxCandidates: 64)` 接收已完成的参数与当前词，不调用 shell；提示值不是有效值白名单。
- `usage(program, command)` 从运行时的 `Command` 声明生成用法文本；不需要宏，不是 `cli.deriving`。
- `oros.config.resolve` 按传入的来源顺序选择第一个值，并保留后续来源。记录按点路径展平，数组是叶值。同源的两个叶子若产生同一键，或记录图包含回边，抛 `ConfigError`；在不同路径复用无环子树是合法的。`keys()` 返回按字典序排列的独立数组。

同版外部消费示例：`examples/{encoding_stream,json_stream,tools,sync,linux_file}`。源码模式请在各示例目录用指定 SDK 执行 `cjpm run`；Linux 示例还需设置 `OROS_NATIVE_DIR`。这些示例验证不同的公开入口，不能用其中一个替代整库资格。

### JSON 与格式中立映射

本节数字扩展是 [D-018](../../DECISIONS.md#d-018json-保留合法十进制数字的原字面) 的目标契约，交付状态见 [Y01–Y08](../engineering/PROGRESS.md#yjson-独立恢复点)。首版归档仍使用原整数剖面。

| `oros.json` 入口 | 用途 |
|---|---|
| `parse(text, limits: Limits())`、`parseFrom(reader, limits: Limits())` | 读取一份完整的 JSON 文档，返回 `oros.serialization.Value`。流入口从当前位置开始，校验到 EOF；可能预读，不保证保留下一文档的起始位置。 |
| `render(value, limits: Limits(), indent: 0)`、`renderTo(value, to: writer, limits: Limits(), indent: 0)` | 按对象插入顺序生成 JSON。`indent` 为每层空格数，`0` 表示紧凑，负值非法。流入口增量写出 UTF-8，不生成整份输出字符串。 |
| `JsonFormat(limits: Limits(), indent: 0)` | 实现 `StreamDecoder.decode(from: Reader): Value` 与 `StreamEncoder.encode(value: Value, to!: Writer): Unit`。同一组 `limits` 用于读和写。 |

- **限额**：`Limits()` 默认允许 64 层容器、100,000 个对象成员及数组元素（全树合计，不计根值）、每个键或字符串 1 MiB 的解码后 UTF-8 字节。根对象／数组深度为 1，空容器也计入。`maxNumberBytes` 默认 1 MiB，含符号、点及整个指数，对读取及输出的两种数字分支适用；`maxInputBytes` 默认 `Int64.Max`，限制 Value 文档输入。`maxNumericConversionDigits` 默认 4096，限制一次需要大数的显式转换。新增参数必须为正。超限抛 `LimitError`，`limit` 分别为 `"depth"`、`"items"`、`"text"`、`"number"`、`"input"` 或 `"numeric-conversion"`。
- **解析错误**：拒绝非法 UTF-8、解码后重复键、尾随非空白字符和非法数字语法，如 `01`、`1.`、`1e+`。`JsonError.position` 是从文档起点算的零基字节偏移；`line` 和 `column` 从 1 开始，列按字节计，LF 换行。源可能已预读过错误的位置。
- **输入形状与 I/O**：调用期间不要修改传给渲染器的数组或对象。复用不形成环的容器会逐处写出。有环的输入不能写成 JSON 树：遍历遇到同一路径上的同一对象或数组节点抛 `JsonShapeError`。渲染先检查形状与限额，再写任何字节。流入口不关闭端点、不 flush 目标；底层 I/O 异常原样传播，写入失败可能留下已接受的前缀。

**错误先后。** `parse`／`parseFrom` 在第二个已解码的键处立即拒绝重复，不再读它的冒号或后续值。类型化内存与 DOM 内存入口保留各自的预检先后：后续非法语法、UTF-8 或预检限额仍可先于重复键报告。差异是诊断策略；预检、内存和流共享 JSON 文法。

类型化快速解码字符串列表时，元素读取错误的 `JsonException.path` 包含零基下标，例如 `/tags/1`。快速语义 reader 的重复键路径使用解码后的字段名，并按 RFC 6901 转义 `~` 和 `/`。

数字扫描先判已经观察到且仍在文档输入预算内的非法字节，再为合法续接字节计数字预算。`maxNumberBytes: 1` 时 `01` 报语法错误，`1.` 因合法的点超出预算而先报 `"number"`。文档输入上限处只探测是否还有字节，不把超额字节交给词法分析；两种字节上限都为 1 时 `12` 报 `"input"`。为判定数字结束或文档 EOF 所需的读若失败，传播原 I/O 异常，不虚构 EOF。

类型化流入口和 `JsonDirectWriter.finish()` 只发送 JSON 自有缓冲中的字节，不调用借用目标的 `flush()`。需刷新或关闭端点时由调用方处理。

类型化入口使用 `oros.json.Json.fromJson`、`Json.toJson`、`Json.writeJson`；`Json.parseDocument` 取得紧凑文档。内存输入使用 `BytesReader(ByteView(textOrBytes))`，其中字节数组为借用，读取期间不得修改。内存输出使用 `MemoryStream()`：`toArray()` 取得独立副本，`takeBytes()` 移交内容并清空流，需要文本时用 `String.fromUtf8` 解码。

从旧版迁移时，以 `Json` 替换 `YJson`，以 `JsonNativeAccel` 替换 `YJsonNativeAccel`。同版重编译消费方、宏及原生后端，不混用旧 `.cjo` 或已展开代码。`@Json` 字面量宏、`parse`／`parseFrom` 和 `render`／`renderTo` 名称不变。若同一源文件显式或通过 `oros.json.*` 导入了 `Json` 类型，写 `import oros_json_macros.Json as JsonLiteral`，以 `@JsonLiteral(...)` 调用字面量宏。

`42`、`9007199254740993` 和 `Int64` 两端返回 `Integer(Int64)`；纯整数 `-0` 返回 `Integer(0)`。超出 `Int64` 的整数，以及含小数点或指数的数（如 `1.00`、`-0.0`、`1E+003`），返回 `Number(ExactNumber)`。`ExactNumber(text, limits: ...)` 接受不含空白的完整 ASCII JSON 数字；非法字面抛 `IllegalArgumentException`。`numberText` 与渲染保留 `Number` 的原拼写。

`ExactNumber.isIntegral`、`compare` 按数学值判断，不依赖浮点转换或展开指数；`1`、`1.0`、`1e0` 数值相同。`Value.asInteger()`／`asNumber()` 分别只拆一个分支。两种数值分支均可用 `toInt64Exact()`、`toUInt64Exact()`、`toBigIntExact(limits: ...)`、`toDecimalExact(limits: ...)` 和 `toFloat64()`；其他类型抛 `TypeError`。整数转换遇到非整数抛 `TypeError`，目标无法精确容纳时抛 `OverflowException`；BigInt 与 Decimal 还先检查转换预算。只有显式浮点转换允许舍入，保留有限值和下溢的有符号零，溢出拒绝无穷大。

`ExactNumber.toFloat32()` 与 `toFloat64()` 各自直接舍入到目标宽度，恰在中点时取偶数；`toFloat32()` 不经过 binary64。生成的格式中立浮点字段使用对应宽度。

`oros.config.integer`／`integerOr` 维持严格整数读取；`bigInteger`／`decimal` 接受两种数值分支。缺键与存在但不合法分开，转换诊断带键和来源。TOML 渲染可把 `Number` 写为数学值等同且能装入 `Int64` 的整数（`1.00` → `1`）；分数或超范围抛 `TomlRenderError`。CSV 单元格仍是 `Text`，不会把 `001` 自动转成数字；由显式 `ValueMapping` 决定转换。

构造数组值请使用 `oros.serialization.arrayOf(items)`；`asArray()` 返回标准 `Array<Value>`，不复制元素。直接构造 `Value.ArrayValue` 时参数为 `ValueArray(items)`；模式匹配 `Value.ArrayValue(node)` 后通过 `node.items` 访问同一数组。每个数组节点有独立身份，底层数组切片重叠不等于成环。

从实验版本迁移时，请用同一发行包中的 `.cjo`、共享库、托管源码及原生归档重建应用。数组枚举负载的 ABI 已变化，不能保留旧二进制只替换 `.so`。Linux 文件打开的原生入口也改名为 `ol_file_open_status`，旧两参数入口不能绑定到包含 errno 出参的新签名。

`oros.serialization` 的 `StreamDecoder`／`StreamEncoder` 借用字节端点，格式自行定义文档边界、语法和错误。实现 `ValueMapping<T>.fromValue`／`toValue` 后，可用 `decodeMapped(reader, decoder, mapping)` 和 `encodeMapped(value, to: writer, encoder: encoder, mapping: mapping)` 组合格式与应用映射，无需派生宏。

用 `Field<T>(name, decode, encode, defaultValue: ...)` 声明文档中的字段名。`read(map)` 仅在该名称缺失时调用 `Some({ => ... })` 中的默认值函数；未提供默认值则抛 `MissingFieldError`，其 `name` 为缺失的字段名。显式 `null` 仍交给 `decode`。`write(map, value)` 总是以该名称写出编码结果，包括与默认值相同的显式值。可运行示例见 [`examples/json_stream`](../../examples/json_stream/src/main.cj)。

`JsonReader.peekKind()` 须在合法值起点调用，对象中须先读取字段名；不要依赖它校验读取状态。它可以跳过并计入值前空白，但不消费值或预扣节点额度。重复查看再读取仍得到同一值。`ValueCodec` 直接读写 `Value`；`toValue(JsonValueView, limits: ...)` 和 `toJsonNode(Value, limits: ...)` 才构造另一种表示。自定义 reader 需实现 `peekKind()` 并重新编译。默认 `JsonDocument` 由 GC 管理；高级后端的关闭契约和支持范围另列。

### 移交已有描述符 adopt 与 adoptStream

`LinuxStreamEngine.adopt(fd: Int32, capabilities: CapabilitySet)` 走独立宿主，`LinuxCombined.adoptStream(fd, capabilities)` 走与文件共享的宿主；两者装配调用方已打开的描述符，只有成功才转移所有权。需要明确的 Internet TCP 类型与 TCP 选项契约时，分别使用两者的 `adoptTcp`；普通 `adopt`／`adoptStream` 本身不建立连接。

**支持的端点。** 只有两类：已 `connect`／`accept` 完成的 TCP 连接用双工剖面；OS pipe 的真实读端用只读剖面、真实写端用只写剖面。`socketpair(AF_UNIX, SOCK_STREAM)` 是资格夹具，不是公开支持范围。

**调用前置。**

- 调用方须独占这个打开文件描述（open file description）。不得留有 `dup`、`fork` 继承等仍打开的别名，即使它们暂时闲置；不得把同一个 fd 交给多个所有者。
- 用完整剖面声明能力：`operations` 必须**恰好**是 `CapabilitySet.StreamReadOperations`、`StreamWriteOperations` 或 `StreamDuplexOperations` 之一。多一位（如 `Seek`）、缺半关闭或只声明 `Close` 都是参数错误；剖面还必须与端点方向一致。
- `maxPayloadBytes > 0`，且装入 native 请求开销后仍放得进本方向预留：单向用整个 `maxNativeBytes`；双工读用 `floor(maxNativeBytes / 2)`，写用其余量。放不下按参数错误拒绝，不伪报 `Busy`。
- 描述符必须能被 `fcntl(F_GETFL)` 查询；套接字关闭不允许等对端，因此要禁用 `SO_LINGER` 或令 `l_linger = 0`。
- 装配会校验 fd 可用、`SO_LINGER`、能力掩码和容量，**不会**核实 TCP 已连接或 pipe 方向与剖面相符。不支持的端点可能装配成功，也不保证在首次 I/O 时被拒绝。
- 驱动原地使用这个 fd，不调用 `dup`。装配会设置 `O_NONBLOCK`；这是打开文件描述的状态，别名也会看到变化。`close(fd)` 只释放该编号，其他别名仍有效，可能让 pipe 写端继续存活、推迟读端 EOF。

**成功、失败与关闭分工。**

- 返回 `StreamViews` 前失败：fd 仍归调用方；已准备的绑定回滚标志，不关闭原 fd。调用方可在纠正配置后重试，或自行关闭。成功返回后，原所有者不得再读写、改 flags 或关闭这个编号，避免误关后来复用该编号的资源。
- 成功返回即所有权转移：由 `views.async.close(options:)`／`abort()`（或 `views.direct` 的同名成员）关闭，恰好一次；也可以在引擎级 `shutdown()` 中随绑定收尾一并终结。
- 无效能力掩码、方向预算放不下、负 fd 或启用了非零时间的 linger 均为 `IllegalArgumentException`。已关闭且未被复用的非负 fd 报 `IOException`，`kind` 为 `Other`、`transferred` 为 0、`nativeStatus` 为 `EBADF`（9）。绑定槽已满与宿主停止接纳分别报 `Busy(0)`、`Closed(0)`；不要根据装配是否成功推断端点类型。
- `StreamViews` 的方向存在性由剖面决定：只读端没有 `writer`，只写端没有 `reader`，不是运行时探测。一个绑定只装配一个资源，同一绑定不能重复 `attach`。

## 插入保序映射（D-060）

> 实现与单测位于 [`src/core/src/collection/`](../../src/core/src/collection/linked_hash_map.cj)，独立外部示例见 [`examples/collection`](../../examples/collection/src/main.cj)，Daily 消费见 [`collection-values`](../../tests/consumer/src/collection_values.cj)；支持基线与验收边界见 [SUPPORT.md](../../SUPPORT.md)、[PROGRESS.md](../engineering/PROGRESS.md) 与 [设计说明](collection.md)。`LinkedHashSet`、`Vector` 及 `C3`/`C4` 其余容器与 `oros.algorithm` 增量已由 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5) 完成实现与 C5 验收，并由 [D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库) 补充受控 `@Frozen`（仅 `BitSet`/`BoundedDeque<T>`）及零 `@Frozen` 具体 `Int64*` 容器与 `String` 算法重载（见下节；经 `D-063` 独立复审后 C1–C5 `103/103 pass`、`0 partial`、`0 stale`；`COLL-D063-*` `10/10 pass`；`D-063` `-O2` 实测 `0.556×–1.570×`）。

`oros.collection.LinkedHashMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K>` 按首次插入顺序保存唯一键，位于纯库模块 `oros`，不依赖原生后端、后台任务或 `oros.testing`。不实现 `std.collection.Map<K, V>`（不提供活动键/值视图或可变条目视图）。

- **构造与容量**：`LinkedHashMap<K, V>(maxSize: Int64)` 显式限定最大不同键数，允许 `0`，负数抛 `IllegalArgumentException`；构造时不按 `maxSize` 预分配。只读属性 `size: Int64`、`maxSize: Int64`、`isEmpty: Bool` 均为常数时间，满足 `0 <= size <= maxSize`；这三项常数只读属性不受重入拦截，在回调中读取始终返回已提交稳定值且不抛 `IllegalStateException`。
- **键要求与重入**：键的 `hashCode()` 与 `==` 在表存续期间须稳定、符合等价关系、相等键散列一致。不要在回调中修改本容器。键散列与相等比较仍须遵守 D-060 的不抛错要求。按 D-074，不保证调用次数、顺序或在哪一次抛错；若回调意外抛错，原失败透传，容器内容、顺序和迭代资格不变。修改操作（`put`、`remove`，含来自键回调的重入）期间重入本容器任何读写、`clear()`、位置读、快照、`iterator()` 或对既有尚有效迭代器的 `next()`，以及查找操作（`get`、`contains`）期间重入修改操作（`put`、`remove`、`clear()`），均抛 `IllegalStateException`；查找操作期间允许嵌套只读入口（`get`、`contains`、`keyAt`、`valueAt`、`keys`、`toArray`、`iterator`、`next`）。重入校验优先于空表早退、下标越界检查与容量上限检查；所有操作在 `try/finally` 中对 `Exception` 与 `Error` 恢复状态，离开后表恢复可用。
- **读写与顺序语义**：
  - `contains(key: K): Bool` 与 `get(key: K): Option<V>` 为预期常数时间，不改变顺序、不使迭代器失效。空表（经重入检查后）直接返回 `false`／`None`，不调用键回调。值类型为 `Option<U>` 时，已存 `None` 返回 `Some(None)`，键缺失返回 `None`。
  - `put(key: K, value: V): Option<V>`：在重入检查后，若 `maxSize == 0` 直接抛 `IllegalStateException`（不调用键回调、不分配）。否则若键已存在，保留原插入位置与最初键对象身份，仅替换为新值并返回 `Some(oldValue)`（满表亦允许）；若键不存在且 `size == maxSize`，抛 `IllegalStateException` 且不改动内容；否则先完成键回调和扩容，再提交索引、顺序和大小，返回 `None`。查找或索引写入失败（含 `OutOfMemoryError`）时原失败透传，表内容、位置、内部顺序容量、大小与旧迭代器保持不变。预期摊销 `O(1)`。
  - `remove(key: K): Option<V>`：存在时通过单次哈希移除并向前移动后缀、解除尾槽与条目的强引用，返回 `Some(oldValue)`；重插原键时采用新键对象并排到末尾。空表或不存在返回 `None` 且不失效迭代器。耗时 `O(n)`，不重算后缀键散列或比较。
  - `clear(): Unit`：先检查重入；空表直接返回，零分配且不失效迭代器。`Int64` 键值对清零活槽并保留容量。其余实例非空时先构造一个新的空内部哈希索引（常数小分配）；若此处发生 `OutOfMemoryError` 等失败，原映射内容、位置、大小与旧迭代器保持完全不变且可继续使用。新空索引就绪后再替换索引并释放键值强引用、保留顺序表容量，整体耗时 `O(n)`、不随历史桶容量重分配。
- **位置访问、快照与迭代**：
  - `keyAt(index: Int64): K` 与 `valueAt(index: Int64): V` 先检查重入，再按零基插入位置常数时间返回键或值；`index < 0 || index >= size` 抛 `IndexOutOfBoundsException`。
  - `keys(): Array<K>` 与 `toArray(): Array<(K, V)>` 先检查重入，返回按插入顺序排列的独立数组快照（`O(n)`），不深复制引用元素，改写返回数组不影响映射。
  - `iterator(): Iterator<(K, V)>` 先检查重入，借用当前映射按插入顺序产出 `(K, V)`，不复制底层表；已结束或已失效的迭代器立即断开对整个容器及条目的强引用。仅在成功新增、替换（即使值相等）、实际删除或非空 `clear()` 时，令此前尚未返回 `None` 的迭代器在下次 `next()` 抛 `std.collection.ConcurrentModificationException`（此后再次调用 `next()` 仍抛该异常）；已返回 `None` 的迭代器保持结束（即使在修改或回调期间也直接返回 `None`）。在修改回调期间调用尚有效的旧迭代器 `next()` 抛 `IllegalStateException`。查询、无变化删除、空表清空及提交前失败均不使旧迭代器失效。
- **所有权与并发**：不负责关闭元素值；非线程安全，并发共享须由调用方外部同步；不定义容器内容的 `==`、`!=`、`hashCode` 或访问顺序重排。独立消费与三路 OOM 对照示例见 [`examples/collection`](../../examples/collection/src/main.cj)。

## 集合容器与算法增量（D-061）

> 依据 [D-061](../../DECISIONS.md#d-061强制立项-collection-专项-c1-c5)、[D-062](../../DECISIONS.md#d-062接受最新-130-cjnative-daily-sdk) 与冻结规范 [Rev 4](collection-c1-c5-design.md)。已在 Linux x86_64 GNU、Daily `1.3.0-alpha.15 (cjnative)` 完成纯库静态与重定位 `combined`（`liboros.so`）消费、负编译、20 路径 `8MB`/`128MB` OOM 验收及独立 NUMA 服务器 `pyperf 2.9.0 --rigorous` 采样（[C5 证据](../../evidence/p2/p2-01-collection-c5/acceptance.tsv)与 [D-063 复审快照](../../evidence/p2/p2-01-collection-d063/acceptance.tsv)，经 `CodeRevD063R2` `PASS` 与 `AcceptRevD063R2` `ACCEPTED_WITH_NOTES` 复审后 **C1–C5 `103/103 pass`、`0 partial`；`COLL-D063-*` `10/10 pass`**；2026-12-24 整进程较标准基线慢 `1.85×–12.26×`，2026-12-26 `D-063` 复测 `0.556×–1.570×`，已依 `D-063` Round 3 严格同版本补测与 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md) 收口门槛转为 `pass`，详见 [perf-notes.md](../../evidence/p2/p2-01-collection-c5/perf-notes.md)、[perf-pyperf-summary.tsv](../../evidence/p2/p2-01-collection-c5/perf-pyperf-summary.tsv) 与 [perf-inproc.tsv](../../evidence/p2/p2-01-collection-c5/perf-inproc.tsv)）。

**共同契约（`oros.collection` 新增 8 个容器）。**
- **依赖与表面**：位于纯库模块 `core`，仅依赖标准库（含 `std.ref.WeakRef`），零 Oros 生产依赖、零 native/后台任务/`oros.testing`；**不实现** `std.collection.{List,Set,Map}`，**不定义**容器内容 `==`/`!=`/`hashCode`；`nextOrderCapacity` 与 `@When[test]` `*ForTest` 钩子不对外导出。
- **容量与所有权**：构造均要求显式非负上限（允许 `0`，负数抛 `IllegalArgumentException`），不按上限预分配，超限新增抛 `IllegalStateException`，绝不隐式淘汰。容器拥有槽位存储，删除/替换/清空释放不再使用的元素引用；不克隆/关闭元素。全部非线程安全，须调用方外部同步。
- **重入与迭代失效**：带用户回调的容器以单一 `accessState`（`0` 空闲，`> 0` 只读深度，`-1` 修改窗口）保护重入，`try/finally` 对 `Exception` 与 `Error` 恢复；重入校验优先于参数、空表早退与上限校验；常数只读属性（`size`/`maxSize`/`maxBits`/`maxDistinct`/`maxEntries`/`capacity`/`isEmpty`/`isFull`/`cardinality`/`distinctSize`/`totalCount`/`keyCount`）不受拦截。全部 8 个容器均以 `activeToken: ?WeakRef<*ModToken>`（`CleanupPolicy.EAGER`）弱引用共享令牌（活迭代器持强引用），消除未失效已尽/已弃迭代器的 `owner <-> *ModToken` 强环（`cjnative` 保守栈扫描下单试次回收非全确定，对比强环 `D-060 LinkedHashMap` `0/5`）；成功变更令旧迭代器下次 `next()` 抛 `ConcurrentModificationException`（重复调用仍抛），已返回 `None` 保持结束。
- **跨包优化与升级**：[D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库)、[D-065](../../DECISIONS.md#d-065集合与算法逐项对照标准库) 和 [D-067](../../DECISIONS.md#d-067以泛型容器原入口为性能对照主体) 对部分集合热路径使用 `@Frozen`，`oros.algorithm` 不使用。[D-069](../../DECISIONS.md#d-069收窄集合的-frozen-范围) 取消了 `BiMap`、`BoundedDeque`、`MultiMap`、`MultiSet` 和 `Vector` 公开构造器等入口的冻结。调用方式不变，但旧制品可能保留原实现及其内部依赖；升级时须重编应用和依赖库，不能只替换 `liboros.so`。
- **动态库部署顺序**：[D-072](../../DECISIONS.md#d-072分离集合清空提交与迭代终态) 后，新编译的 `LinkedHashMap`、`LinkedHashSet` 消费方可能需要旧库没有的符号。先升级 `liboros.so`，再部署重编的依赖库和应用。回滚时先回退消费方，不能让新程序搭配旧库。
- **泛型入口**：`Vector<Int64>`、`LinkedHashSet<Int64>`、`MultiSet<Int64>`、`LinkedHashMap<Int64, Int64>`、`MultiMap<Int64, Int64>` 和 `BiMap<Int64, Int64>` 自动采用紧凑整数存储。选择取决于完整类型实参，不检查某个元素的动态类型。无需修改调用方式；元素上限与快照语义不变，清空紧凑表不再需要分配新索引。
- **字符串容器**：[D-070](../../DECISIONS.md#d-070string-泛型容器性能对照) 针对 `Vector<String>`、`MultiSet<String>`、`PriorityQueue<String>` 和键值都为 `String` 的 `LinkedHashMap`、`MultiMap`、`BiMap` 优化。仍支持空串、内嵌零字节及任意长度的 UTF-8 字符串。混合键值类型不走该路径。升级时重编应用和依赖库。
- **小型字符串优先队列**：按 [D-073](../../DECISIONS.md#d-073字符串分组与小型自定义优先队列)，字符串类型仅 `PriorityQueue<String>(maxSize, compare)` 且 `maxSize <= 1024` 时使用有序数组。按构造上限选择，不随当前元素数切换。`push` 进行 `O(log n)` 次以内的比较、最坏移动 `O(n)` 个槽；`pop` 为 `O(1)`，不调用比较器。`toArray()` 与 `iterator()` 按出队顺序返回。每个已分配槽另用 8 字节前缀，最多 8 KiB；插入位置必须经原比较器验证。
- **通用泛型容器**：按 [D-074](../../DECISIONS.md#d-074通用泛型容器性能与可观察行为)，除 `Int64`、`String` 外，`PriorityQueue<T>` 两种入口在 `maxSize <= 1024` 时都按出队顺序迭代和生成快照，插入最多移动 `O(n)` 个槽，弹出为 `O(1)` 且不比较。通用哈希容器可缓存哈希，键的哈希与相等关系必须稳定一致，不要依赖回调次数和次序。升级时重编应用与依赖库，禁止混用不同布局。
- **小型整数队列**：`Int32`、`UInt32` 和 `UInt64` 在构造上限不超过 1024 时直接使用对应位宽的有序槽位。显式入口始终使用传入的比较器。比较失败时不发布新容量，不改变出队顺序，也不使旧迭代器失效。升级时须配套重编。
- **整数向量**：`Vector<Int32>`、`Vector<UInt32>` 和 `Vector<UInt64>` 使用对应位宽的连续槽位，保留完整数值范围。`reserve` 不改变迭代资格，`clear` 保留容量。包含 `Option` 的元素类型不走整数路径。内部表示已变化，升级时须配套重编。
- **整数分组**：通用 `MultiMap<K, V>` 在 `V` 为 `Int32`、`UInt32`、`Int64` 或 `UInt64` 时，每个已分配键行预留 8 个值槽。超过 8 个值时该组单独扩容，删除至 8 个值时移回行内。`get` 和 `removeAll` 仍返回独立数组，修改它们不影响其他键或后来复用该行的键。`Int64` 键值对仍使用原专用存储。
- **比较器迁移**：更大上限的显式 `String` 队列仍在弹出时先比较左右子节点再回溯。`Int64` 和自然序 `String` 仍使用堆。比较器应给出一致的严格弱序，不要依赖比较次数或顺序。比较器抛错时，内容、容量和旧迭代器不变。升级应重编应用和依赖库。
- **自然序优先队列**：`PriorityQueue<T>.natural(maxSize: Int64): PriorityQueue<T>` 要求 `T <: Comparable<T>`。构造不按上限预分配，负上限抛 `IllegalArgumentException`。通用类型按 `compare` 取最小元素，其顺序须与 `<` 一致，`Int64` 使用整数堆。比如 `PriorityQueue<Int64>.natural(32)`；若需降序或自定义优先级，仍使用带比较器的构造函数。两者均非线程安全。

| 类型 | 关键签名 | 输入域、异常、复杂度与残余限制 |
| --- | --- | --- |
| `Vector<T> <: Iterable<T>` | `init(maxSize: Int64)`；`size`/`maxSize`/`capacity`/`isEmpty`；`[i]`/`[i]=v`；`reserve(additional)`；`add(value)`；`insertAll(at, source): Int64`；`remove(at): T`；`removeIf(predicate): Int64`；`clear()`；`toArray(): Array<T>`；`iterator()` | 所有类型与 `Int64Vector` 共用增长策略（从零容量单项 `add` 最多分配 4 槽，批量插入或预留可一次分配更多，此后容量小于 512 时按 8 倍、否则按 2 倍增长，受 `maxSize` 限制），可观察到 `capacity` 序列变化。严格 `size <= capacity <= maxSize`，区分 `Some(None)` 与空槽；`reserve` 负增量抛 `IllegalArgumentException`，溢出/超限抛 `IllegalStateException`；越界抛 `IndexOutOfBoundsException`。`insertAll` 仅拉取一次源并懒暂存，自插入读取原快照，源中途抛错不改原状态；`removeIf` 单遍原地压实（回调期间读自身可能观察到原地压实中间态），无命中不失效；谓词中途抛错时恢复重入保护并保留未测试尾部与有效结构（已命中前缀可能已移除且活迭代器失效，`Int64`/`String` 特化保持原子性）。`add` 摊销 `O(1)`，`insertAll`/`remove`/`removeIf` `O(n)`。 |
| `LinkedHashSet<T> <: Iterable<T>`（`T <: Hashable & Equatable<T>`） | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`contains(v): Bool`；`add(v): Bool`；`remove(v): Bool`；`clear()`；`elementAt(i): T`；`toArray(): Array<T>`；`iterator()` | 首次插入序、保留首次对象身份。空表零回调早退；重复添加不移位、满表不报错、不失效。`remove` `O(n)` 左移后缀不重散列，缺失不失效；通用存储非空 `clear` 先备妥新索引再替换并保留顺序数组容量；越界抛 `IndexOutOfBoundsException`。键须稳定且不重入。 |
| `BitSet <: Iterable<Int64>` | `init(maxBits: Int64)`；`maxBits`/`cardinality`/`isEmpty`；`test(bit): Bool`；`set(bit): Bool`；`clear(bit): Bool`；`clear()`；`nextSetBit(from): ?Int64`；`unionWith`/`intersectWith`/`subtractWith`/`xorWith(other): Bool`；`toArray(): Array<Int64>`；`iterator()` | `UInt64` 字数组懒分配，无用户回调；`bit < 0 || bit >= maxBits` 或 `from < 0 || from > maxBits` 抛 `IndexOutOfBoundsException`（支持 `maxBits == Int64.Max`）。集合运算 `maxBits` 不匹配抛 `IllegalArgumentException`；支持自别名与空 `other` 短路，按有效字变化判定返回值并仅在变化时失效；`intersectWith` 清零高位字，`unionWith`/`xorWith` 按尾零裁剪防误扩。 |
| `PriorityQueue<T> <: Iterable<T>` | `init(maxSize: Int64, compare: (T, T) -> Int64)`；`natural(maxSize)`（需 `Comparable<T>`）；`size`/`maxSize`/`isEmpty`；`peek(): ?T`；`push(v)`；`pop(): ?T`；`clear()`；`toArray(): Array<T>`；`iterator()` | `compare(a, b) < 0` 表示 `a` 优先。等优先级相对顺序未指定。默认最小二叉堆，`push`／`pop` 调整路径 `O(log n)`，快照与迭代按内部堆序；大小不超过 2 时弹出不比较。小型有序队列例外见上。扩容在比较前准备，比较全部成功后才提交。快照不调用比较器。 |
| `BoundedDeque<T> <: Iterable<T>` | `init(maxSize: Int64)`；`size`/`maxSize`/`capacity`/`isEmpty`/`isFull`；`pushFront(v)`/`pushBack(v)`；`popFront(): ?T`/`popBack(): ?T`；`peekFront(): ?T`/`peekBack(): ?T`；`clear()`；`toArray(): Array<T>`；`iterator()` | 环形数组严格 `capacity <= maxSize`，无溢出索引与用户回调。满表 `push*` 抛 `IllegalStateException`；空表 `pop*`/`peek*` 返回 `None` 且不失效；非空 `pop*`/`push*`/`clear()` 失效；`peek*` 不失效。双端操作摊销 `O(1)`。 |
| `MultiMap<K, V> <: Iterable<(K, V)>`（`K <: Hashable & Equatable<K>`） | `init(maxEntries: Int64)`；`size`/`keyCount`/`maxEntries`/`isEmpty`；`containsKey(k): Bool`；`valueCount(k): Int64`；`get(k): Array<V>`；`add(k, v)`；`removeFirst(k): ?V`；`removeAll(k): Array<V>`；`clear()`；`keys(): Array<K>`；`toArray(): Array<(K, V)>`；`iterator()` | 键按首次插入序、值允许重复按追加序；`size` 为总条目数。满表 `add` 抛 `IllegalStateException`；`removeFirst` 移除末值时删除键组，空组删后重插排尾；`get`/`keys`/`toArray` 返回独立快照。空表读/删零回调，`toArray()` 空表短路。 |
| `MultiSet<T> <: Iterable<(T, Int64)>`（`T <: Hashable & Equatable<T>`） | `init(maxDistinct: Int64)`；`distinctSize`/`totalCount`/`maxDistinct`/`isEmpty`；`contains(x): Bool`；`count(x): Int64`；`add(x, delta!: 1): Int64`；`remove(x, delta!: 1): Int64`；`removeAll(x): Int64`；`clear()`；`toArray(): Array<(T, Int64)>`；`iterator()` | 迭代顺序未指定。负 `delta` 抛 `IllegalArgumentException`；`add` 先查 `delta > Int64.Max - totalCount` 抛 `OverflowException`（优先于 `maxDistinct` 与键回调），返回新计数；`remove` 返回实际移除数，归零自动删键；`add(delta: 0)` 非空表在 `accessState = -1` 保护下只查不改不失效。非空 `clear()` 原子替换索引。 |
| `BiMap<K, V> <: Iterable<(K, V)>`（`K, V <: Hashable & Equatable`） | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`containsKey(k)`/`containsValue(v)`；`get(k): ?V`/`getKey(v): ?K`；`put(k, v): ?V`；`removeKey(k): ?V`/`removeValue(v): ?K`；`clear()`；`toArray(): Array<(K, V)>`；`iterator()` | 严格双射、无隐式抢占，迭代顺序未指定。`Option` 键/值区分 `Some(None)` 与缺失 `None`；值已被其他键绑定或满表新增抛 `IllegalStateException`；同绑定 `put` 无变化不失效；替换现有键保原键身份，通用存储在两个方向完成查找后才提交，非空 `clear()` 备妥两个新索引后同时切换。 |

**具体 `Int64*` 容器（`oros.collection`，D-063、D-065，不实现 `List`、`Set`、`Map` 或容器值相等）。** 均拥有内部原始数组，不按上限预分配，使用弱引用解除迭代器环，不负责外部同步；除 `Int64Vector` 外无用户回调；所有构造函数拒负上限（`IllegalArgumentException`），允许 `0`。哈希槽初始容量为 `if (maxSize >= 9) { 32 } else { 16 }`，负载因子 `3/4`（`cap - (cap >> 2)`）；顺序/桶/双表扩容均先分配新存储再更新 `entryHigh`/`freeHead`/槽引用。

| 类型 | 公开签名与默认参数 | 输入域、异常、复杂度、重入与扩容策略 |
| --- | --- | --- |
| `Int64Vector <: Iterable<Int64>` | `init(maxSize: Int64)`；`size`/`maxSize`/`capacity`/`isEmpty`；`[index: Int64]`/`[index: Int64, value!: Int64]`；`reserve(additional: Int64)`；`add(value: Int64)`；`insertAll(at: Int64, source: Iterable<Int64>): Int64`；`remove(at: Int64): Int64`；`removeIf(predicate: (Int64) -> Bool): Int64`；`clear()`；`toArray(): Array<Int64>`；`iterator()` | 原始 `Array<Int64>` 存储；越界抛 `IndexOutOfBoundsException`，负 `reserve` 抛 `IllegalArgumentException`，满表/超限/溢出抛 `IllegalStateException`。空构造不预分配。`add`/`reserve`/`insertAll` 需要扩容时，零容量时取本次需求与 `min(4, maxSize)` 的较大值，当前容量不足 512 时按 8 倍增长，此后翻倍；至少满足本次需要且不超过 `maxSize`。`capacity` 的增长序列与 D-063 不同。回调期间 `accessState > 0`：允许 `[]`/`toArray`/`iterator` 只读重入，全部写方法抛 `IllegalStateException`；`removeIf` 谓词抛错保持原内容与活迭代器，`insertAll` 单遍懒暂存且支持自插入。`add` 摊销 `O(1)`，其余移位操作 `O(n)`。 |
| `Int64LinkedHashMap <: Iterable<(Int64, Int64)>` | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`contains(key): Bool`；`get(key): ?Int64`；`put(key, value): ?Int64`；`remove(key): ?Int64`；`clear()`；`keyAt(index): Int64`；`valueAt(index): Int64`；`keys(): Array<Int64>`；`toArray(): Array<(Int64, Int64)>`；`iterator()` | 扁平开放寻址 + 稠密 `order` 数组，无用户回调。首次插入保序、覆盖原地更新并失效迭代器；满表新增抛 `IllegalStateException`，`keyAt`/`valueAt` 越界抛 `IndexOutOfBoundsException`。`keys`/`toArray` 返回独立快照；`clear` 保留容量、空 `clear` 不失效。数据/顺序数组按需增长（首 16 槽、下一档 128 槽、此后翻倍，不超过上限）。`get`/`put`/`keyAt`/`valueAt` 期望 `O(1)`，`remove` `O(n)`。 |
| `Int64LinkedHashSet <: Iterable<Int64>` | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`contains(value): Bool`；`add(value): Bool`；`remove(value): Bool`；`clear()`；`elementAt(index): Int64`；`toArray(): Array<Int64>`；`iterator()` | 扁平开放寻址 + 稠密 `order` 数组，无用户回调。重复 `add` 返回 `false` 且满表不抛错、不失效；`elementAt` 越界抛 `IndexOutOfBoundsException`；`clear` 保留容量、空 `clear` 不失效。数据/顺序数组按需增长（首 16 槽、下一档 128 槽、此后翻倍，不超过上限）。`contains`/`add`/`elementAt` 期望 `O(1)`，`remove` `O(n)`。 |
| `Int64PriorityQueue <: Iterable<Int64>` | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`peek(): ?Int64`；`push(value)`；`pop(): ?Int64`；`clear()`；`toArray(): Array<Int64>`；`iterator()` | 原始 `Array<Int64>` 自然升序最小二叉堆（无比较器、无用户回调）；`toArray`/`iterator` 为内部堆序而非排序序。满表 `push` 抛 `IllegalStateException`，空表 `peek`/`pop` 返回 `None` 不失效，非空 `clear` 保留容量并失效。扩容用 `nextOrderCapacity`（首 `4`、后续 `1.5×`）。`push`/`pop` `O(log n)`，`peek` `O(1)`。 |
| `Int64MultiMap <: Iterable<(Int64, Int64)>` | `init(maxEntries: Int64)`；`size`/`keyCount`/`maxEntries`/`isEmpty`；`containsKey(key): Bool`；`valueCount(key): Int64`；`get(key): Array<Int64>`；`add(key, value)`；`removeFirst(key): ?Int64`；`removeAll(key): Array<Int64>`；`clear()`；`keys(): Array<Int64>`；`toArray(): Array<(Int64, Int64)>`；`iterator()` | `maxEntries` 限制总键值对数；键首次插入序，每键前 8 个值内联存储，第 9 个值触发迁移至环形缓冲区，保留追加序和重复值。满表 `add` 抛 `IllegalStateException`；`removeFirst` 末值自动删空键组，`get`/`removeAll`/`keys`/`toArray` 返回独立快照；`clear` 置空桶引用并保留键槽容量。键表按需增长（首 16 槽、下一档 128 槽、此后翻倍，不超过上限）。`add` 摊销期望 `O(1)`，`removeFirst` 和删空键组期望 `O(1)`。 |
| `Int64MultiSet <: Iterable<(Int64, Int64)>` | `init(maxDistinct: Int64)`；`distinctSize`/`totalCount`/`maxDistinct`/`isEmpty`；`contains(item): Bool`；`count(item): Int64`；`add(item, delta!: 1): Int64`；`remove(item, delta!: 1): Int64`；`removeAll(item): Int64`；`clear()`；`toArray(): Array<(Int64, Int64)>`；`iterator()` | 扁平 `keys`/`counts` 表（`counts[slot] == 0` 表示空槽，键 `0` 无需哨兵），迭代序未指定、无用户回调。负 `delta` 抛 `IllegalArgumentException`；`add` 先查 `delta > Int64.Max - totalCount` 抛 `OverflowException`（优先于 `maxDistinct`），返回新计数；`delta == 0` 不改不失效；`remove` 返回实际移除数，归零删键；`clear` 保留容量。扩容按 `2×` 槽表倍增；`add`/`remove` 期望 `O(1)`。 |
| `Int64BiMap <: Iterable<(Int64, Int64)>` | `init(maxSize: Int64)`；`size`/`maxSize`/`isEmpty`；`containsKey(key)`/`containsValue(value)`；`get(key): ?Int64`/`getKey(value): ?Int64`；`put(key, value): ?Int64`；`removeKey(key): ?Int64`/`removeValue(value): ?Int64`；`clear()`；`toArray(): Array<(Int64, Int64)>`；`iterator()` | 严格双射、无隐式抢占、迭代序未指定、无用户回调。值已被其他键绑定或满表新增抛 `IllegalStateException`；同绑定 `put` 无变化不失效；双槽表扩容先同时分配 `nextFwd`/`nextRev` 再提交（OOM 原子保持）；`removeKey`/`removeValue` 采用 `O(1)` 交换删；`clear` 保留容量。稠密数组按需增长（首 16 槽、下一档 128 槽、此后翻倍，不超过上限）。`get`/`getKey`/`put`/`remove*` 期望 `O(1)`。 |

**`oros.algorithm` 增量（仅依赖 `oros.iter` 与标准库，不依赖 `oros.collection`）。**
- `distinct<T>(items: Array<T>): Array<T>` 与 `distinct<T>(source: Cursor<T>): Array<T>`（`T <: Hashable & Equatable<T>`）：首次出现序去重，保留首次对象身份；`Cursor` 重载单遍拉取至首个 `None` 且不提前分配。
- `groupBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Array<T>)>` 与 `countBy<T, K>(items: Array<T>, key: (T) -> K): Array<(K, Int64)>`（`K <: Hashable & Equatable<K>`）：首次键序与组内输入序，每项仅调一次 `key(item)`，保留原 `groupRuns` 不变。
- `union`/`intersect`/`difference<T>(left: Array<T>, right: Array<T>): Array<T>`（`T <: Hashable & Equatable<T>`）：均不改输入，按首次出现序（`union` 先 `left` 后 `right`；`intersect`/`difference` 按 `left`）；`intersect` 用单次 `rightSet.remove` 去重判定。
- 空输入零分配且不调用 `key`；`source.next()`、`key`、`hashCode`/`==` 与分配异常原样透传；`Float64.NaN` 不保证哈希语义；回调期间不得原地修改输入数组。
- **无 `@Frozen` 整数组快速分派与具体 `String` 重载（[D-063](../../DECISIONS.md#d-063collection-专项受控-frozen-与具体类型增量追平标准库)）**：`oros.algorithm` 保持零 `@Frozen`，额外提供非泛型公开重载 `groupBy(items: Array<String>, key: (String) -> String): Array<(String, Array<String>)>` 与 `countBy(items: Array<String>, key: (String) -> String): Array<(String, Int64)>` 消除泛型入口闭包 thunk；非空 `distinct`/`union`/`intersect`/`difference` 对 `Array<Int64>`、`Array<String>` 及 `groupBy`/`countBy` 对 `(Array<Int64>, (Int64) -> Int64)` 在入口单次分派至包内非泛型实现：`Int64` 路径位于 [algorithm_fast_path.cj](../../src/core/src/algorithm/algorithm_fast_path.cj)（集合运算对紧凑非负整数可使用有界字节表，其余使用扁平开放寻址表；两条路径均保持首次出现顺序），`String` 路径位于 [algorithm_fast_path_string.cj](../../src/core/src/algorithm/algorithm_fast_path_string.cj)（直接复用 `HashSet<String>`/`HashMap<String, Int64>`/`ArrayList<String>` 保留首次键对象身份；集合运算按输入大小预留至多 512 个元素的初始哈希容量）；`groupBy`/`countBy` 在调用 `key` 前校验精确结果数组类型以防超类键二次调用；`Cursor` 重载与其余类型组合回退泛型路径。注：[collection-c1-c5-design.md](collection-c1-c5-design.md) §9 仍绑定 2026-12-24 验收快照（`COLL-ALG-*`/`T013` 当时标为 `stale`，后已在 `D-063` 复审恢复为 `pass`）。
