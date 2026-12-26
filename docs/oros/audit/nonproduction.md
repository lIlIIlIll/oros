# Oros P0–P3｜非生产文件独立审查

基线 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。以 `git ls-files` 盘点，行号取基线文件；并行工作树修订不冒充基线、历史 E 记录不授予候选资格。未改仓、未编译、未执行 SDK／示例／整门。已审 `consumer/` 四目录 88 文件不重读；见 分区记录 `consumer-evidence-report`。本页区分本轮亲读、其他分区明确完整阅读、仅选段；行数仅用于标识边界。

## 优先发现与最小反例

| ID | 优先级 | 证据、反例和最小验收 |
|---|---|---|
| NP-01 | **P2／证据映射** | `docs/oros/release-ledger.md:59–69`、`PROGRESS.md:198` 的 E-P1-018 仍以 `submit/ack/publish` 数量代证 I1 公开仅一次，以 `ack < publish` 代证 I2，甚至以 `ack < read-copy` 代证 I3。现合同 `docs/oros/native-io.md:423–435` 分离可信原 worker 退役、copy、ack、seal、权威归还、公开提交／观察。文件 `linux/src/linux.cj:481–509` 实际 copy 在 native ack 前。反例：保持相同 submit/ack/seal 行，但让可见结果在 `authorityRetired` 前提交或永不提交；旧 I1/I2 映射仍满足。反之正确 copy→ack 会被旧 I3 顺序拒绝。保留 E-P1-018 的历史定位，移除它对新不变量的当前证明；在文件 lane 同源、同 key 记录原退役→copy→ack→封存（观察仍 pending，额度仍占用）→权威和宿主资源归还→公开；另禁止重复公开、核对目的区前后哨兵。现存流 `SR-COPY` 不是文件代证。 |
| NP-02 | **P3／示例假窗口** | `examples/pipe/src/main.cj:275–295` 立即 `requestCancel`，允许 child 直到取消后才首次调用 read；此时预停止直接 `Cancelled(0)`，全部断言仍可绿、没有阻塞读或作用域退出排空。标题及 `examples/README.md:64` 均写得更强。替换为独立 observer、以同方向 `Busy(0)`（或现有私有 gate）证已接纳并 pending；若要证明退出排空则在拥有者作用域丢弃句柄、正常和异常退出分别验证，断言退役前未退出、返回／原异常和 dst 哨兵。当前 `core/src/io/pipe_test.cj:80–130` 用 Busy + 手动时钟固定 pending，只补 timeout 窗口，不能直接升级为 scope drain。相邻 `abortDuringClosing:385–413` 两种时序都可通过，只能证明实际撞到的一种；`publishedPeekContent:523–537` 只证明已 await 后的旧视图有效，不证明封存成功到首观察者恢复的窗口。 |
| NP-03 | **P3／恢复内容见证不足** | `examples/sync/src/main.cj:194–209` 的 `copy` 读／写偏移与 pending 长度正确仍可能返回同长错误后缀；写失败夹具只报告计数，没有独立 sink 字节对照。改成同长替代后缀（例如把 `bcd` 错作 `abc`）旧断言可全过。用写端真实保存已接受前缀，比较 `CopyException.pending` 精确值；再改写调用者 scratch 并确认 pending 独立。`storage_qualification.cj:61–235` 的 roomy/capped 确实比较原始 OOM 类型、原对象可复用及头尾样本；保留大小与头尾、只弄坏中段可通过。扩大见证用大对象原地逐字节/分段哈希，不在 capped 子进程再复制大数组。`scripts/validate_packaging.sh:119–145` 已验子进程状态、每容器两个具名拒绝与 roomy 无拒绝；这里不指控 shell 只数 marker。 |
| NP-04 | **P3／规范与可消费形态** | `docs/oros-io/interfaces.md:586,630,1496` 没有列同步 `MemoryStream` 的 `Flusher`，但 `core/src/io/memory_stream.cj:13,185` 已实现公开同步 `flush`（无 pending，无操作）。反例：`let f: Flusher = MemoryStream(); f.flush()` 与表相反；不改 `Resource` 栏，也不把同步结果外推到 Async/Direct。`examples/README.md:64` 同时说两个 facade 的 Busy 同步抛，而 Async 拿已完成的失败 `Operation`、到 `.await()` 才抛，参见 `async/interfaces.md` §5 和独立 pipe 用例。`AGENTS.md:21` 指导新代码注入已由 D-009 删除的 `ClockPort`。`TRACEABILITY.md:7–17` 把 `oros.io` 画成独立 manifest 依赖：实际只有 `core`（包含 `oros.io` 子包）和依赖它的 `linux` 两个生产 CJPM 模块，`consumer` 是依赖二者的资格 executable。以独立消费者当前导入／清单改正，而不是重造旧 ABI 或独立模块。 |
| NP-05 | **P3／历史与候选状态串用** | `docs/oros/{native-io,provider}.md:3` 仍称 R1/R2 未实施／验证；`provider-resource-kinds.md:1,174` 又与自身 `:257,272–274` 的限定历史记录不符；`docs/oros-io/design.md:3` 写未有 `oros.io` 实现，和它角色相同的同步/异步规范用现在时写「尚未实现」，而多个独立例直接依赖。`docs/oros/progress.html:76–104,227` 可直接看到 P0-03 81 件「已独立签收」，却要读 footer 才知道是无日期/源码关联的静态快照；远离源 Markdown 单独打开时，旧批准很容易被误用。保留独立图及依赖关系，给醒目的绑定证据 ID/源码库存和候选状态入口；规划条目写提案基线，资格引用实际同版来源，不重开规范约束、不扩大 SDK/平台或 P4。FS 标题和 R1/R2 resource-kind 标题已经有其他分区修订，不算本报告新增的生产改动。 |
| NP-06 | **P3／纯工具外部断言** | `examples/tools/src/main.cj:358–374` 对 `chunk` 只数三块：能把最后 `[5]` 换成 `[0]` 仍过，且导入的 `groupRuns` 没有独立例断言。`:526–533` JSON 溢出只判 line=1/column>0，错指同一行其他字符也绿；`:582–608` CLI 注释称 offending token，但多数只要求 `UsageError`。补精确内容／残块及空输入，锁定 JSON 溢出点／CLI 错误对象的实际可观察字段，不把内部中间格式钉成 API。跨源 TOML/config 同源碰撞漏测已归 PD，详 分区记录 `PureData-report`。 |

## 顶层门与义务归属

- `scripts/validate_packaging.sh:107–148` 正常静态示例保留 exit/独立 `PASS`，`sync` 再在独立 roomy/capped 进程核查 exact marker，`pipe`／`tools` 走普通消费。包装门的 PASS 证明所选实例的 assert 被执行，不替代 `behavior.md` 的已接纳 vs 预拒绝、封存 vs 公开、协议错误进度或复杂度证明。
- `scripts/validate.sh` 与 `scripts/matrix.py` 管文件 M1–M36、SR/PROC/NET（见 consumer 专表）；`testing/retirement`、`sync`、`tools` 与 `pipe` 包装案例并非文件 M 行。`examples/linux_file` 持有同一宿主的真实 file + OS pipe 两类绑定，能证明实际 I/O 和关闭隔离；不同时扣住两 lane 的普通额度，不代 `stream-mixed-{bytes,credit,slack,...}`。不将流项移入文件范围。
- 运行中断专题（不是基线报告）：`whole-daily3` 的两个 M36 case exit 0，matrix 实际失败在 reissue 两路输出顺序。修补及五项错误次序负控见 分区记录 `Fixture-M36-order.patch`、分区记录 `Fixture-M36-order-regression.py`。原日志 reissue 拒绝，内存修复传输顺序后的解析器正控通过，不能称新运行通过。

## 文件盘点｜治理、规范、入口

`本`＝本轮源码阅读，`复`＝指定分区的完整文件核对或补齐；选段明标。文档链接做了相对**文件**目标比对；没有浏览器渲染、锚点或远端内容验证。提案 tar 本来不是全仓，离线亲取 tar 的链路另见 Delivery。

| 文件 | 已读范围／关注义务／缺口 |
|---|---|
| `.gitignore` | 1–13 复 Delivery；过滤 target/本地输出，不当编译输入清单。 |
| `ACCEPTANCE.md` | 1–44 复 Delivery；冻结范围、五门和原始轨迹；证据缺失不能被绿灯覆盖。 |
| `AGENTS.md` | 1–50 复 Delivery；仓内用例/注入边、原进度；:21 旧时钟名（NP-04）。 |
| `DECISIONS.md` | 1–83 本；D-005/D-007/D-009/D-012/D-013：真实退役、终结保留、时钟共享及资源释放，不重新引入旧别名。 |
| `IMPLEMENTATION_PLAN.md` | 1–98 本；P0–P3 前置验收依赖，不等同链接依赖；未用纸面计划代运行。 |
| `LICENSE` | 1–202 复 Delivery；Apache-2.0 再发行 §4；不自行授予上游来源权利。 |
| `PROGRESS.md` | 本 1–47、198、235–285、308–341；Delivery 1–88、224–238；大段历史流水未逐字复核，原 E 引证未重跑。:198 现时序映射失效（NP-01）。 |
| `ROADMAP.md` | 1–17 本；目标、非目标和 plan/progress 界面；未外推 P4。 |
| `SUPPORT.md` | 1–98 复 Delivery；平台/SDK、normal vs combined、技术资格 vs 分发；历史 ID 不是本候选放行。 |
| `THIRD_PARTY_NOTICES.md` | 1–64 复 Delivery；固定来源、RFC 文书及保留对象；无外部权链复验。 |
| `TRACEABILITY.md` | 本看 1–212 各节，长表仅已展开义务，部分长行视图折叠；复 Delivery/PureData/IOCore 定向行。实际 manifest DAG 错（NP-04）；未把历史行当候选结论。 |
| `docs/oros/design.md` | 1–115 复 Delivery；十四篇规划边界、独立接入；:3 的规划基线与当前可消费状态应分列。 |
| `docs/oros/foundations.md` | 1–323 本，ByteView 重叠、时钟域/取消、结构化作用域；成本主张不能用字节值证明，读例中契约片段未编译。 |
| `docs/oros/fs.md` | 1–183 复 Delivery/LinuxIO，打开模式、错误传播、从纯库到 Linux 的显式边；旧导言及全 IOException 与实际相反（DEL-04）。 |
| `docs/oros/native-io.md` | 本 1–560，重点 §1.1、3、5–9、12.3–12.8；区分进度、EOF、worker 退役/ack/公开、独立混合 ledger；导言 NP-05，现 I1–I3 与账本 NP-01；没有复验上游 libuv 或底层独立平台。 |
| `docs/oros/packages.md` | 1–146 复 Delivery，另复 PureData 的 streaming 责任；生产依赖不是资格前置，规划流式 JSON/encoding 无当前包装证据。 |
| `docs/oros/platform.md` | 本 7–25、44–122，复 Delivery 主文；接入四资格、精确失败进度、Linux／SDK 边界；未复验长表外链或标准 SDK 实现。 |
| `docs/oros/process.md` | 1–25 复 Delivery；exit、EOF、close、原 PID reap 四事实；正常应用 E-P2-090 的 ECHILD 负控缺口不由测试版替代。 |
| `docs/oros/progress.html` | 1–230 本；静态 CSS/SVG、自含无 JS、有 desc/tabindex/print，抽查 P0/P1/P2/P3 前置与实施表未见实质反向边；状态快照未绑定（NP-05），未验证屏幕阅读器或浏览器。 |
| `docs/oros/provider-resource-kinds.md` | 1–286 本（§7 特长轨迹表按必要项展开，与 Consumer 矩阵交叉）；显式资源剖面、首次终结预留、后到原因只流、P2-03 混合范围；导言／§7 与历史实施页时态不符（NP-05）。 |
| `docs/oros/provider.md` | 1–778 本按章核对，公开接入、借用/记账、通知/作用域、封存后观察者、PR01–38；:3、:720 的待实施标签须区分规范目标与同版证据。没有执行每条 PR。 |
| `docs/oros/release-ledger.md` | 本 HEAD 1–75、93–110，其余复 Delivery；发布片范围／明确未签、I1–I3 旧见证的逻辑缺陷（NP-01）。 |
| `docs/oros/wirestack-intake.md` | 1–86 复 Delivery；固定源树与 RFC 导入范围；未重新获取上游或逐文件比特复证。 |
| `docs/oros/wirestack-interfaces.md` | 1–59 复 Delivery；纯 HTTP、解析显式选择、native 分网及不默认链接；未在外部目标重建。 |
| `docs/oros/wirestack-migration.md` | 1–37 本/复 Delivery；WS-03/04/06 旧合格的具体明文资源，:7 行规划语态需标起始点，不授予 WS-05。 |
| `docs/oros-io/design.md` | 1–274 本按节；无全能 IOStream、拥有/借用、逻辑位置、复杂度；:3 状态过时，不把契约片段当可编译样例。 |
| `docs/oros-io/interfaces.md` | 本 1–170、301–416、504–773、1104–1258、1283–1507；已查基础接口/错误、内存、工具/文本、能力矩阵（NP-04）；其余定义与包装细节未全文，参 IOCore 的分支证据。 |
| `docs/oros-io/behavior.md` | 本 1–104、184–225、389–428、498–527、558–616、678–751；抽同步短读、进度、缓冲、工具、文本 fault；未闭合其余场景与 `examples/sync` 一对一映射。 |
| `docs/oros-io/rationale.md` | 本 1–29、275–303、326–373；角色边界、UTF-8 保留量和成本；其余设计否决项未逐行。 |
| `docs/oros-io/async/design.md` | 1–252 本；Async/Direct 共用状态、挂起、不无谓分配、已发布 peek 和停止；成本未测。 |
| `docs/oros-io/async/interfaces.md` | 本 1–97、132–375、571–870、1039–1077、1119–1257；借用、awaiter、槽、内存、停止及关闭；未把中段组合／半关闭／文本全签给 baseline。 |
| `docs/oros-io/async/behavior.md` | 1–317 本；51 场景、scope 退出 46 及 EOF/reset/容量/竞争前提；并发平台 At 49 类型的多槽能力须由具体 provider 声明，不能用已签单槽文件泛化。 |
| `docs/oros-io/async/rationale.md` | 本 1–28、116–174，复 Delivery 末节；双外观而非平台模型双实现、无时间/复杂度实测；其他对比段未全文。 |
| `scripts/matrix.py` | 1–1362 基线复 Delivery/consumer，M36 工作快照另读谓词与真实日志；区分文件、stream、进程/网络；假通过窗口见两份专表。 |
| `scripts/release_inputs.py` | 1–931 复 Delivery；源码库存／编译 overlay／证据 allowlist；分发闭包与链接报告缺口见 DEL-01/02。 |
| `scripts/release_runner.py` | 1–159 复 Delivery；实际三门及冻结边界；额外 overlay 选项晚拒绝（DEL-05）。 |
| `scripts/release_selftest.py` | 1–607 复 Delivery；用 stub 测拒绝路径，不证明发行；原归档文件占位暴露 DEL-03。 |
| `scripts/validate.sh` | 1–399 基线复 Delivery/consumer；原始 exit、timeout、资格编译及分派闭包详 consumer。 |
| `scripts/validate_packaging.sh` | 1–571 复 Delivery；正常消费/符号归档/真实对端/存储 A/B；不含探针 FFI 资格。 |
| `scripts/verify_delivery.py` | 1–391 复 Delivery；复算受信三门及日志／制品，不靠 summary 绿；归档 payload/元数据缺口 DEL-03。 |
| `linux/build_native.sh` | 1–69 复 Delivery；生产归档五成员，不选 `OL_TEST_PROBES`，发布许可复制；不是 CJO 生成。 |
| `core/cjpm.toml` | 1–6 本/复 Delivery；生产静态 `oros`，无独立 `oros.io` 清单。 |
| `core/cjpm.lock` | 1–3 复 Delivery；没有外部 requires，不表示实际 SDK 指纹。 |
| `linux/cjpm.toml` | 1–16 本/复 Delivery；生产静态 `oros_linux` 直接依赖 `../core`；`1.1.3` 不等于已验证 SDK。 |
| `linux/cjpm.lock` | 1–3 复 Delivery；没有外部 requires，不展示 archive/SDK 身份。 |
| `linux/src/cfg.toml` | 1–2 复 Delivery；平台编译选配，实际正常选配需符号与独立 ELF 佐证。 |
| `consumer/cjpm.toml` | 1–17 本/复 Delivery；资格 executable 依赖两个生产模块、显式 process/native，不是发布模块。 |
| `consumer/cjpm.lock` | 1–3 复 Delivery；本地兄弟包/探针不是 lock 证明。 |
| `consumer/interop/config_http_interop.py` | 1–286 复 Delivery/HTTPTime；独立 HTTP peer+退出/额外字节/关闭，非通用 HTTP 或 TLS 证明。 |
| `consumer/interop/http_interop.py` | 1–98 复 Delivery/HTTPTime；两个方向真实通信、正文、终止及坏连接隔离。 |
| `consumer/interop/process_tool_interop.py` | 1–410 复 Delivery；原进程 /proc、stdout/stderr prefix、waitpid 独立见证；未覆盖正常应用的 ECHILD 阶段。 |

## 文件盘点｜外部示例

| 文件 | 已读范围／关注义务／缺口 |
|---|---|
| `examples/README.md` | 1–156 本/复 Delivery；正常脚本、SDK 与 `OROS_NATIVE_DIR`、独立 Python 对端以及 exit/限额。pipe Busy / scope 文案须跟已证事实（NP-02/04）；不授予原型正式发布资格。 |
| `examples/bytes/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/bytes/cjpm.toml` | 1–9 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/bytes/src/large_overlap.cj` | 1–25 复 Delivery；跨 2 GiB 复制边界和末端值，不是速度证据。 |
| `examples/bytes/src/main.cj` | 1–91 复 Delivery；共享别名、Unicode 字节、切片/范围与重叠、独立快照。 |
| `examples/bytes/src/storage.cj` | 1–98 复 Delivery；扩容、清空/转移、精确搜索；无静态测量不能判复杂度。 |
| `examples/concurrent/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/concurrent/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/concurrent/src/main.cj` | 1–173 复 Delivery/HTTPTime；取消/作用域、容量，释放前无 latch 保证 acquire/send 已阻塞（:113–122,141–149）。 |
| `examples/config_http/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 基线无跟踪 lock。 |
| `examples/config_http/src/main.cj` | 1–157 复 Delivery/HTTPTime；有限正文、+1探测、原异常/回收优先级；对端在 Python，不是客户端单方 marker。 |
| `examples/config_http/src/settings.cj` | 1–60 复 Delivery/HTTPTime；A/B 源逐键、数值明文 origin、HTTPS 在拨号前拒；不是通用 URL 语法覆盖。 |
| `examples/fs/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/fs/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/fs/src/main.cj` | 1–107 复 Delivery/LinuxIO；模式逐项拒绝、无后端与已声明模式路由；假的纯后端不是内核 errno 见证。 |
| `examples/http_core/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/http_core/cjpm.toml` | 1–10 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/http_core/src/main.cj` | 1–25 复 Delivery/HTTPTime；内存分块请求和 remainder，不能证明真实 trace 或 native。 |
| `examples/http_loopback/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/http_loopback/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 |
| `examples/http_loopback/src/main.cj` | 1–536 复 Delivery/HTTPTime；真实 TCP，两模式及截断／错误隔离／复用；对端合验准则另在 interop。 |
| `examples/linux_file/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/linux_file/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 |
| `examples/linux_file/src/main.cj` | 1–85 复 Delivery/LinuxIO；同宿主两个真实绑定，file 和 pipe 均 I/O，关闭一侧不动另一侧；未占满 ledger。 |
| `examples/path/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/path/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/path/src/main.cj` | 1–102 复 Delivery；词法 POSIX、NUL 与 join 判界，不是 fs/symlink 验证。 |
| `examples/pipe/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/pipe/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/pipe/src/main.cj` | 1–695 本全文；容量/FIFO/回绕、入路优先级、停止/终结、视图样例。:108–116 暂空后只断数量不查 z；:250–273 只证当前写零进度以及上一笔内容保留；scope/Closing/peek 窗口 NP-02。 |
| `examples/process/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/process/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 显式 process cfg。 |
| `examples/process/src/main.cj` | 1–29 复 Delivery；真实 tee/cat 管线、双路观测量与两个 exit，未测竞争 reap。 |
| `examples/process_policy/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 基线无跟踪 lock。 |
| `examples/process_policy/src/main.cj` | 1–30 复 Delivery；命令快照与纯策略；无需 native，不证明实际零 spawn。 |
| `examples/process_tool/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 显式 process cfg。 基线无跟踪 lock。 |
| `examples/process_tool/src/cli.cj` | 1–61 复 Delivery；位置参数、上限及绝对路径；真正零副作用由对照探针验证。 |
| `examples/process_tool/src/input.cj` | 1–61 复 Delivery；受限文件/解码和 JSON 字符串形态，使用既有文件，不暗写输入。 |
| `examples/process_tool/src/main.cj` | 1–38 复 Delivery；组合入口与退出优先级；退出 0 不代原 PID 回收。 |
| `examples/process_tool/src/output.cj` | 1–49 复 Delivery；两路前缀/进度/exit 分开；消费者须检查退出码。 |
| `examples/process_tool/src/pipeline.cj` | 1–218 复 Delivery；有限捕获、后续排空、取消观察者与收尾、保留次生错误；正常应用的 ECHILD 负例未闭。 |
| `examples/pure_io/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/pure_io/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/pure_io/src/main.cj` | 1–44 复 Delivery；闭包 sink 独立观察字节、关闭一次；不合取下层线程/链接其他义务。 |
| `examples/resolver/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/resolver/cjpm.toml` | 1–20 复 Delivery；相对 `../../core`/`../../linux`、显式 `OROS_NATIVE_DIR`，不与探针 archive 互换。 |
| `examples/resolver/src/main.cj` | 1–236 复 Delivery/ProcNet；显式解析器、可控本地名、异域/超时/取消及槽复用；未证外网 DNS 或同一时钟全部故障。 |
| `examples/sync/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/sync/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/sync/src/main.cj` | 1–351 本全文；共享视图／定位、cursor 洞、Short copy 真字节，catch 仅验 pending 长度（NP-03）；textLayer 合法 CR+b 无 malformed 后继/未消费的真值。 |
| `examples/sync/src/storage_qualification.cj` | 1–380 本全文；按方法独立 roomy/capped 分叉及正 OOM、同实例复用；给十余 MB 的中段未校验，单端点/长度不能证全内容（NP-03）。视图验证确实在非失效查询与合法覆盖前后查快照。 |
| `examples/testing/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/testing/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/testing/src/main.cj` | 1–128 复 Delivery/HTTPTime；fake 时钟、脚本短量/精确失败前缀、分派；脚本不能替真实 OS 代证。 |
| `examples/testing/src/retirement.cj` | 1–682 复 HTTPTime 全文；实际公开 ProviderEngine＋脚本化权威、封存 pending 与真正归还独立，不能证明实际 native worker / syscall。 |
| `examples/text/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/text/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/text/src/main.cj` | 1–63 复 Delivery；码点/字节偏移、ASCII 可逆与非法输入；不是任意 Unicode 平台保证。 |
| `examples/time/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/time/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/time/src/main.cj` | 1–143 复 Delivery/HTTPTime；自写 Clock 的时刻、域不兼容、到期回调；不替 `ManualClock` 并发注销。 |
| `examples/tools/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/tools/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/tools/src/main.cj` | 1–959 本全文；字节/端序/游标、错误偏移、稳定排序、parse/format、CSV/TOML/JSON、CLI、来源与 log；NP-06 及 PureData 的同源路径碰撞。 |
| `examples/url/cjpm.lock` | 1–3 复 Delivery；版本 1、空 requires；不能用 lock 代 SDK/归档身份。 |
| `examples/url/cjpm.toml` | 1–16 复 Delivery；相对 `../../core`，纯示例未显式链接 native。 |
| `examples/url/src/main.cj` | 1–355 复 Delivery/PureData；RFC 相对解析基准与规范化，该表不能遮盖裸括号、非法 `%` 或绝对路径点段漏洞。 |

剩余未证：同步/异步长规范上表未列区间、完整历史账单及实际制品、链接锚点/浏览器、外部 SDK/平台与上游。`docs/oros/audit/*` 等并行新增不在基线；生产 core/linux 实现的测试属各既有分区，未在此重复授证。
