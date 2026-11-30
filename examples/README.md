# 独立消费原型

这些项目演示当前工程的公开接入面，不是正式 `oros.*` 发布包。已验证配置为 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative）；清单里的 `cjc-version` 不是最低 SDK 承诺。先加载这套 SDK 环境，再从仓库根目录执行命令。验证还需要 Bash、C17 编译器、GNU binutils 和 GNU `timeout`。

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-package.XXXXXX")
bash validate_packaging.sh "$work/evidence"
```

成功时输出 `PASS bytes`、`PASS bytes-large-overlap`、`PASS time`、`PASS path`、`PASS concurrent`、`PASS text`、`PASS sync`、`PASS testing`、`PASS pure-io`、`PASS pipe`、`PASS tools` 和 `PASS linux-file`。脚本保存源码清单、外部构建日志、符号和动态链接结果、制品摘要及执行日志。Linux 消费项目还验证缺少显式 archive 时会拒绝构建。注入回归与 Native I/O 资格仍由 [`validate.sh`](../validate.sh) 验证。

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

## 只使用纯 I/O

[纯 I/O 示例](pure_io/src/main.cj)把 `ByteView` 的区间交给 `BufferedWriter`，用闭包实现内存 sink，检查实际输出和关闭次数。它只依赖纯库，不编译或链接 Linux provider。

```bash
(cd examples/pure_io && cjpm build --target-dir "$work/pure")
"$work/pure/release/bin/main"
```

## 显式选用 Linux 文件后端

[Linux 示例](linux_file/src/main.cj)打开已有可写文件。`LinuxEngine.openExisting` 返回共享对象状态的 `FileViews`；Async 和 Direct 文件操作都从 `spawnScoped` 发起。示例先验证定位操作不移动游标，再验证普通定位改变两种外观的共享游标；每次作用域退出等待自己的登记退役。文件关闭和引擎关闭分别执行。

```bash
bash linux/build_native.sh "$work/native"
(cd examples/linux_file && OROS_NATIVE_DIR="$work/native" cjpm build --target-dir "$work/linux")
printf 'AAAAAAA' > "$work/file"
"$work/linux/release/bin/main" "$work/file"
```

`OROS_NATIVE_DIR` 必须指向包含 `liboros_linux_native.a` 的目录。构建脚本只归档正常 C 对象，不链接消费夹具或 syscall 替换；现有原型仍编译内建探针控制，示例不启用它们。不要把该 archive 当作已验收的 `oros.io.native` 发布包。
