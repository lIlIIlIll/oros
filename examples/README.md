# 独立消费原型

这些项目演示当前工程的公开接入面，不是正式 `oros.*` 发布包。已验证配置为 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative）；清单里的 `cjc-version` 不是最低 SDK 承诺。先加载这套 SDK 环境，再从仓库根目录执行命令。验证另需 Bash、C17 编译器、GNU binutils、GNU `timeout` 和 Python 3。

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-package.XXXXXX")
bash validate_packaging.sh "$work/evidence"
```

脚本逐个运行消费程序，并保存源码清单、构建日志、符号、动态依赖和制品摘要。Linux 消费项目另验证漏装原生归档会以预期原因拒绝构建。故障注入与 Native I/O 资格见 [`validate.sh`](../validate.sh)。

## 只使用 `oros.bytes.ByteView`

[字节视图示例](bytes/src/main.cj)只依赖 `core/` 中的 `oros` 模块。用 `import oros.bytes.ByteView` 导入；原型的 `oros_io.ByteView` 已迁移到 `oros.bytes`，不保留别名；`oros_io` 包本身也已迁为 `oros.io`。

`ByteView(data)` 保留数组的共享只读区间；修改原数组会反映到视图。`ByteView(text)` 查看字符串已有的 UTF-8 字节。`size`、索引和 `slice(start, length)` 均以字节为单位，范围超出抛 `IndexOutOfBoundsException`。`copyTo(destination, destinationOffset: n)` 允许重叠；`toArray()` 创建独立快照。视图本身不保护底层数组免受并发写入。精确定义见 [Foundation §2](../docs/oros/foundations.md#2-byteview)。

```bash
(cd examples/bytes && cjpm build --target-dir "$work/bytes")
"$work/bytes/release/bin/main"
```

## 只使用 `oros.time`

[时钟示例](time/src/main.cj)用 `ClockDomain` 建立独立单调域，验证跨域比较、相减与 `SystemClock` 调度都按参数错误拒绝，同域 Duration 运算保持域，手动 `Clock` 同时驱动 `now()` 与到期唤醒。精确定义见 [Foundation §5](../docs/oros/foundations.md#5-monotonicinstant)，接口取舍见 [D-009](../DECISIONS.md#d-009时钟域身份用引用令牌取消挂在唤醒凭据上)。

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

```bash
(cd examples/tools && cjpm build --target-dir "$work/tools")
"$work/tools/release/bin/main"
```

## 固定容量内存管道

[管道示例](pipe/src/main.cj)只用 `oros.io` 与 `oros.testing`。`pipeAsync(capacity)`／`pipeDirect(capacity)` 返回共享同一状态的一对端点；容量精确，写满后必须等读者腾出空间，同方向第二个在途请求同步 `Busy(0)`。读用 `read`／`peek`／`readByte`，消费用 `consume`；`shutdownWrite` 让读者排空后得到 EOF，`abort` 让待决与后续读得到 `BrokenPipe`。断言覆盖部分空闲只接受空闲量、环尾回绕不短读、已发布 `peek` 在异常终结后仍保有内容、读端放弃令等待写 `BrokenPipe`、作用域取消令阻塞读退役。语义见 [异步接口 §7](../docs/oros-io/async/interfaces.md#7-固定容量管道)。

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

```bash
(cd examples/pure_io && cjpm build --target-dir "$work/pure")
"$work/pure/release/bin/main"
```

## 显式选用 Linux 文件和 OS pipe 后端

[Linux 示例](linux_file/src/main.cj)用 `LinuxCombined` 在同一宿主上打开已有可写文件并接管新建的 OS pipe 读端。文件保持绑定时，管道读交付一字节且保留目的区哨兵；关闭管道后，文件游标仍为 3。文件和管道操作都在 `spawnScoped` 内发起，最后分别关闭资源与引擎。

```bash
bash linux/build_native.sh "$work/native"
(cd examples/linux_file && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/linux")
printf 'AAAAAAA' > "$work/file"
"$work/linux/release/bin/main" "$work/file"
```

成功时输出 `PASS linux-mixed` 和 `PASS linux-file`。

`OROS_NATIVE_DIR` 必须指向包含 `liboros_linux_native.a` 的目录。`linux/build_native.sh` 构建生产对象，不定义 `OL_TEST_PROBES`，也不链接消费夹具或 syscall 替换。`validate_packaging.sh` 核对归档成员、最终 ELF 和外部不可见的测试接口。测试专用归档由 `validate.sh` 单独构建；二者不可互换。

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
python3 -E consumer/http_interop.py "$work/http/release/bin/main"
```

互操作通过时，服务端在五条无效或截断的请求后仍可接受新连接；同一有效连接依次返回 `400`、固定长度响应和分块响应。可用 `--listen 127.0.0.1:0 --requests 3` 启动服务端，从 stderr 的 `LISTEN port=…` 读取实际端口。客户端用 `--url` 传入 `http://` 地址，stdout 为解码后的响应体（限 65536 字节），状态与字节数写到 stderr，不混入二进制内容。

## 用两份显式配置发送明文 HTTP 请求

`config_http` 接收顺序 `A-first` 或 `B-first` 和两段 TOML 文本，按键选取优先来源。`origin` 是数值 IP 的 HTTP origin，`target` 是以 `/` 开头的请求目标；一份没有某个键时可以从另一份取得。不读取环境配置，不选系统 DNS 或 TLS。命令行参数可能被本机其他程序看到，不宜放入秘密。

```bash
(cd examples/config_http && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/config-http")
python3 -E consumer/config_http_interop.py "$work/config-http/release/bin/main" "$work/config-http-cases"
```

也可把应用指向自己的明文服务。下面从 A 取 origin、从 B 取 target；把端口改为服务实际监听的端口：

```bash
"$work/config-http/release/bin/main" A-first \
    'origin = "http://127.0.0.1:8080"' 'target = "/data"' > "$work/body"
```

stdout 只写解码后的正文字节，stderr 报告来源、状态、读取量及清理结果。成功退出 0；非法配置或未选 TLS 的 `https` 退出 2，协议或传输失败退出 3，第 65537 个正文数据字节使应用退出 4。超限时输出前 65536 字节；服务端提前结束时保留已读前缀。收到前缀不等于请求成功，消费前应检查退出码。
