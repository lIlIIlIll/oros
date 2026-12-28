# 发布范围与未验证义务清单

本页记录有同源码证据的**历史发布范围**，以及后续版本需要重新验证的判据。历史声明只覆盖第 1 节的明确组合；未列能力不在该次发布范围。

判定口径见 [ACCEPTANCE.md](../acceptance/ACCEPTANCE.md)，逐项证据索引见 [PROGRESS.md](../engineering/PROGRESS.md)，SDK／平台记录见 [SUPPORT.md](../../SUPPORT.md)。

以下范围及签收均绑定于相应历史输入，不随源码变更自动续期。当前限定平台交付的范围、入口与裁决见[首版交付](first-delivery.md)。

## 现版候选：从三门到接收

[D-066](../../DECISIONS.md#d-066网络第一阶段优化与原生复制) 起，发布模块及随包示例以 `-O2` 构建，
`--trimpath` 只用于私有构建，不删交付清单的优化选项。历史对照使用原编译参数，锁定的重放驱动本身
不追加优化选项。`-O2` 下的 OOM、清理或双轮一致性失败均阻断发布，不能沿用旧签收。

D-064 布局使用 `oros-delivery-v2` 收据。以下从仓库根执行，`GATES` 为同轮三门根，`OUT` 为仓外独立目录。
冻结源码后再导出；从执行方独立保留 `ANCHOR_SHA`、`EXPORTER_SHA` 和导出时打印的 `TAR_SHA`，
不得用待验目录中的摘要代替受信记录。安装包使用 `core/`、`linux/`，并非仓库的 `src/` 布局。
API 手册只链接随包交付的文件，未选配示例、专项设计和证据标为源码仓库引用。

```bash
tarball="$OUT/oros-linux-x86_64-daily.tar"
python3 scripts/release_export.py --anchor "$GATES/release-anchor.json" \
    "$GATES/daily" "$GATES/packaging-a" "$GATES/packaging-b" --output "$tarball"
```

加载实测同版 SDK。重定位须使用新目录；基准保留原先三个工作负载，从提交 `212580dccb654b8ef7b13758a13ae8995b005632`
提取并核对两份冻结输入，不使用当前多场景的 `bench/` 替代。需完整本地历史（含基线 `9e62e2ab`）。
正式计时须按仓库规范在独立服务器绑定 CPU 和内存；本地运行只验证功能及收据链，不授予性能资格。

```bash
tools=tests/supplemental
bash "$tools/relocated.sh" --current "$tarball" "$TAR_SHA" "$OUT/relocated" > "$OUT/relocation.log"
python3 "$tools/bench_replay.py" --current --repo . --archive "$tarball" \
    --archive-sha256 "$TAR_SHA" --out "$OUT/bench"
```

分别在两项运行成功时保留 `relocation.log` 和 `bench/public/SHA256SUMS` 的受信摘要。
用同版工具生成候选收据：

```bash
python3 "$tools/signoff_envelope.py" --current --checkout . --tools scripts \
    --checker "$tools/signoff_check.py" --run "$GATES" --archive "$tarball" \
    --anchor-sha256 "$ANCHOR_SHA" --exporter-sha256 "$EXPORTER_SHA" --archive-sha256 "$TAR_SHA" \
    --benchmark "$OUT/bench/public" --benchmark-sums-sha256 "$BENCH_SHA" \
    --relocation "$OUT/relocated" --relocation-log "$OUT/relocation.log" \
    --relocation-log-sha256 "$RELOCATION_SHA" --out "$OUT/envelope"
```

`signoff_check.py` 依据受信收据区分现版和历史输入。历史签收沿用原轮工具、SDK、输入和摘要，不加 `--current`。
候选收据不等于逐项签收；仍需按[验收规范](../acceptance/ACCEPTANCE.md)独立评审并交付裁决表、
`DELIVERY-SHA256SUMS` 和独立传递的信任摘要。`tests/trial/run.sh` 在构建前核对编译器和唯一归档，
再由两条消费路径对账。Wirestack 重放可用 `scripts/verify_wirestack_intake.py` 的 `--base-root`
指定原版源码树，其他分版参数见[版本矩阵](wirestack-matrix.md)。`--datagram-root` 使用 D-058 后、
D-059 前的完整树，包含 D-056 的 HTTP/1 和 gzip 源码；不能用 W4 收口后的源码替代。
校验器和历史清单仍从当前仓库读取。

## 1. 可声明的范围

| 范围 | 状态 | 依据 |
| --- | --- | --- |
| `oros` 纯库模块（`bytes`／`time`／`path`／`text`／`concurrent`／`io`）及静态测试设施 `oros.testing` | 对应历史制品可用；`oros.testing` 不进 combined | `E-P0-002` … `E-P1-014` |
| 固定容量内存管道（`pipeAsync`／`pipeDirect`） | 可用 | `E-P1-014` |
| Provider 扩展面（`CallContext`／`StopContext`／`ProviderEngine`） | 可用（叶子文件形态） | `E-P1-015` |
| 工具值包（`binary`／`text.fmt`／`text.parse`／`iter`／`algorithm`／`env`） | 可用 | `E-P2-001` |
| `oros.fs` 纯库面（后端选择与模式拒绝） | 可用 | `E-P1-022` |
| `oros.fs` ＋ `oros_linux` 适配器 | 显式静态选配，仅支持已存在文件的 `ReadWrite`；其他打开模式在取得文件前拒绝 | `E-P1-023`、`E-P2-089` |
| 数据与 CLI（`encoding`／`serialization`／`json`／`cli`） | 限内存编码／JSON、值树、显式 `Command` 与 `usage`；不授予新增流式入口、子命令、补全或宏资格 | `E-P2-002` |
| P3-02 配置与日志纯库切片（`csv`／`toml`／`config`／`log`） | 独立消费通过；范围有限 | `E-P3-002`、`E-P3-004` |
| `oros.url` | 静态／纯库 combined 外部消费验证了解析、回渲染、相对解析与规范化；不隐式提供 DNS、HTTP 或 TLS | `E-P3-003`、`E-P3-022` |
| `oros.http` 纯 HTTP/1.1 核心 | 无网络／TLS 后端可独立消费，核对请求预检、流式正文、响应归还；不授予 Linux 网络装配或 HTTPS 资格 | `E-P3-011`、`E-P3-025` |
| Linux 叶子文件 provider、TCP／OS pipe 流 | 已分别取得限定技术资格；显式选择正常静态归档，文件 M1–M36 不授予流资格 | `E-P1-017`、`E-P1-018`、`E-P2-037`（文件）；`E-P2-059`（流） |
| `oros.process` + Linux 显式静态进程后端 | 已取得限定技术资格；不含 `term` 应用、native combined 或其他 libc／平台 | `E-P2-087`，14 行行为矩阵与独立生产选配门 |
| `examples/process_tool` | 正常静态 file／stream／process 外部工具链；字面参数、双路限额、真实退出与回收 | `E-P2-089` |
| Linux `oros.net` 及明文 HTTP 装配 | 数值 TCP、独立 UDP、显式系统解析、HTTP/1.1；不强制链接未选后端 | `E-P3-030` |
| `examples/config_http` | 两段显式 TOML 按键选择来源，数值 HTTP/1.1 流式交付前缀；零拨号拒绝与正文截断有独立对端见证 | `E-P3-031` |
| 平台 | 仅 Linux x86_64 | `platform.txt` |
| SDK | 仅 Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative） | `sdk.txt` |

「可用」指在对应历史组合上构建、运行与外部消费断言通过，不是候选通过或 API 稳定性承诺。

## 2. 明确不在发布范围

| 能力 | 原因 |
| --- | --- |
| 全部 `P4` 包（`os`／`crypto`／`tls`／`random`／`uuid`／`semver`／`hash`／`numeric`／`cache`／`pool`／`glob`／`regex`／`compress`／`archive`／`db`／`metrics`） | 尚未实现 |
| 原生网络／进程的其他平台、后端或构建方式 | 文件、TCP／OS pipe、进程、数值网络各自按第 1 节的组合验收，不能互相代证 |
| TLS／HTTPS | 未选择 TLS provider；明文客户端拒绝 `https`，不降级发送 |
| `oros.term` | 可选，未启用 |
| Linux 以外平台、非 x86_64 架构 | 无证据 |
| STS 1.1.3 | 外部线程收尾崩溃，不批准 |
| 含 native provider 或 TLS 的 `cjpm combined` 制品 | `E-P0-012` 验证纯库二进制及 bytes／内存 I/O 外部消费，`E-P3-011` 另验无 TLS 的 HTTP 核心。两者都不是 native 或 TLS 的 combined 证据 |
| 派生宏（`serialization.deriving`／`cli.deriving`／`config.deriving`） | 未实现 |
| 浮点 JSON 数字 | 设计上不支持（只表示整数），见 `SUPPORT.md` |
| `oros.collection` | 尚无「有明确收益」的容器；当前全部复用 std |

## 3. 义务状态与证据边界

旧义务保留历史证据入口；`partial` 只证明注明的窗口。I1–I7 的现行判据单列，不由旧结果补齐。

| 义务 | 证据状态 | 证据或限制 |
| --- | --- | --- |
| NE06 单桥“暂不可写 → 对端断连” | 已验证（`E-P1-016`） | 两个独立 completion 在暂不可写期间同时排队、各结算一次；随后真实 `EPIPE`，binding 退役且 `Joined=1` |
| NE12 初始化中途停止、监听／候选连接退役次序 | 已验证（`E-P1-017`） | 探针等到原生侧已接收连接并读取 8 个 token 字节后才停止；退役 1 ms（修复前 5001 ms），`joined=1`、候选连接 EOF、listener 退役、native 状态回收 |
| M23 交接前的请求销毁 | 已验证（`E-P1-029`、`E-P1-032`） | 预留存储交付 native `ENOMEM`；两种外观各在已分配请求销毁后收到原错误。分别省略释放时，新断言各自失败。未模拟 SDK 对象实例分配失败。 |
| M25 实测窗口 | 旧窗口见 `E-P1-029`；长期实测仍为 `partial`；新增断言须匹配候选源码实跑 | 独立运行已生成记录的延迟交付与始终不放行的 watchdog 子进程。只记录实际观测区间，不声明任意时长均已实测。 |
| M25／PR27 无可信记录时的安全不变式 | 需核对候选源码中的全部相关转换 | 无同代、同身份的可信结果，adapter 不解除请求登记、不复制或 ack；未封存不得归还 host 槽、credit 和借用。仍占槽的绑定阻断宿主退出，未 ack 的记录另阻断 native 可销毁。此论证不是长期实测，观察窗口也不能替代该论证。 |
| 文件 M20：关闭与派送的两个窗口 | 已验证（`E-P2-037`） | `hm-m20-dispatch` 以停止回调固定已派送／未发布；`admittedFileRequestStoppedBeforeProviderInvokeSettlesBeforeClose` 用 `bindFile` 和 `@When[test]` 固定已接纳／未派送，断言 `publish-return < Close invoke < adapter shutdown`。原绑定只派送一次。 |
| I1–I7 的独立观察 | 历史映射与现行判据分别记录 | 每项须有独立证据；不能由退出码、入队／ack 次数或整体通过推导 |

### I1–I7 逐项证据入口

| 不变量 | 观测事件 | 场景 / 日志 |
| --- | --- | --- |
| I1 每个已接纳请求恰好一次公开结算 | 同一代仅一次公开提交；记录 `publish` 封存与公开提交的区别。已经入队、未委托和终结路径各自取证 | 委托文件读：`m11-seal` 的多观察者同一稳定结果、`nm-m36-byte-peak` 的一次封存／权威归还／首次成功观察；旧代拒绝见 `nm-m28-stale-record`。未委托、终结分别以 `nm-m23-alloc-fail`、M20/M33 的独立轨迹定位；同一结果稳定重放不能单独证明公开提交次数，委托文件读不外推其他接纳分支。 |
| I2 可信记录及权威归还先于公开 Completed | 按同一 key 核对可信记录、native `ack`、`publish` 封存；ack 和封存窗口分别断言 `isCompleted=false`、`await` 未退出、额度仍占用；归还权威后才可观察成功及已归还的额度 | `nm-m36-byte-peak` 的固定窗口及同代事件；`m36-reissue` 另证同一作用域立即续发。 |
| I3 原请求退役先于复制 | 原 worker 系统调用结束且不再访问本次载荷；复制前目的区保持哨兵，然后只复制有效前缀一次、保留后缀，最后 native `ack` 归还记录 | `nm-m36-byte-peak` 的 `worker-retired → before-copy destination=XXX → read-copy → ack → after-copy destination=AAX`；带停止的同代精确量和旧代拒绝由 `nm-m28-stale-record` 补证。 |
| I4 每方向只中转一次 | 恰好 1 次 `read-copy`、1 次 `write-copy` | `late-success.log` |
| I5 传输量精确 | `ack key=1 status=5 count=2`：注入失败仍保留真实 2 字节 | `failure-progress.log` |
| I6 控制路径不受业务额度影响 | `business-quota=occupied` 时 `control-admitted`，随后 `control-settled independent-of-business-credit` | `nm-m19-close-credit.log` |
| I7 收尾不假报 | `joined=0 not-destroyable` → `join-ready still-not-destroyed` → `final-confirmation-consumed joined=1 destroyable` | `nm-m7-final-join.log` |

`E-P1-018`（原始清单与日志保留）曾以 `smoke.log` 的 9 次 `submit`/`ack`、7 条 `publish`、未追踪的 2 笔 close、`ack < publish` 和合并日志的 `ack < read-copy` 做映射。它只能说明当时记录的事件，不能按现行语义证明公开提交次数、权威归还之前的不可见性或原请求退役先于复制。上表给出当代定向判据；限定平台的现行结果见[首版交付](first-delivery.md)。

### P1-10 出口点名的三项定向证据

| 要求 | 观测事件 | 场景 / 日志 |
| --- | --- | --- |
| EINTR 只在原请求仍获许可时重试 | `stop=true attempts=1 position=0`（停止后不重试）；`stop=false attempts=2 position=2`（无停止才重试并推进游标）；读写两方向各一组 | `p1-eintr.log` |
| close 先释放描述符再注入 `EIO` | `release-eio=preserved attempts=1`，健康、预取消、预超时三种入路上释放错误都被保留，且只尝试一次 | `p1-close-eio.log` |
| 交接前失败清理并交付原错误 | `submit=0 complete=0 ack=0 syscalls=0 slot-and-credit-reused shutdown=done`：原异常只发布一次，未入队、未 ack、未发系统调用，槽与额度可再次接纳 | `p1-authority.log` |

### 其他库层义务与范围边界

| 义务 | 历史判定 | 依据或限制 |
| --- | --- | --- |
| Async／Direct 缓冲包装 | 已签收（`E-P1-049`） | `async-buffers` 的共享槽、借用退役、缓冲进度与关闭断言；不扩大到其他 provider。 |
| 管道上的文本层、`leaveOpen` 所有权传播 | 已签收（`E-P1-049`） | `async-text` 核对 UTF-8、EOF 与错误进度；包装器所有权范围见 [P1-04 逐项断言](../engineering/PROGRESS.md#p1-04-验收记录)。 |
| `ByteBuffer`／`MemoryStream` 增长失败 | 指定 Daily 定向签收（`E-P1-050`） | `ByteBuffer.append/reserve` 与 `MemoryStream.ensureCapacity/write`：同一操作在 128 MB 堆成功、8 MB 堆抛原 `OutOfMemoryError`；失败的原对象保持状态并可继续使用。 |
| 同步 `copy` 多块背压 | 已验证（`E-P1-025` 及顺序断言） | `examples/sync` 用 2 字节缓冲复制 `abcde` 到每次只收 1 字节的 writer。每次读取（包括最后一次 EOF）先核对源偏移等于 sink 已收字节数；前一块尚未写尽时再读会失败。指定 Daily 独立消费 `PASS sync`，输入摘要 `2fda4432f91c2c2db2f2fa485ab3a5cce9e8a1d5ec5c8a041f7afc9a449ade4d`。 |
| 同步 `peek`／`view` 有效期 | 指定 Daily 定向签收（`E-P1-050`） | 五类容器验证查询和无动作调用不会改变已借视图；实际变更后重新借用，快照不随覆写改变。不要求失效的旧视图继续可读或抛异常。 |
| `oros.testing` 的托管晚完成与独立退役 | 指定 Daily 定向签收（`E-P1-051`） | `ScriptedRetirementBinding` 通过公开宿主分别控制停止、`publish` 封存与 `authorityRetired`。封存后操作不可观察，退役后失败量和额度才交付。原生 provider 的线程、fd 与 PID 另按对应矩阵取证。 |
| `a.stops` 首个停止类胜出 | 已验证（`E-P1-020`） | `stop-kind-order` 两轮：委托后「先取消、后到期」与尚未委托时「token 已取消、deadline 已过期」都锁存 `Cancelled`；把守卫改为「后到的 TimedOut 覆盖首个类」后该场景 `fail:1` |
| 正式 API 和原生制品无资格注入控制 | 已验证（`E-P0-011`、`E-P1-029`、`E-P2-087`） | 测试控制只对资格构建可用。正常 `.cjo` 外部消费分别拒绝旧类型、构造参数、方法与资格工厂；生产归档、file ELF、process ELF 的符号表均无对应定义或引用。 |
| Windows、macOS、aarch64 | `not-run` | 无环境 |

## 4. 复现方式

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-release.XXXXXX")
python3 scripts/release_runner.py --work "$work/run"
# 复核留存证据，无需重新构建：
python3 scripts/verify_delivery.py --anchor "$work/run/release-anchor.json" \
    "$work/run/daily" "$work/run/packaging-a" "$work/run/packaging-b"
```

`scripts/release_runner.py` 是受信执行入口，实际启动一次 Daily、两次不同目录的打包。各门退出成功才记录入口和收据的摘要；锚点在三个证据目录之外，应单独保管。`scripts/verify_delivery.py` 以该锚点复核共有源码、原始事件、重算的矩阵和两份实际制品。复制第一次打包不能替代第二次；不能防御同时重写签发器或受信锚点的一方。旧运行无锚点，不追授发布资格。

## 5. 历史声明措辞

`E-P0-015` 曾批准第 1 节列出的 Linux x86_64 组合，限 Cangjie Daily `1.3.0-alpha.20261126001016`。发布物包含纯库 combined、显式静态后端及两条外部应用；文件、TCP／OS pipe、进程和明文网络各有独立验收依据。

一次 Daily、两次独立生产构建和冻结版复核器均通过。受信三门锚点 SHA-256 为 `3a018691d64ac3435429582993d585000dea49e12d5db9ed0d4e2ff8c439bf03`，81 项制品逐字节一致。未选择 TLS／HTTPS、native combined 或其他平台／SDK。
