# Oros P0–P3 分区独立审查：发布、验收、选配与许可

审查基线：`9e62e2ab5e67e83ae3db9335ee2a92402130d763`，按父任务给定的初始干净树；以下为源码判定。未运行构建、案例、release self-test、打包、SDK 或基准，未改仓。历史 `E-P0-015` 等只用于辨认旧范围，不能给审查基线或并行修复授予 `pass`。工作树中后续并行变动不是此分区的变更；以报告行号所读快照与补丁标签为准。

## 确证发现（按影响）

### DEL-01 P2｜四个 combined 外部消费方可实跑，但对外交付目录自带构建机路径，历史移交包又漏其消费闭包

- `scripts/validate_packaging.sh:223–249` 生成实际依赖 `../oros` 的四个独立项目，清单 `:234` 含绝对 `--trimpath=$work/source`。`scripts/release_inputs.py:457,509–513` 用同一绝对 option 验证，意味着直接拷贝 `source/combined-delivery` 不合隐私要求。`scripts/validate_packaging.sh:535–569` 的公开候选仅列 `.so`、`.cjo`、许可证/声明、已构建 ELF、lock 等；四个项目的 `cjpm.toml` 与 `src/*.cj` 不入散列/扫描，`scripts/verify_delivery.py:79–101,295–312` 甚至不允许手工把它们加进现有制品清单。`PROGRESS.md:232` 明确旧移交包只含 81 项及清单。因此旧包不泄露上述清单（因未收录），但也不能声称包含四个可从发布件重建的示例；也不能以整个 evidence 根补齐，那里含原始日志、证书式证明之外的目标输出及路径。
- 最小正常反例：在两个不同磁盘工作目录正常完成 gate；取只含 `artifacts.sha256` 名下文件的移交包，进入 `source/combined-delivery/bytes` 重建，找不到 `cjpm.toml` 和 `src`。改为原样复制 `source/combined-delivery`，读取其中任一 `cjpm.toml` 可得到原构建机绝对目录。两种都不是“可分发、独立可复现的 combined 示例闭包”。`.so/.cjo` 本身是已定义的产品候选，与能否重建样例分别裁决。
- 验收：运行同 SDK 两门；将制品按 allowlist 搬至从未存在的新目录，具备四个相对 bin-dependencies 清单和源码，扫描整个公开树不含构建根；从新目录单独构建运行 `bytes` 或 `http_core` 并检查仍实际加载移交的 `liboros.so`。替换公开清单为私有构建清单，或从两份制品清单同时省略一个公开源/清单，quick self-test 必须失败。建议采用 分区记录 `Delivery-patch-combined`；打包脚本保留原清单为私有编译见证，正式目录使用相对模板，并将完整样例闭包入散列。

### DEL-02 P2｜受信三门收据不保留证明选配/无污染的符号、动态依赖和归档原始报告

- `scripts/validate_packaging.sh:90–98,107–120,213–242,264–289,291–299,327–355,381–404,439–447` 先实际运行 `nm/readelf/ar`，并根据结果失败或放行。报告 `archive.members`、`archive.symbols`、`archive.undefined`、`*.dynamic`、`*.symbols` 都不在 `scripts/release_inputs.py:109–156` 白名单，`events.sha256`（`:711–729`）和 `artifacts.sha256` 也不收；`scripts/verify_delivery.py:364–369` 不重算链接判据。反例：留住所有门、制品/receipt 和外部锚点，清理两包装目录的这些报告，正式 `scripts/verify_delivery.py` 的整个可达路径既不打开也不检查它们，依旧可 `PASS delivery`，但发布审阅者所需的逐项链接原证据丢失。相同问题适用于 Daily 的非场景构建日志（见未决）；它不能用原始事件覆盖来补链路报告。
- 验收：任一所需报告从完整目录缺失或改字节都拒绝；完整目录仍通过；差异不混入可复现产品集合。分区记录 `Delivery-patch-evidence` 将归档和各产品的链接报告纳入 bound event 集，带删除 archive/ELF 两个负例。发布时只保留审过的日志投影或私下提供完整原证据，不把路径泄露换成证据完整性。

### DEL-03 P2｜规范 tar 和 native 许可证未被外部复核绑定到冻结的内容与归档元数据

- 生产门正确在现场按 `scripts/validate_packaging.sh:32–35,58–69` 构造 14 篇提案、6 篇 companion、2 许可/声明的 ustar，立即比较名单、解包核对文件摘要；`linux/build_native.sh:69` 正确复制根 LICENSE。外部 `scripts/verify_delivery.py:295–312,364–369` 只检同一散列及必有路径；`scripts/release_inputs.py:794–807` 校验源码、combined、日志，没打开 tar，也没比对 `native/LICENSE`，对照 combined 的两份文书确有 `:458–466` 输入相等检查。`scripts/release_selftest.py:202–208,211–216` 明确会用文件名文本伪充 `oros-specification.tar`、`native/LICENSE`，其 `:317` 正例可达，直接证明这个外部验证缺口；不是声称受信的现生产 shell 已生成坏 tar。
- 最小反例：正常签发器/模拟发行入口收到两个相同内容的非 tar 文件或两个成员同名但 payload 内容错误的 tar，两轮 receipts 与 artifacts 都一致，独立复核误当规范有效；或两个 `native/LICENSE` 都不是冻结的那一份。验收：正确 22 项 ustar 可验，实际归档缺页、多页、错字节、非预期归档名字/所有者或本机元数据，以及错误 native 许可都应拒绝；退化样例不能通过两轮相等绕过。采用 分区记录 `Delivery-patch-evidence` 中 Python tar 内容读取（不解压至路径）、元数据、输入散列以及 native 许可比对，带共享错误制品/重锚的定向负例。需在目标环境额外核对 GNU tar 生成的 ustar 头符合预期记录。

### DEL-04 P2｜规范打包的 FS companion 自相矛盾，公开 API 用户被明确告知不存在的事实

- `docs/oros/fs.md:3` 当前“仓库里没有任何 `oros.fs` 源文件、不得列可用”，而同一发布页 `:173–183` 记录可用实现、模型与验证入口，`docs/oros/release-ledger.md:15–16`/`SUPPORT.md:32–33` 明确有纯库+Linux 适配范围。`examples/fs/src/main.cj:57–105` 公开 `openWith` 负载真实用到；`examples/process_tool/src/input.cj:10–20` 正常公开入口用于真实文件。`fs.md:102` 又把“所有失败”写成 IOException，`fs.md:125` 和独立消费明确未声明模式在触资源前抛 IllegalArgumentException。`:121` 的 13 个静态消费对象数也不是当前 producer `scripts/validate_packaging.sh:108` 的 14 项。章节是 runtime 可查事实，不能以“规范历史提案”搪塞（导言没有标成历史，且引用当前账本禁用）。
- 最小正常反例：纯 `oros.fs` 消费调用 `openWith(Some(onlyReadWriteBackend), path, OpenMode.ReadOnly)`，不链接 native，触发 IllegalArgumentException 而不是所声称“没有 API”或 IOException。验收：新规范包里的导言/异常约定与纯 FS 独立消费、`fs-open` 和后端发布账本同一范围；不得扩到未实现模式。文案补丁见 分区记录 `Delivery-patch-docs`。`docs/oros/design.md:3,8,24`、`packages.md:3,135`、`platform.md:3,21,54` 相似措辞，但设计背景可明确保留为“本提案区别于发布现状”；不应把它们当成当前制品真值。

### DEL-05 P3｜发布 runner 的 `--overlay` 无可成功执行的额外替换，且晚失败

- `scripts/release_runner.py:113–129` 公开接受并锚定 `--overlay SOURCE:TARGET`，对于未声明 target 只警告，`run_gate :83–89` 调用 `scripts/validate.sh` 时只传目录；`scripts/validate.sh:73–80` 只应用源码 `DAILY_OVERLAYS`。新的有效目标经过三门后在 `scripts/release_inputs.py:608–611` 因目标缺失拒绝。与默认相同的目标先因重复 `:545–547` 拒绝，所以没有有效的额外配置。最小调用：指定已有 `consumer/qualification/m23_completion_storage.cj` 到一个新的 `core/src/...cj` 目标和新的 `--work`；会实际消耗一次 Daily、两次生产构建，才暴露不支持的功能。验收：保留源码默认替换通过；不支持的 CLI 在创建证据目录或调用任意门前退出 2；若要支持，必须传给真实 Daily 应用并保留正反证。不为脚本平行增第二套替换协议，建议删无效 flag，使用源码声明；补丁与快速 fixture 在 分区记录 `Delivery-patch-docs`。

## 逐文件实际核查（实现、观察、边界）

| 文件（完整阅读，除注明） | 本轮逐文件核对 |
|---|---|
| `scripts/release_runner.py` | 对真实三命令、运行前后冻结 inventory、目标新目录、原子 anchor、未成功不写该 gate 和末尾复核；非 snapshot copy、无提交 ID、无工具链实际字节绑定；见 DEL-05。 |
| `scripts/release_inputs.py` | 校验 relative/manifest、唯一 trimpath 和原件/编译副本、资格 overlay、combined 源/输出/清单、required logs；控制 Cj/native 编译输入的清单边界，记录磁盘改动检测；文件名枚举 `.cj/.c/.h/cjpm.toml` 与额外 `cfg.toml` 显式，不把已提交 lock 当编译输入；见 DEL-01/02/03。 |
| `scripts/verify_delivery.py` | 三收据位置与 hashes，冻结共同/各门源码，工具输出文本同一，独立重算镜像中的矩阵并逐字节比；二包装制品等值，拒绝同收据复制；受信签发器，不宣称对篡改受信锚点安全；见 DEL-02/03。 |
| `scripts/release_selftest.py` | stubs 证明证据判定，不证明实际发布；负例覆盖副本、缺日志/输入、overlay、漏制品、编译树漂移、矩阵删行和运行中源码漂移；原始 tar/许可证占位暴露 DEL-03。 |
| `scripts/validate.sh` | 输出路径新建；SDK pin；源码 sha 后复制并自验；core 单测，资格替换而不是生产包扩大；注入 `OL_TEST_PROBES`、链接 consumer，managed pipe 独立编译；逐场景退出和负编译、C 工具/进程/网络/解析探针、watchdog；矩阵失败与场景失败分开，成功才签名。无实测。 |
| `scripts/validate_packaging.sh` | 静态纯库消费在未构建 native 前，byte 2GiB 边界和存储 OOM 控制；纯 combined 安装后重新 link；缺 archive、移除具体 member、正负符号及生产外部不可见 API；真实混合 Linux、独立 HTTP/进程/配置对端；隐私路径检查只圈 artifact 白名单。见 DEL-01–03。 |
| `scripts/matrix.py` | 通读文件 M1–M36 case/trace（含 M34 两条迁移），SR/PROC/NET 分组、非空现象匹配及按阶段顺序；出口 1/3/0 独立。`:614` 的缺省 `True` 表示若干文件行依赖外部场景断言，重算不能替代检查夹具本身。`:54–55,74–75,1268` 多次读解相同日志（复杂度随断言数乘日志大小；不是性能基准）。`:10–11` 通过 dict 覆写重复场景；正式 verifier 会再次查重 `scripts/verify_delivery.py:253–257`，单独 Daily 重算没有独立查重。M25 watchdog 只给固定扣留窗口，不能升级为永久失联。没有修改 matrix。 |
| `linux/build_native.sh` | 5 个独立 C 对象、`-fdebug-prefix-map` 双映射、`ar rcsD`、test-only 符号拒绝、复制根 LICENSE；不生成 Cangjie 模块或发行清单。 |
| `LICENSE`、`THIRD_PARTY_NOTICES.md`、`docs/oros/wirestack-intake.md` | 逐文件读 Apache-2.0 §4 再发行条款、Wirestack 固定 SHA/来源映射、RFC 3986 两张表与完整文书、第 1 批不选 AWS-LC/PSL/HPACK；未联网验上游权利链或做法律结论。 |
| 全部 23 份 `cjpm.toml`、20 份追踪 `cjpm.lock`、`linux/src/cfg.toml` | 包名、版本字段、静态/可执行类型、相对依赖、`OROS_NATIVE_DIR`/`--cfg=orosProcess=enabled` 逐件。各例 20：bytes/concurrent/config_http/fs/http_core/http_loopback/linux_file/path/pipe/process/process_policy/process_tool/pure_io/resolver/sync/testing/text/time/tools/url；其余 core/linux/consumer。17 个示例和三个兄弟包 lock 为 `version=1`、空 `[requires]`；config_http/process_policy/process_tool 无追踪 lock，由构建生成。`linux`/`consumer` manifest `1.1.3` 不等于已验证 SDK；正常示例不使用 consumer 的探针 archive。 |
| `ACCEPTANCE.md`、`AGENTS.md`、`SUPPORT.md`、`.gitignore` | 逐页核对可重建证据与五门、指定 SDK/Linux、平台与许可/选配边界，忽略 target/临时原生输出不是冻结机制。 |
| `docs/oros/design.md`、`packages.md`、`platform.md`、`process.md`、`fs.md`、`release-ledger.md`、`wirestack-interfaces.md`、`wirestack-migration.md` | 提案与现状分层、14 篇同源档案、P4 不纳入、选配组合、4 个进程事实；fs 自相矛盾见 DEL-04；platform 长表中工具折叠的外链尾部未验证。 |
| `examples/README.md` | 正常构建/原生选择命令与四类真实消费入口；声明非正式包、SDK 和限制。注意 README `:66`“同方向第二个在途请求同步 Busy(0)”应区分 Async：如 `examples/pipe` 的同向断言采用 `.await()`，Direct 同步抛；不宜以台词覆盖 API 行为。 |
| `examples/bytes/src/{main,storage,large_overlap}.cj` | 范围错误/别名剪切/精确 bytes、跨 2GiB 防止破坏复制边界；无速度/内存采样。 |
| `examples/{concurrent,path,text,time,fs}/src/main.cj` | concurrent 容量/取消/close；测试释放前没有栅栏确保 `limiter.acquire` 或 `Channel.send` 真已阻塞，故“阻塞恢复”只能证明并发成功或依赖其它断言（`:113–122,141–149`）。path 表与 join/NUL 断言；text 按码点/UTF-8 偏移、极值；time 自写 TestClock 触发/跨域；fs 无后端、逐模式拒绝和有声明到达。 |
| `examples/{http_core,pure_io,process_policy,process,linux_file,resolver}/src/main.cj` | HTTP 内存分块归还及 message remainder；纯 IO 三 bytes 及一次 close；进程快照与纯策略拒绝；正常 `tee/cat` 双路上限/实退出；同一 `LinuxCombined` 真实 file+OS pipe 保持共享宿主绑定和前缀，但未让两 lane 同时挂起/争预算，不替代 Daily 混合账本；resolver 本地地址、显式入选、过期/取消和同槽恢复。 |
| `examples/http_loopback/src/main.cj` | self-case 5 请求/2 接纳、复用/丢弃/真实截断、错误隔离；外部模式读已设置的 30s budget；Python 独立双方锚定头/正文/退出；不扩到 TLS。 |
| `examples/config_http/src/{main,settings}.cj` | CLI → TOML 双源显式 resolve、数值 origin、HTTPS 拒绝在拨号构造前；HTTP body 上限 65536、+1 解码探测、明确原始前缀与回收优先级；未见全量正文缓冲。 |
| `examples/process_tool/src/{main,cli,input,output,pipeline}.cj` | argv/文件上限算术/限定 JSON/字面 shell 参数、实际 exit 和程序收尾返回码、双路前缀与无上限 drain、捕获等待取消只影响观测，真实回收单列；保留最初和次生错误。不把应用 exit 0 代证 PID 回收。 |
| `examples/url/src/main.cj`、`examples/testing/src/main.cj` | RFC 的 23+19 行核对；相对/正则化、防伪造 authority、canonical identity；测试外部案例主分派读全，`retirement.cj` 未读完。 |
| `consumer/{http_interop.py,config_http_interop.py,process_tool_interop.py}` | Python 独立 HTTP 两方向、固定/chunked/错请求；配置真实 connect 证据的退出 gate、两对端路由/负例/前缀；进程 `/proc` 原对象、stdin 真实 write/EPIPE、waitpid 与退出栅栏、fd 保留负控。均未执行。 |
| `consumer/native/{config_http_connect.c,process_tool_child.c,process_tool_reap.c}` | C shim 全部读取：真实 connect 和析构 gate；进程子夹具真实 literal argv/进度/退出/进程继承，reap shim 真实 `posix_spawn`/`waitpid`/write 转发，按 fd/PID 分类；没有生产回收竞争负例 `E-P2-090` 的步骤，见未决。 |
| `consumer/negative/` 全 11 `.cj` | `budget` 4 诊断点，`probe_surface` 类型和旧公开构造注入参数，`linux_probe_surface` 类型/方法/工厂和旧 named 参数对两构造，两个 network negative actual API 借资格 CJO 做正对照，`process_{module,not_selected,qualification}_surface`/`process_not_selected` 独立类型隔离，`qualification_surface` ledger 钩子，`stream_surface` 两外观各五成员，`pipe_factory_clock` 两入路；读脚本精确断言，未实跑编译命中。 |
| `consumer/src/process_arguments.cj` | `rejectedBeforeLaunch` 针对路径、argv[0]、每个后续 arg（3 个）、环境名/值分别锁定精确异常和两个 native 计数无增；有两个精确环境/argv 帧、stage 快照和 exit127/ENOENT。 |
| `consumer/src/main.cj:750–998`；`consumer/src/fs_matrix.cj:1–178`（读取时后者可见并行增补，不能把新增断言回标为起始 HEAD） | 分派 smoke、fs、process、network、stream/Lifecycle 与 watchdog 故意不上 finally 的路径；FS 模式与计数端到端的检查。不宣称 `main.cj` 或 FS 分派尾部完整审阅。 |
| `PROGRESS.md:1–88,224–238`、`TRACEABILITY.md` 选定 P0/TERM/APP 行、`IMPLEMENTATION_PLAN.md` 对应行、`docs/oros-io/async/rationale.md:140–174` | 只读取现状、历史签收、选配范围与设计代价，不将搜索结果列作已逐行审阅。 |

## 跨包链与证据缺口

| 跨包责任链（入口 → 状态所有者 → 对外判据） | 本轮能判定与不能判定 |
|---|---|
| `scripts/release_runner.py` → 冻结库存/受信三门及门 receipt → `scripts/verify_delivery.py` 实际输出发布 PASS | 输入及环境 stdout 绑定已实现；不等于 commit、独立签名、完整工具链指纹，也不代替设计、行为义务。DEL-01–03 的目标是恢复可审计 payload，不是加更多绿灯。 |
| 纯静态/combined example → `core` 或选定 `.so/.cjo` → 正常进程实际值+`DT_NEEDED` | 静态 case 零显式 native 链；combined 由 core `-j1` + 相对 `-p`、排 `testing`，四例必须实际链接 .so；不证明 SDK 传递依赖全部不存在或外部安装件支持所有子包。 |
| normal Linux example `LinuxCombined` → `ProviderEngine` 管理真实文件和 OS pipe/原生分车道 → 精确定位/pipe byte/游标和退出 | `examples/linux_file:53–84` 同实例、两类资源绑定与实际 I/O；同时互争预算的义务仍要看 Daily `stream-mixed-{bytes,credit,slack,...}` 的分支证据，M1–M36 仅文件。 |
| process_tool argv/文件 → `Path`/`oros.fs`/Linux file → JSON 限额 → `LinuxProcessEngine`/内核管线 → stdout/stderr 前缀、退出、真实 reap | interop 对 `write`、`pipe2`/spawn 禁止副效、前缀、关闭与原 PID 的见证分别隔离；缺同版本 `TERM-STATUS` 回收竞争的普通制品定向入口，P2 scope 不因旧 E-P2-090 变绿。 |
| config_http 两份 TOML → `Source` 逐键 → `HttpRoute(HttpCleartextAssembly)` → Linux net/stream → 对端 Host/target、精确前缀、cleanup、进程状态 | 离线源审确认双对端、正/负控制和正常 ELF；仅数值明文，不授予名字系统解析或 TLS，不把 `bodyBytesRead` 与 socket 字节数相混。 |
| 分发 `oros-specification.tar`/动态及静态产物 → 构建物/许可/README → 用户可查阅组合和重建 | 22 成员含六篇 companion；既无单一 installer/package registry 出口，也无 native combined。验收证据里的全路径构建树不是发布根；见 DEL-01–04。 |

## 制品生成、冻结、SDK 选择与性能入口

1. **冻结（尚未提交可照做）**：从起始 SHA 记录 `git rev-parse` 与精确所选修复清单。创建独占磁盘侧 `$HOME/.cache/agent-tmp/<task>`（先检查文件系统与余量，`0700`）。只读复制认可的 tracked 工作树有效文件（Git 基线列表做 allowlist；所选删除不复制）和逐条审过的新增文件到新空 `<frozen>`，不带 `.git`、`target`、未审未跟踪文件、构建/旧日志；不要 `git archive HEAD` 冒充未提交修复。另一种更严格的方式是干净 `git archive <base>` 在 `<frozen>` 展开后，向**私人副本**应用精确选中原补丁并逐件核对删除/新增；不混入其他 worker 未合并修改。记录基线 SHA、精确补丁或工作副本相对文件的 SHA-256、树清单及其 sha；检查副本与计划相符，后续只从 frozen 跑，所有输出在副本之外。保留 `scripts/release_inputs.py snapshot daily|packaging` 已声明输入与整个冻结树目录的区别（后者额外绑定 runner/selftest/支持声明及所选新增文件）；`release_runner` 自身只对三组被编译/交付的 files 进行前后散列，不构造不变检出，也不记录 Git SHA。
2. **明确 SDK**：选择实际安装的 Linux x86_64 Cangjie Daily `1.3.0-alpha.20261126001016 (cjnative)`、`Target: x86_64-unknown-linux-gnu`；不要因 linux/consumer 清单而选 STS `1.1.3`。本轮普通 PATH 无 `cjc/cjpm`，存在本机 wrapper 的默认安装目录，没执行以证明版本。可使用 `"$HOME/.codex/scripts/codex_cangjie_env" --sdk-root "$PINNED_SDK" --cwd "$frozen" -- python3 scripts/release_runner.py --work "$task/run"`，先在同 wrapper 环境单次检查 `cjc -v`/`cjpm -v`、实际 resolved SDK/CJPM/runtime/stdlib、`cc`/glibc 并保留相对名与 digest；wrapper `--root-level` 只在确认目标布局时使用。默认 wrapper 若未指定，先找 `$HOME/cangjie_sdk/daily`，再尝试本地 build root，不要依赖其浮动选择。Daily 资格不外推到 Wirestack 的 STS 策略或另一个 SDK；两个 shell gate 都会独立核验版本/平台文本，没有执行到的结果仍是未验证。
3. **三门和交付**：`scripts/release_runner.py:35–39,141–153` 跑 Daily 一次、packaging 两个新路径，验证并输出独立 `release-anchor.json`。如单独跑 `scripts/validate_packaging.sh <new>`，它可产生规范 tar、`native/liboros_linux_native.a`、正常静态 app ELF、combined 共享库与 `.cjo`、制品 SHA，但不能签发三门 release qualification。实际候选来自 `packaging-a/artifacts.sha256` 指名文件 + manifest（两份相同后选择一份）；当前没有追踪的总交付 archive 生成器/发布清单/CI 发布 workflow，只见 `PROGRESS.md:232` 的历史移交包摘要。制作新的公开归档须以 manifest allowlist 复制普通文件到新目录、重验所有 payload 校验和，再用匿名 owner/group、规范化 mtime/mode 的归档，复查成员路径/元数据/字节及私密字符串，不把日志/固定工作根、LD_PRELOAD/探针、SDK、证据 anchor 一并发布。正常 static backend 源码方式需要獨立取得冻结 `core/` & `linux/` 兄弟包和 archive；只有 `.a` 无法还原可通过公开 Cangjie 接口编译的 `oros_linux` 包，移交文档须区分安装的 ELF 应用和 SDK 配合源码建库。许可跟实际 payload 一起：根 `LICENSE`，含 Wirestack/RFC 内容的 `THIRD_PARTY_NOTICES.md` 和相应来源清单。raw proof 保留在私有审阅位置，公开只给有源绑定的审查后制品/可选隐私投影及摘要。
4. **性能**：受审提交的追踪文件没有 benchmark/性能脚本或数据入口；文档 `docs/oros-io/interfaces.md:922` 和 `async/rationale.md:174` 明示默认缓冲与复杂度不是吞吐、时延或内存的实测。可用小入口：目标 SDK 单例 `examples/bytes` normal（别名、字节区间、正确性），`examples/sync` 管道消费和定向 `storage-growth <control|capped> <bytebuffer|memorystream>`（实际增长拒绝/保留对象，非内存性能），Daily 的 `stream-copy-records`、`nm-m36-byte-peak`（真实复制计数、资源峰值/归还，分别按流/文件 lane，非 RSS）、`ne12-init` 的 retirement-ms（行为上限非系统性基准）。大字节 `large` 是 2 GiB 边界正确性、脚本 OOM runner 是配置 A/B 的失败机制，不可用来定量发布。若主代理另取性能基线，用相同 SDK/编译选项/输入和不带探针的 release 目标建立同源冷/热短样本，再分开记录分配/复制数、RSS、吞吐、尾延迟；不可把历史门的延迟阈值当基线。

## 未决与未审范围

- **未执行**任何构建、测试、跑分、源码/SDK 安装或制品公发。历史 81 制品与实际 global package 依赖、运行 glibc/SDK 实库、加载器结果未经本轮实测。两 gate 的 `cjc -v/cjpm -v/cc --version/uname` 是文本相等 `scripts/verify_delivery.py:355–358`，不绑定被选择的实际 linker/stdlib/runtime/glibc 字节；同标签不同产物可绿，不应写成 SDK 字节身份基线。P3 后端资格也不由 Wirestack 固定源码表代证。
- 同版本 `TERM-STATUS` E-P2-090 只见 `TRACEABILITY.md:140` 和 `PROGRESS.md:230` 的历史行；`scripts/validate_packaging.sh:358–379`、`consumer/interop/process_tool_interop.py:378–404` 当前门只测成功 reaps、取消 observer、启动/入参/IO 失败，`consumer/native/process_tool_reap.c:107–117` 只延迟并转发，不在 app 正常产物制造回收竞争；`process-wait-fence` 和 `PROC-REAP-FAULT` 是另一个资格构建，不是发行应用的反例。再签收须找出原始定向材料或恢复同版可执行负控，明确真实 `ECHILD`、另一 PID 原 reap、已封存结果不丢且 OS 返回 3，无“shutdown complete”。
- `scripts/validate.sh:259,271,282,293,304,314` 等工具构建日志无 required log 绑定；部分成功可能没有任何输出，若加进非空日志白名单，必须显式记录 build 调用及退出状态，而不是只强制一个原本为空的文件存在。独立 `scripts/matrix.py` 仅映射它拿到的场景，不会发现不属于任何条目的 scenario 被漏计划；基于 `scenarios.tsv` 的同名日志去重不是固定的 shell scenario closure。建议主组合并新增矩阵项时明确哪些断言非场景函数可代证。
- 文档归档由合同明确“14 篇＋被选 companion”，不是全站镜像。`scripts/validate_packaging.sh:32–35` 排除仓库 `SUPPORT.md`、`DECISIONS.md`、`TRACEABILITY.md`、发布账本、示例等；归档内 `fs.md:3,18,121–122,175` 及多份 companion 的相对链接因此对只拿 tar 的读者断开。不能承诺完整可导航站点；建议发行索引给同版源码入口和决定所需文书，若要求离线可导航闭包另加逐文件 allowlist、校验及链接验证。不要为修文档把本机历史写入制品。
- 独立例的未逐行范围为 `examples/{pipe,tools}/src/main.cj`，`examples/sync/src/{main,storage_qualification}.cj`，`examples/testing/src/retirement.cj`（其 manifest/输出断言路径已读，不算实现全审）。在 `consumer/` 内，除上表明确列的 11 个 negative、3 个 Python、3 个 native、`process_arguments` 和分段 2 个 `.cj`，其余 C/FFI、全部 `consumer/qualification/*.cj`、其余 `consumer/src/*.cj` 未在本分区逐行读完；应由对应 I/O／数据／程序／网络分区核对，不能把 gate 调度或 matrix 字符串写成已审实现。`docs` 未逐页范围：8 篇 `docs/oros-io` 仅读取上述 rationale 尾部/个别锚点；`docs/oros/{foundations,native-io,provider,provider-resource-kinds}.md` 仅提案角色或 gate 目录闭包，`progress.html` 未审；治理对应表外的 DECISIONS/ROADMAP/PROGRESS 大部分未逐行审。上游 Wirestack 与外部 Cangjie 官方树未审；P4 未扩展。

**九维结论**：功能／API 按独立入口与拒绝前副效核查；架构按相对包依赖、纯/静态选配/combined 闭包；并发生命周期和异常取消按 real peer、observer、authority/ack、PID 原回收分别确认断言而不授证；FFI/溢出按真实 libc 符号、glibc 条件、2GiB/Int64 和 64 KiB 边界；复杂度仅静态/计数，未实测；测试按矩阵消费者与独立夹具划分；文档/发布有 DEL-01–04 阻断及 DEL-05 工具接口缺陷。修补稿均未应用或执行：分区记录 `Delivery-patch-evidence`、分区记录 `Delivery-patch-combined`、分区记录 `Delivery-patch-docs`。

## 加审：独立消费门与严格归档（基于主代理已落前两补丁时的工作快照）

- `scripts/validate.sh:108–179` 普通分派历史只凭 exit 0，若 `async-memory` 只输出启动行就退出，门无法识别；新增唯一精确 `PASS <scenario>`，仍保留两条 watchdog 的原有状态/见证。失败不签 Daily 收据。回归以 exit 0 的无终态、单终态和重复终态区分。
- `scripts/release_inputs.py:643–676` 原始证据日志由实际记录表反推，`scripts/verify_delivery.py:241–292` 复算矩阵后无法识别同时丢失、不在矩阵中的 `fs-close` 等行。补丁 分区记录 `Delivery-patch-fixtures` 使用单一源绑定 分区记录 `Delivery-daily_scenarios.tsv`（166 条一般分派、18 条独立脚本条目），用实际 TSV 的场景/日志映射和库存做集合相等；关联父审查 分区记录 `consumer-evidence-report`。回归保留同一矩阵、删除未映射场景及日志并更新收据/锚点，必须拒绝。
- `scripts/validate.sh:329–383` 与已合入前两补丁后 `scripts/validate_packaging.sh:160–167,309–330,501–538` 旧直接负编译只比较错误诊断；实际编译进程发诊断后受 SIGSEGV 退出会假通过。共享 分区记录 `Delivery-release_gate.sh` 只允许直接 CJC 的普通 exit=1，再执行原有负项诊断，不把 CJPM 自己的正常 failure 映射为直接子工具状态。快测刻意保持诊断不变，比较普通退出 1、真实 SIGSEGV 和退出 0；需要目标 SDK 记录一次直接诊断状态作 gate 校准。
- `scripts/release_inputs.py:806–827` 初次修补版调用 `tarfile.getmembers()`，只枚举 EOF 前有效成员，不能验证尾部附加内容/空白扩展。分区记录 `Delivery-patch-ustar` 以流式固定 member 顺序读取常规 POSIX USTAR 头，直接证头型/元数据、payload 摘要、零填充、两零块终结及只含零的整块填充；不能以 GNU 与 Python header 数值字段的字节相等为前提。定向回归两包装同样在完整 tar 后追加非零数据，另用有效 USTAR 字节编码的无记录扩展头置于真实列表前；应由真实独立归档复核拒绝，即使两制品字节相等。需用 GNU tar 目标产物作正对照；本分区未执行。
