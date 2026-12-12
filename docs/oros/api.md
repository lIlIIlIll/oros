# Oros API 入口与迁移

## 选择要链接的库

| 需要 | 选择 | 运行边界 |
|---|---|---|
| 内存字节、文本、同步 I/O、JSON、CLI、URI、HTTP/1.1 协议 | `core/` 的 `oros` 静态源码，或纯库 combined 的 `liboros.so` 和同版 `.cjo` | 不创建 Linux I/O 引擎；不提供 TLS、系统 DNS 或子进程实现。 |
| 编写可控时钟或短 I/O 测试 | 静态源码，显式 `import oros.testing` | 测试支持不是普通库的依赖，不在 combined 中。它不同于只在验收时替换的原生资格钩子。 |
| 已存在文件、TCP、OS pipe、UDP、进程或系统解析 | 静态 `oros` + `oros_linux`，显式选择所需能力，并链接所附 native 归档 | 安装及重定位命令见制品 `README.txt`。文件的 M1–M36 不授予流、网络、进程或解析器。已打开端点见[移交已有描述符](#移交已有描述符-adopt-与-adoptstream)。 |

### I/O 生命周期与错误

- `ByteBuffer.takeArray()` 移交当前有效区间并清空缓冲；不再从缓冲借用这段存储。调用前取得的 view 仍可能指向同一数据；需要隔离时显式复制。
- `ByteView.byteAt(i)` 用视图相对下标读取：负数及越界返回 `None`，合法零字节返回 `Some(0)`；与 `view[i]` 的抛错语义不同。它不改变游标，也不产生数据快照。
- 同步 UTF-8 读取以 `BufferedRead` 接入。直接使用 `readRune`、`readLine`，不再要求实验期的 `ByteSource`、`RuneTaker`、`LineTaker` 标记。包装器发生真实的部分读写失败后，后续调用报告故障，不返回臆测进度。
- `ProviderEngine` 的有效 deadline 关闭先锁存终结，再读取时钟。不同域的 deadline 在改变资源前被拒绝。同域时钟读取失败不免除释放，重复观察同一异步操作保留原异常；操作结果的封存不等于额度已归还。通过 `spawnScoped` 提交；丢弃句柄不把退役责任转给观察者。
- 不要在 `Clock.now`、`scheduleWake` 或 `WakeToken.cancelWake` 的同步回调中等待依赖该回调退役的未决操作或宿主；这种自等待抛 `IllegalStateException`。这不禁止另一个任务加入关闭，也不阻止读取已完成的结果。终结的 I/O 失败在顶层报告零进度，各子原因保留真实进度及发生顺序；非 I/O 的程序错误保留原对象。
- 首次终结的时钟登记还有一个保守边界：若宿主尚未记录同绑定读写的决定，该请求还可能收到本次 `Closed`，即便 provider 将在别处完成它，也不能在该回调内同步等待。返回回调后，仍可在独立任务观察原读写。已封存而仅待权威归还的请求不受此限制。
- Linux 文件选择 `ReadWrite` 打开既有文件；其余模式不能以读写打开代替。失败的 `IOException.nativeStatus` 来自原生入口，未转移数据时 `transferred == 0`。停止整个引擎只调用 `shutdown()`；引擎关闭后指标为终态快照。
- 对 `IOException.kind: IOErrorKind` 用枚举匹配；取消、超时、关闭、忙和其他失败不是任意整数。`transferred` 是本操作已交付的准确进度；`nativeStatus` 是独立原生诊断，不能用它与枚举值直接比较。`IOException(IOErrorKind.Closed, 0)` 可构造，`IOException(-3, 0)` 不可构造。
- 仅在对接 provider 状态协议时用 `kind.statusCode` 与 `IOErrorKind.fromStatusCode(status)`；0 表示成功，不能转换成错误，非零未知状态归 `Other`。`RequestAuthority.install` 以 `None` 表示尚无停止，`offerStop` 接收 `IOErrorKind`。外部穷举见 `examples/sync/src/typed_errors.cj`。
- `Completion.forIOFailure` 要求首因及每个已提供的后因均为非零状态，进度非负，后因不得超过总进度。未知的非零码（包括 `Int32.Min`）是 `Other`；只有 `Completion.seekOutOfRange()` 表达动态 seek 参数越界。普通成功仍用 `Completion(0, ...)`。
- `Completion.laterCauseCount` 只计实际填写的后因，可用 `0..laterCauseCount` 迭代 `laterCause(i)`。负数、未填写位置和超大下标一律抛 `IndexOutOfBoundsException`，不会返回空槽或重复最后一项。

### HTTP/1.1 连接的使用与归还

服务端收到请求后，用 `sendInformational(response, options: …)` 写入无正文的 `100` 或 `103` 等中间响应，再用 `sendResponse` 发一次最终响应。中间响应不消费当前请求，也不决定复用；`101` 协议升级未实现。最终响应不是独立于请求正文的后台任务：正文回调可以同步读取该请求体。

连接终结先停止该交换和在途正文读写，再等待它们归还借用。`Owned` 负责终结所拥有的传输；`Borrowed` 不关闭调用方的端点，原所有者在归还后可继续读写。旧正文视图不能在归还后使用，包括空读。不要从活跃正文回调同步等待自己退役。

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

本节数字扩展是 [D-018](../../DECISIONS.md#d-018json-保留合法十进制数字的原字面) 的目标契约，交付状态见 [Y01–Y08](../../PROGRESS.md#yjson-独立恢复点)。首版归档仍使用原整数剖面。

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

`JsonReader.peekKind()` 可以跳过并计入值前空白，但不消费值或预扣节点额度。重复查看再读取仍得到同一值。`ValueCodec` 直接读写 `Value`；`toValue(JsonValueView, limits: ...)` 和 `toJsonNode(Value, limits: ...)` 才构造另一种表示。自定义 reader 需实现 `peekKind()` 并重新编译。默认 `JsonDocument` 由 GC 管理；高级后端的关闭契约和支持范围另列。

选配 `oros_json_algorithms` 的 `JsonPath.parse` 在语法错误或过滤解析预算超限时抛出 `JsonException`，错误码为 `invalid_json_path`。诊断的 `location.byteOffset` 从原 JSONPath 表达式起点按 UTF-8 字节计（从 0 开始）；过滤器内嵌套子查询和求值期间重新解析子查询也沿用同一坐标。

### 移交已有描述符 adopt 与 adoptStream

两个入口装配**调用方已经打开的**描述符：`adopt(fd: Int32, capabilities: CapabilitySet)` 走独立宿主，`LinuxCombined.adoptStream(fd, capabilities)` 走与文件共享的宿主；两者是同一个装配事务，成功返回即把描述符所有权移交给 provider。Oros 不建连、不监听、不打开文件。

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
