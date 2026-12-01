# 发布范围与未验证义务清单

本页回答一个问题：**当前仓库能对外声明什么，不能声明什么。** 声明只覆盖下表明确列出、且有同源码证据的组合；未列出的能力不是「尚未测试」，而是「不在发布范围」。

判定口径见 [ACCEPTANCE.md](../../ACCEPTANCE.md)，逐项证据索引见 [PROGRESS.md](../../PROGRESS.md)，SDK／平台记录见 [SUPPORT.md](../../SUPPORT.md)。

## 1. 可声明的范围

| 范围 | 状态 | 依据 |
| --- | --- | --- |
| `oros` 纯库模块（`bytes`／`time`／`path`／`text`／`concurrent`／`io`／`testing`） | 可用 | `E-P0-002` … `E-P1-014` |
| 固定容量内存管道（`pipeAsync`／`pipeDirect`） | 可用 | `E-P1-014` |
| Provider 扩展面（`CallContext`／`StopContext`／`ProviderEngine`） | 可用（叶子文件形态） | `E-P1-015` |
| 工具值包（`binary`／`text.fmt`／`text.parse`／`iter`／`algorithm`／`env`） | 可用 | `E-P2-001` |
| `oros.fs` 纯库面（后端选择与模式拒绝） | 可用 | `E-P1-022` |
| `oros.fs` ＋ `oros_linux` 适配器（既有文件读写） | 实验可用，非发布级 | `E-P1-023` |
| 数据与 CLI（`encoding`／`serialization`／`json`／`cli`） | 可用 | `E-P2-002` |
| P3-02 配置与日志纯库切片（`csv`／`toml`／`config`／`log`） | 独立消费通过；范围有限 | `E-P3-002`、`E-P3-004` |
| `oros.url`（解析与渲染） | 可用；不含相对解析与规范化 | `E-P3-003` |
| Linux 叶子文件 provider（`oros_linux` 原型 + 独立 native 归档） | 实验可用，非发布级 | `E-P0-001`、`E-P1-003`–`E-P1-007` |
| 平台 | 仅 Linux x86_64 | `platform.txt` |
| SDK | 仅 Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative） | `sdk.txt` |

「可用」指：在声明组合上构建、运行与外部消费断言通过。它不是 API 稳定性承诺，也不表示契约义务已全部通过——见第 3 节。

## 2. 明确不在发布范围

| 能力 | 原因 |
| --- | --- |
| `oros.process`、`oros.net`、`oros.http`、`oros.term` | 未实现 |
| 全部 `P4` 包（`os`／`crypto`／`tls`／`random`／`uuid`／`semver`／`hash`／`numeric`／`cache`／`pool`／`glob`／`regex`／`compress`／`archive`／`db`／`metrics`） | 尚未实现 |
| Linux TCP／OS pipe 底层原型 | 有真实文件外资源证据，但不是发布级；`E-P2-036`／`E-P2-037` 已关闭 `SR-CLOSE-RESERVE` 与 `SR-COPY`，P2-03 仍因其他 stream 义务未验而 partial，见 [`provider-resource-kinds.md`](provider-resource-kinds.md) |
| TLS、HTTP 服务端与客户端 | `P3-01` 未开始 |
| 制品可复现性 | 已验证（`E-P0-010`）：同源码跨目录构建逐字节相同，制品不含本机路径 |
| Linux 以外平台、非 x86_64 架构 | 无证据 |
| STS 1.1.3 | 外部线程收尾崩溃，不批准 |
| `cjpm` combined 构建模式 | 未验证 |
| 正式 API 无 test-only 注入面（`P0-02`） | **partial**：`EngineProbes` 与历史 test-only 构造参数已移除，`probe-surface` 负编译锁定命名钩子不存在；公开 `ProviderEngine` 构造仍接受 `CompletionStorage`，`LinuxProbe` 与 stream-matrix 拒绝夹具仍用它控制普通／终结结果储备。Core 已用 `@When[test]` 固定内部测试交错，但尚未迁移这些拒绝夹具并移除公开注入 seam；完成前不记通过 |
| File M20 shutdown windows | **已验证（`E-P2-037`）**：`hm-m20-dispatch` 用注册的 stop callback 固定已派送／未发布窗口；`admittedFileRequestStoppedBeforeProviderInvokeSettlesBeforeClose` 以 `bindFile` 和 `@When[test]` dispatch 栅栏固定已接纳／未派送窗口。后者显式断言 `publish-return < Close invoke < adapter shutdown`。原 binding 只 invoke 一次并先结算，两个栅栏均不进入生产公共 API |
| 派生宏（`serialization.deriving`／`cli.deriving`） | 未实现 |
| 浮点 JSON 数字 | 设计上不支持（只表示整数），见 `SUPPORT.md` |
| `oros.collection` | 尚无「有明确收益」的容器；当前全部复用 std |

## 3. 未验证或部分验证的义务

下列条目**不能**按「已通过」理解。每条都写明缺什么，以及补齐所需的动作。

| 义务 | 当前判定 | 缺什么 |
| --- | --- | --- |
| NE06 单桥“暂不可写 → 对端断连” | 已验证（`E-P1-016`） | 两个独立 completion 在暂不可写期间同时排队、各结算一次；随后真实 `EPIPE`，binding 退役且 `Joined=1` |
| NE12 初始化中途停止、监听／候选连接退役次序 | 已验证（`E-P1-017`） | 探针等到原生侧已接收连接并读取 8 个 token 字节后才停止；退役 1 ms（修复前 5001 ms），`joined=1`、候选连接 EOF、listener 退役、native 状态回收 |
| M23 交接前的请求销毁 | `partial` | `E-P1-029` 已证明 native `ENOMEM` 走预留结果存储。构造体内注入另证原错误与宿主额度恢复，但还需断言已分配的 native 请求逐个销毁；未模拟 SDK 对象实例分配失败。 |
| M25 长期永久失联 | `partial` | `E-P1-029` 已签收受控扣留窗口和分开的延迟放行轨迹；不覆盖长期运行。 |
| I1–I7 的独立观察 | 已逐项映射（见下表） | 每项都指向一条可独立阅读的事件，不再依赖"整体绿灯" |

### I1–I7 逐项证据入口

| 不变量 | 观测事件 | 场景 / 日志 |
| --- | --- | --- |
| I1 每个已接纳请求恰好一次公开结算 | 9 次 `submit` 对应 9 次 `ack`；7 条数据请求各有 1 条 `publish` 追踪，2 条 close（opcode 11）经控制分支发布，该分支不打印追踪行 | `smoke.log`、`linux/src/linux.cj` `LinuxJob.publish` |
| I2 完成记录先于公开 Completed | `ack key=1`（第 8 行）早于 `publish key=1`（第 41 行） | `smoke.log` |
| I3 退役先于复制 | `ack key=2`（第 12 行）早于 `read-copy key=2`（第 43 行） | `smoke.log` |
| I4 每方向只中转一次 | 恰好 1 次 `read-copy`、1 次 `write-copy` | `late-success.log` |
| I5 传输量精确 | `ack key=1 status=5 count=2`：注入失败仍保留真实 2 字节 | `failure-progress.log` |
### P1-10 出口点名的三项定向证据

| 要求 | 观测事件 | 场景 / 日志 |
| --- | --- | --- |
| EINTR 只在原请求仍获许可时重试 | `stop=true attempts=1 position=0`（停止后不重试）；`stop=false attempts=2 position=2`（无停止才重试并推进游标）；读写两方向各一组 | `p1-eintr.log` |
| close 先释放描述符再注入 `EIO` | `release-eio=preserved attempts=1`，健康、预取消、预超时三种入路上释放错误都被保留，且只尝试一次 | `p1-close-eio.log` |
| 交接前失败清理并交付原错误 | `submit=0 complete=0 ack=0 syscalls=0 slot-and-credit-reused shutdown=done`：原异常只发布一次，未入队、未 ack、未发系统调用，槽与额度可再次接纳 | `p1-authority.log` |

| I6 控制路径不受业务额度影响 | `business-quota=occupied` 时 `control-admitted`，随后 `control-settled independent-of-business-credit` | `nm-m19-close-credit.log` |
| I7 收尾不假报 | `joined=0 not-destroyable` → `join-ready still-not-destroyed` → `final-confirmation-consumed joined=1 destroyable` | `nm-m7-final-join.log` |
| `oros.io` 异步缓冲包装（`AsyncBufferedReader`／`AsyncBufferedWriter`） | `not-run` | 未实现 |
| 管道上的文本层、`leaveOpen` 所有权传播 | `not-run` | 未实现 |
| `ByteBuffer`／`MemoryStream` 的增长分配失败路径 | `partial` | 只覆盖逻辑边界，未注入分配失败 |
| `copy` 多块背压 | `partial` | 单块路径有断言，多块未固定交错 |
| `peek` 视图失效窗口 | `partial` | 实现有保证，只有文档与单点断言 |
| `oros.testing` 的迟到完成／退役注入 | `partial` | 仍依赖 native 探针，非纯托管注入 |
| `a.stops` 首个停止类胜出 | 已验证（`E-P1-020`） | `stop-kind-order` 两轮：委托后「先取消、后到期」与尚未委托时「token 已取消、deadline 已过期」都锁存 `Cancelled`；把守卫改为「后到的 TimedOut 覆盖首个类」后该场景 `fail:1` |
| native 归档导出测试入口 | 部分闭合（`E-P1-019`） | `ol_engine_handshake_bytes` 已移出生产归档（0 处），`build_native.sh` 用 `nm` 断言防止回归；`ol_engine_gate_*`、`hold_wake`、`break_notify`、`pending_done` 仍导出，因为 `LinuxProbe` 的 FFI 直接引用它们，移出会使普通 `oros_linux` 消费方链接失败 |
| Windows、macOS、aarch64 | `not-run` | 无环境 |

## 4. 复现方式

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-release.XXXXXX")
bash validate_packaging.sh "$work/evidence"
bash validate.sh "$work/evidence2"
python3 matrix.py "$work/evidence2"
```

`validate_packaging.sh` 覆盖 14 项独立消费；本轮 `validate.sh` 覆盖 102 个场景；矩阵为 45 `pass`、3 `partial`（M20、SR-COPY、SR-CLOSE-RESERVE）、0 `fail`／`unexecuted`。矩阵退出 3 表示义务仍不完整。两者都不产生新源码版本的结论——摘要必须与 [PROGRESS.md](../../PROGRESS.md) 记录的 `sources.sha256` 一致，否则结论属于旧树。

## 5. 声明措辞

可以说：**「在 Linux x86_64 与 Cangjie Daily `1.3.0-alpha.20261126001016` 上，经独立消费验证的 `oros` 纯库、P2 工具包、P3-02 CSV／TOML／config／log 纯库切片，以及 `oros.url` 解析／渲染可用；Linux 文件与 TCP／OS pipe provider 仅为实验原型。」**

不可以说：「Oros 已完整实现设计提案」「Oros 支持网络／进程／TLS」「Oros 已通过 Release 门槛」。第 2、3 节列出的每一项都必须先关闭，才能扩大声明。
