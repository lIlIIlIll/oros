# 独立消费示例

这些项目以外部消费方身份使用公开接入面，每个示例只演示自己那条入口，不等于「外部项目已经采纳」。验证配置为 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative）；支持范围与资格见[支持表](../SUPPORT.md)，首次交付的范围与入口见[首版交付](../docs/oros/first-delivery.md)，入口与选配见 [API 手册](../docs/oros/api.md)。清单里的 `cjc-version` 不是最低 SDK 承诺。先加载这套 SDK 环境，再从仓库根目录执行命令。验证另需 Bash、C17 编译器、GNU binutils、GNU `timeout` 和 Python 3。

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-package.XXXXXX")
bash scripts/validate_packaging.sh "$work/evidence"
```

脚本逐个运行消费程序，并保存源码清单、构建日志、符号、动态依赖和制品摘要。Linux 消费项目另验证漏装原生归档会以预期原因拒绝构建。故障注入与 Native I/O 资格见 [`scripts/validate.sh`](../scripts/validate.sh)。

公开 API 和源码／combined 选配见[交付使用手册](../docs/oros/api.md)。示例目录本身不是发布物：安装、选配和重定位以交付包 `README.txt` 为准。[流式编码](encoding_stream/src/main.cj)与[流式 JSON](json_stream/src/main.cj)分别以短读、短写和失败前缀验证；JSON 的 `Reader`／`Writer` 入口处理一份完整文档，使用 `Value` 树及结构限额。两个示例是静态独立消费入口；纯库 combined 的具名验证范围见[支持表](../SUPPORT.md#5-制品资格记录p0-03)。

### 显式选用 JSON 宏和格式中立映射

- [`examples/json_codec`](json_codec/src/main.cj) 使用 `oros_json_macros` 的 `@JsonCodec` 和 `@Json`；示例以导入别名 `@JsonLiteral` 调用字面量宏，避免与 `oros.json.Json` 冲突。宏动态库只在编译时加载；运行时调用 `oros.json` 的生成协议 V1。
- [`examples/value_deriving`](value_deriving/src/main.cj) 只使用 `oros.serialization` 与同一编译期制品的 `@DeriveValue`。类或结构体按公开实例字段的声明顺序提供构造器；宏生成 `<Type>ValueMapping`。默认策略使用字段名并做精确整数／大数转换。浮点字段拒绝非有限值；浮点字段的消费方同时导入 `std.convert.Formattable`，以保留目标宽度的往返精度。可按字段顺序显式传入 `Field<T>` 选择线上名称、缺省值或自定义转换。生成映射的 `limits:` 控制缺省大数策略的转换预算。
- 普通 JSON、手写 `ValueMapping`／`Field`、纯算法和显式 Native 后端都不要求宏制品。

## 建立和查询归档索引

[`archive_index`](archive_index/src/main.cj) 显式选用 Linux 文件系统、系统 SQLite 3 和 PCRE2-8。需要相应开发头和共享库，当前验证版本为 SQLite 3.55.0、PCRE2 10.49。`work` 为新建的仓外目录，`input.tar` 是调用者提供的普通文件 USTAR（最多 16 MiB、4096 条）。

```bash
export OROS_OS_DIR="$work/os" OROS_SQLITE_DIR="$work/sqlite" OROS_PCRE2_DIR="$work/pcre2"
bash src/platforms/linux/oros_linux_os/build_native.sh "$OROS_OS_DIR"
bash src/platforms/linux/oros_linux_sqlite/build_native.sh "$OROS_SQLITE_DIR"
bash src/platforms/linux/oros_linux_pcre2/build_native.sh "$OROS_PCRE2_DIR"
(cd examples/archive_index && cjpm build --target-dir "$work/app")
index="$work/app/release/bin/main"
"$index" space "$work"
"$index" index "$work/index.sqlite" input.tar '.*\.cj'
"$index" report "$work/index.sqlite"
python3 tests/consumer/interop/archive_index_interop.py "$index"
```

`index` 按完整文件名匹配并事务替换索引，`report` 只读重开。数据库用绝对路径，另保留同名 `.lock` 文件。输出包含命中数、总数、精确比例及非空样本的极值、均值和中位数。独立互操作程序自建输入，验证跨进程共享和排他、绑定文本、写冲突及失败回滚，成功输出 `PASS archive-index statvfs flock sqlite rollback regex exact-statistics`。

## 按模式统计多份 USTAR 归档

[`archive_metrics`](archive_metrics/src/main.cj) 按 `GLOB USTAR` 成对接收参数。相同模式复用编译结果，逐个归档借还 4 MiB 工作缓冲（另留一个探测字节）。只读取普通文件 USTAR，每份最多 4096 项，不解包。`first.tar`、`second.tar` 由调用方提供。

```bash
(cd examples/archive_metrics && cjpm build --target-dir "$work/archive-metrics")
"$work/archive-metrics/release/bin/main" '**/*.cj' first.tar '**/*.cj' second.tar
```

标准输出为 Prometheus 文本。上述两个模式相同，应有一条 `archive_rule_hits_total 1`，一条 `archive_rule_misses_total 1`，归还后 `archive_buffers_in_use 0`。应用选择何时输出；库不启动服务。

## 只使用 `oros.bytes.ByteView`

[字节视图示例](bytes/src/main.cj)只依赖 `src/core/` 中的 `oros` 模块。用 `import oros.bytes.ByteView` 导入；早期 `oros_io.ByteView` 已迁移到 `oros.bytes`，不保留别名；`oros_io` 包本身也已迁为 `oros.io`。

`ByteView(data)` 保留数组的共享只读区间；修改原数组会反映到视图。`ByteView(text)` 查看字符串已有的 UTF-8 字节。`size`、索引和 `slice(start, length)` 均以字节为单位，范围超出抛 `IndexOutOfBoundsException`。`copyTo(destination, destinationOffset: n)` 允许重叠；`toArray()` 创建独立快照。视图本身不保护底层数组免受并发写入。精确定义见 [Foundation §2](../docs/oros/foundations.md#2-byteview)。

`ByteBuffer.toArray()` 创建独立快照；不再需要缓冲内容时，`takeArray()` 返回当前有效区间，不复制底层字节，并将缓冲置空。返回值可能保留大于区间的底层数组；以前的视图不提供隔离快照。

```bash
(cd examples/bytes && cjpm build --target-dir "$work/bytes")
"$work/bytes/release/bin/main"
```

## 只使用 `oros.time`

[时钟示例](time/src/main.cj)用 `ClockDomain` 建立独立单调域，验证跨域比较、相减与 `SystemClock` 调度都按参数错误拒绝，同域 Duration 运算保持域，手动 `Clock` 同时驱动 `now()` 与到期唤醒。精确定义见 [Foundation §5](../docs/oros/foundations.md#5-monotonicinstant)，接口取舍见 [D-009](../DECISIONS.md#d-009时钟域身份用引用令牌取消挂在唤醒凭据上)。

向 `ProviderEngine(limits, clock)` 注入时钟时，构造函数会读取一次 `clock.now().domain`，此时尚未接管任何绑定。`FileViews`／`StreamViews` 的 `close(options:)` 使用这个域校验 deadline：外域是同步参数错误，资源保持原状。同域 deadline 的读钟或登记失败不撤销关闭；Async 在原操作上报告原异常，Direct 在释放后抛出它。用 `abort()` 放弃排空不需要读取当前时间。

```bash
(cd examples/time && cjpm build --target-dir "$work/time")
"$work/time/release/bin/main"
```

## 只使用 `oros.path`

[路径示例](path/src/main.cj)只做词法运算。`Path(text)` 保留原拼写；`join` 只组合，绝对右操作数替换基准；`parent` 与 `fileName` 只按分隔符截断；`normalize()` 才消解 `.`、`..` 与多余分隔符；等值按拼写精确比较。剖面是 Linux/POSIX，`/` 是唯一分隔符，不做文件系统访问或符号链接解析，含 U+0000 的构造被拒绝。取舍见 [D-010](../DECISIONS.md#d-010路径保留原拼写规范化必须显式)。

```bash
(cd examples/path && cjpm build --target-dir "$work/path")
"$work/path/release/bin/main"
```

## 只使用 `oros.concurrent` 与 `oros.text`

[并发示例](concurrent/src/main.cj)验证取消两种胜序、作用域身份、`Limiter` 硬容量（用非阻塞 `tryAcquire` 判定，不靠时间窗）与 `Channel` 硬容量及关闭语义。[文本示例](text/src/main.cj)按码点切片、字节偏移查表、ASCII 转义往返与非法转义拒绝；两者都不引入 native。

```bash
(cd examples/concurrent && cjpm build --target-dir "$work/concurrent")
"$work/concurrent/release/bin/main"
(cd examples/text && cjpm build --target-dir "$work/text")
"$work/text/release/bin/main"
```

## 工具基础（`oros.binary`／`text.fmt`／`text.parse`／`iter`／`algorithm`／`env`）

[工具示例](tools/src/main.cj)只依赖纯库。`oros.binary` 提供显式字节序的定宽读写、规范 LEB128 varint、位域和有界游标；`oros.text.fmt` 的宽度按码点计、溢出报错而不截断；`oros.text.parse` 返回值与精确偏移，并区分空输入、非法数字、溢出与精度不足；`oros.iter` 的 `take` 不抽取超出需求的元素；`oros.algorithm` 的排序稳定且不改写输入；`oros.env` 的 `Environment` 是值而不是进程全局。

[`oros.cli` 子命令示例](tools/src/cli_extension.cj)：分支用 `Command.subcommand` 组织，选项与位置参数声明在叶节点。`parse(root, argv)` 返回 `commandPath()` 和带类型的取值；`complete(root, completeTokens, prefix: "...", maxCandidates: n)` 返回原始参数候选，不执行 shell，也不把补全建议作为有效值白名单。`usage(program, command)` 从显式 `Command` 声明生成用法文本，不使用派生宏。

```bash
(cd examples/tools && cjpm build --target-dir "$work/tools")
"$work/tools/release/bin/main"
```

## 固定容量内存管道

[管道示例](pipe/src/main.cj)只用 `oros.io` 与 `oros.testing`。`pipeAsync(capacity)`／`pipeDirect(capacity)` 返回共享同一状态的一对端点；容量精确，写满后必须等读者腾出空间，同方向已有请求时，Async 返回已完成的操作，由 `await()` 报 `Busy(0)`；Direct 在调用内抛出同一错误。读用 `read`／`peek`／`readByte`，消费用 `consume`；`shutdownWrite` 让读者排空后得到 EOF，`abort` 让待决与后续读得到 `BrokenPipe`。断言覆盖部分空闲只接受空闲量、环尾回绕不短读、已发布 `peek` 在异常终结后仍保有内容、读端放弃令等待写 `BrokenPipe`、所有者正常返回或抛出时，作用域取消并退役已接纳的阻塞读，保留原返回值或异常。语义见 [异步接口 §7](../docs/oros-io/async/interfaces.md#7-固定容量管道)。

```bash
(cd examples/pipe && cjpm build --target-dir "$work/pipe")
"$work/pipe/release/bin/main"
```

## 测试设施（`oros.testing`）

[测试示例](testing/src/main.cj)是 `oros.testing` 的独立消费方，不引入 Linux provider。除短传输、精确失败前缀、逐调用写上限与假时钟外，[`scriptedLateRetirement`](testing/src/retirement.cj) 用真实 `ProviderEngine`＋`ProviderBinding`／`ProviderHost` 驱动一次脚本化请求：`requestCancel` 后提供者只收到停止通知，结果仍不可见且读取槽仍被占用；`publishLate` 交付精确借出前缀但只封存结果；`authorityRetired` 之后才观察到 `Cancelled(2)` 并放行所有者作用域。同槽竞争在 Direct 入口同步 `Busy(0)`，后继请求得到显式的「脚本耗尽」失败而非 EOF。

```bash
(cd examples/testing && cjpm build --target-dir "$work/testing")
"$work/testing/release/bin/main"
```

## 只使用纯 I/O

[纯 I/O 示例](pure_io/src/main.cj)把 `ByteView` 的区间交给 `BufferedWriter`，用闭包实现内存 sink，检查实际输出和关闭次数。它只依赖纯库，不编译或链接 Linux provider。

`Utf8Reader` 接受任何同步 `BufferedRead`，包括 `BufferedReader`。使用 `readLine(maxBytes:)`，无需声明额外的 `ByteSource`、`RuneTaker` 或 `LineTaker`。单独的 CR 不消费其后的非 LF 字节。`copy(from, to)` 使用 8192 字节工作区；已有缓冲用 `copy(buffer:, from:, to:)`。`remaining(reader)` 查询可定位且有长度的读者，不移动游标。

```bash
(cd examples/pure_io && cjpm build --target-dir "$work/pure")
"$work/pure/release/bin/main"
```

## 显式选用 Linux 文件和 OS pipe 后端

[Linux 示例](linux_file/src/main.cj)用 `LinuxCombined` 在同一宿主上打开已有可写文件并接管新建的 OS pipe 读端。文件保持绑定时，管道读交付一字节且保留目的区哨兵；关闭管道后，文件游标仍为 3。文件和管道操作都在 `spawnScoped` 内发起，最后分别关闭资源与引擎。

```bash
bash src/platforms/linux/build_native.sh "$work/native"
(cd examples/linux_file && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/linux")
printf 'AAAAAAA' > "$work/file"
"$work/linux/release/bin/main" "$work/file"
```

成功时输出 `PASS linux-mixed` 和 `PASS linux-file`。

`LinuxEngine.openExisting` 拒绝含 NUL 的路径；系统打开失败为 `IOException(Other, transferred: 0)`，`nativeStatus` 保留 Linux errno。`LinuxEngine.shutdown()` 先关闭绑定再停止驱动，不接受 `owner:` 参数。归档与该版本的 `ol_native.h`、托管库应配套重建。

`OROS_NATIVE_DIR` 必须指向包含 `liboros_linux_native.a` 的目录。`src/platforms/linux/build_native.sh` 构建生产对象，不定义 `OL_TEST_PROBES`，也不链接消费夹具或 syscall 替换。`scripts/validate_packaging.sh` 核对归档成员、最终 ELF 和外部不可见的测试接口。测试专用归档由 `scripts/validate.sh` 单独构建；二者不可互换。

## 启动管线并保留有限输出

[纯策略示例](process_policy/src/main.cj)不需要原生归档；[Linux 进程示例](process/src/main.cj)显式选择后端，连接 `/bin/tee` 与 `/bin/cat`。给 stderr 两字节前缀上限，仍会排空并记录三个实际字节；每个阶段的退出码独立读取。复用上一节创建的 `"$work/native"`：

```bash
(cd examples/process_policy && cjpm build --target-dir "$work/policy")
"$work/policy/release/bin/main"
(cd examples/process && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/process")
"$work/process/release/bin/main"
```

预期分别为 `PASS process-policy`、`PASS linux-process`。命令使用绝对路径和显式参数；等待捕获结果不会把未读完的输出算作 EOF，也不代替引擎的 `shutdown()`。

## 从 JSON 文件筛选文本

[`process_tool`](process_tool/src/main.cj) 从既有文件读取一个 JSON 字符串，把解码后的文本送入 `STAGE1 -F -- FILTER | STAGE2`。两个程序必须用绝对路径；筛选值不经过 shell。当前文件后端只支持 `ReadWrite` 打开，输入文件须可读写，但工具不会修改内容。

```bash
(cd examples/process_tool && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/process-tool")
printf '%s' '"keep this\nskip\n"' > "$work/input.json"
"$work/process-tool/release/bin/main" "$work/input.json" 128 4 32 32 keep /usr/bin/grep /usr/bin/cat
```

五个位置参数 `FILE_MAX JSON_DEPTH OUT_MAX ERR_MAX FILTER` 分别控制原始文件字节数、JSON 深度、stdout／stderr 各自保留的前缀字节数和匹配字面值。输出给出每路保留量、实际观察量、十六进制前缀以及两个阶段的退出状态；超过前缀限额仍会排空。退出 2 表示参数或输入错误；启动后故障优先级为 3（运行或清理失败）、4（阶段非零或收到信号）、5（仅输出溢出），均无则为 0。

## 与独立 HTTP/1.1 对端通信

[明文 HTTP 示例](http_loopback/src/main.cj)使用数值地址和 Linux TCP，不需要系统 DNS 或 TLS。下面用 Python 标准库分别作服务端和客户端；检查请求目标、Host、解码后的长度、实际响应内容及两侧正常退出。

```bash
(cd examples/http_loopback && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/http")
python3 -E tests/consumer/interop/http_interop.py "$work/http/release/bin/main"
```

互操作通过时，服务端在五条无效或截断的请求后仍可接受新连接；同一有效连接依次返回 `400`、固定长度响应和分块响应。可用 `--listen 127.0.0.1:0 --requests 3` 启动服务端，从 stderr 的 `LISTEN port=…` 读取实际端口。客户端用 `--url` 传入 `http://` 地址，stdout 为解码后的响应体（限 65536 字节），状态与字节数写到 stderr，不混入二进制内容。

## 用两份显式配置发送明文 HTTP 请求

`config_http` 接收顺序 `A-first` 或 `B-first` 和两段 TOML 文本，按键选取优先来源。`origin` 是数值 IP 的 HTTP origin，`target` 是以 `/` 开头的请求目标；一份没有某个键时可以从另一份取得。不读取环境配置，不选系统 DNS 或 TLS。命令行参数可能被本机其他程序看到，不宜放入秘密。

```bash
(cd examples/config_http && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/config-http")
python3 -E tests/consumer/interop/config_http_interop.py "$work/config-http/release/bin/main" "$work/config-http-cases"
```

也可把应用指向自己的明文服务。下面从 A 取 origin、从 B 取 target；把端口改为服务实际监听的端口：

```bash
"$work/config-http/release/bin/main" A-first \
    'origin = "http://127.0.0.1:8080"' 'target = "/data"' > "$work/body"
```

stdout 只写解码后的正文字节，stderr 报告来源、状态、读取量及清理结果。成功退出 0；非法配置或未选 TLS 的 `https` 退出 2，协议或传输失败退出 3，第 65537 个正文数据字节使应用退出 4。超限时输出前 65536 字节；服务端提前结束时保留已读前缀。收到前缀不等于请求成功，消费前应检查退出码。

## 使用插入保序映射 LinkedHashMap

[`collection`](collection/src/main.cj) 独立消费 `oros.collection.LinkedHashMap<K, V>`（纯库静态、重定位 `combined` 均无需原生归档）。普通运行验证首次插入保序、满表覆写保留最初键身份、`Option<V>` 存储 `None` 与缺失键分离、删除重插排尾、快照隔离与回调重入拦截：

```bash
(cd examples/collection && cjpm build --target-dir "$work/collection")
"$work/collection/release/bin/main"
```

成功输出 `PASS collection`。`oom <control|capped> <order|index|clear>` 模式用于在 `ulimit -v 1048576`、`cjHeapSize=8MB` 与 `128MB` 对照验证扩容顺序数组、内部索引与非空 `clear()` 在真实 `OutOfMemoryError` 下的原子保持和后续恢复。
