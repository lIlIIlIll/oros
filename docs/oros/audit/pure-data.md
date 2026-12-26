# PureData：P0–P3 纯数据与工具链独立源码审查

**对象**：Oros `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。范围为分配的 20 个实现文件（15 个目录，`text` 含两个子包，另有根包），以及本分区使用的规范、外部消费断言和跨包边。逐文件读了全部实现，详见下表。**只做源码审查**：未改共享仓库，未运行构建、测试、探针或发行门，历史 `E-*` 只作定位；以下确认项是源码可判定的 `fail`，不是本轮复现输出；其余运行、链接及权威成本证据为 `not-run`。仅限 P0–P3，不外推新平台／SDK／TLS／P4。可应用的汇总候选见 分区记录 `PureData-fixes`（HEAD 坐标，未编译，URL 与 HTTPTime 的委托需一起验证）。

更新：分区记录 `PureData-fixes-supplement` 以主补丁及 ByteBuffer 可见性修复后的工作区为锚，补齐 PD‑07 的零列、PD‑12 的 CSV 线性查重，以及 PD‑06 的外部移交断言；不更改本报告的 HEAD 审查判定。

## 高置信发现（按影响）

### PD-01 / P2 — `config` 在合法 TOML 输入上静默合并同源的两个不同路径

- `core/src/toml/toml.cj:120–145,152–172` 区分一个含点的 quoted segment 和多个普通 segment；`examples/tools/src/main.cj:820–824` 已明断言这种结构可分离。`core/src/config/config.cj:66–76,85–107` 却把路径直接拼 `.`，按先遍历选 value，追加同一 Origin 到 shadow。更直接：`:90,94` 用空字符串既作根哨兵又作合法键，`parseToml("\"\" = 2") → resolve → integer("")` 得 `None`。
- API 反例：`resolve([Source("one", parseToml("\"a.b\" = 1\na.b = 2"))]).integer("a.b")` 只看见一个值、`origins("a.b")` 记录两次同源；只反转两行就换值。优先级本应属于调用方给定的来源次序（设计 §3.3、`APP-CONFIG`），不是来源内树遍历。可将这种文件交给任何消费 `Resolved` 的应用；当前 `config_http` 固定两个顶层简单键，因此不能将此缺陷误称为该独立应用已出错。
- 最小修复／验收：对同源 flatten 碰撞抛带键的 `ConfigError`（或另行批准可逆公开路径）；分离“无前缀”和空合法段；独立断言两种行序都拒绝、普通跨源同名仍严格 first-wins，空段仍可读。`examples/tools/src/main.cj:845–909` 原只覆盖没有碰撞的 literal/nested 两例和跨源优先级。补丁已含回归。

### PD-02 / P2 — `oros.url` 承诺 RFC 3986，但接受不成 URI 的分量；渲染和一类规范化也偏离契约

- `SUPPORT.md:41`、`core/src/url/url.cj:1–15` 声明 RFC 3986 语法和分离的解析/回渲染。`:89–151,158–211` 查 scheme/分隔、括号闭合及数字端口，不查 pchar、`%HH`、userinfo、IP-literal、path-noscheme。普通 `parse("/a b")`、`parse("/a%")`、`parse("//[not-ip]/")` 均成功；`examples/url/src/main.cj:93–95` 甚至锁定了无合法 scheme 时第一段裸冒号的 `1abc:def`。依据 [RFC 3986 §§3–4、附录 A](https://www.rfc-editor.org/rfc/rfc3986#appendix-A)，应拒绝并指出字节位置。`./1abc:def` 才是合法相对路径。
- `:199–211,232–235` 只保留整数端口，`render(parse("http://example.test:0080/p"))` 变为去前导零，裸 `:` 同样丢失；代码文件头说只有显式规范化才改拼写，原范例 `:54–56` 仅验证组件固定点。`:397–414` 仅有 authority 或前导 `/` 才去点段，`normalize(parse("scheme:a/./b"))` 保留了绝对 URI 的点段（[RFC §6.2.2.3](https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2.3)）。对外有可见等价性／缓存键差异。`:514–538` 另有低严重度成本缺陷：标准化的 `%2F` 主机只因大写十六进制被重新构造，违反 `examples/url` 所断言的 canonical component 无需重建原则，现测试主机不含编码。
- 最小修复／验收：补通用 URI 分量白名单/百分号/IP-literal/首段冒号，保留数值字段及端口原拼写；明确已有 0..65535 剖面（原负例设 65536/99999，不能偷偷改变）。判别断言：合法编码、IPv6（含尾随 IPv4）、IPvFuture（仅 URL 层，不授予 HTTP）、相对带前缀冒号仍接收；非法样本逐个检查位置；裸/补零端口跨 `parse→render`、`resolve`、`normalize` 不丢；绝对 rootless 去点段；已规范主机保留 backing。补丁已含。`std.net.IPAddress.tryParse` 复用现有公开值解析方式；静态／combined 最终依赖闭包需 Main 实证，本轮未证。

### PD-03 / P2 — P3 应用预检/HTTP origin-form 没有落实 URI 的 path/query 语法

- 链：`examples/config_http/src/settings.cj:23–50` 由显式 TOML 取 `origin/target` 并调用 `HttpOrigin.withTarget`；`core/src/http/connection.cj:215–217,297–315` 的 HTTP 入口验证控制符、反斜杠、`#`、坏百分号，却把 `/labels[0]` 略过去，应用由 `main.cj:137–153,106–108` 进入运行期；服务器 `core/src/http/head_parser.cj:405–435` origin-form 同理。现有用例只把 `//invalid-target` 拒绝在 `settingsFrom`，不能辨识语法失效。依据 `TRACEABILITY.md:149` 非法配置应退出 2、无 connect/accept，不应进入运行；后续严格 URL parser 单独修复也会把旧配置误作运行错误 3，仍不合规。
- 最小修复／验收：URL 提供共享 `validatePathAndQuery(target)` 不误把 `//` 当 authority，HTTP 校验非空绝对路径／方法／形式后委托并映射原异常边界（与 HTTPTime 已协调）。应用已有前置调用，不应重复解析。新的 `consumer/interop/config_http_interop.py` 案例检查无 stdout/无泄露、真实 connect/accept=0、OS 退出 2；打包脚本核对新的独立 witness。

### PD-04 / P2 — TOML 用局部预算冒充整树深度；table 与 dotted statement 重定义未互斥

- `core/src/toml/toml.cj:65–76,90–125,152–164,237–251`：header 路径、相对于当前表的 dotted assignment、数组各自独立计深。`parseToml("[a]\nx = [1]", limits: Limits(maxDepth: 1))` 成功并返回两级容器；`[a]\nb.c = 1` 同样超预算，`[a]\nb = 1` 则恰好合法。`Limits` 是共享解码资源上限 (`core/src/serialization/value.cj:108–122`、`APP-CONFIG`)；原 `examples/tools:783–811` 只证独立数组的嵌套和 item/text 限额。正／负定向断言如上，另验根 dotted+array。
- `toml.cj:89–145` 仅登记显式 header：`parseToml("a.b = 1\n[a]\nc = 2")`、`parseToml("[a.b]\nx = 1\n[a]\nb.y = 2")` 都接受；[TOML §Table](https://toml.io/en/v1.0.0#table) 对已定义表要求互斥，允许 dotted 表下面新建子表及 header 产生的隐式父表随后显式定义。验收拒绝两个方向，同时保留合法子表、隐式父表和长度前缀身份区分。
- 最小修复：记录 active table 的已用深度和 canonical identity，数组从已用深度开始；使用显式/由 dotted 定义的表集合区别于隐式父表。补丁与外部断言已提供。普通剖面补充语法 P3：`:269–319,331–367` 基本/字面串放过除 CR/LF 之外的原始控制、注释也放过控制，且把裸 `\r` 当行分隔接受；`parseToml("x = 1\ry = 2")` 和原始 U+0001 字符串均属非法。拒绝裸控制/裸 CR、保留 TAB 和 CRLF；补丁同含。未要求实现显式限范围的多行字符串、inline table、array of tables、float 等。

### PD-05 / P2（P2 规范缺口，不是现有内存 API 故障） — 数据包流式契约没有可调用入口

**二次范围核对**：`DECISIONS.md` D‑001–015 无正式内存剖面限定；D‑002 `:11` 反而明确保留两条经 io 的依赖。`IMPLEMENTATION_PLAN.md:41` 仅将宏列选配，`:85–98` 声明应用设计不新增库级 API，`process_tool` 的“受管 file reader 有界读取＋结构限额 JSON”符合应用设计。`PROGRESS.md:87,273` 只说“无限额流式 JSON”不在历史切片／未做，既不是治理决策，也不授权排除**有界**流式能力。`SUPPORT.md:38–40` 与 `E-P2-002` 的正面 claim 是列明的内存行为；`release-ledger.md` 的“可用”定义不等于全部契约已过。故不声称历史对外许诺流式，而把有界流式/字段策略记为当前 P2‑02 提案实施缺口，不据成品应用缩小阶段义务。

- `docs/oros/packages.md:32–35,93–102` 明列 encoding 内存及流式、serialization 格式无关类型/字段映射及流式基础、JSON 流式接入，还特意接受 `encoding/serialization → io` 的闭包；`TRACEABILITY.md:109–110` 只有能力族，`release-ledger.md:17` 列为可用，`SUPPORT.md:38–40` 只列内存语义。HEAD `core/src/encoding/encoding.cj:34–249` 全为 `ByteView`/String/Array/ByteBuffer（`:234–249` 是全量编码再 append，不是流）；`core/src/serialization/value.cj:136–161` 接口只有 `decode(): Value` 和 `encode(Value): String`，无字段策略映射；`core/src/json/json.cj:26–33,369–374` 只收整串/出整串，没有流式公开入口。`process_tool/input.cj:19,36–50` 自己有界读取并全量解码后传 JSON，证明 `TERM-JSON` 的有界应用，不证明存在 JSON/encoding 流式 API。CSV/TOML 与 io 同样未连通，且 TOML 无生成入口；P3 发布台账明确说“范围有限”，不足以证明整个提案在当前切片可签收，应逐条标清范围/未实现。
- 可判定验收：一个只导入公开包、以短读拆开 UTF-8/转义/base64 分组，以短写/失败前缀和取消检查准确转移、无全量收集冒充流的独立消费者；JSON 有同一限额及位置语义，serial field mapping 有明确策略与实现。最小可发布处理是明确审批并收窄到内存剖面，或实现已明列流式接口后独立验收，不添加假入口、空 import 或用 `readToEnd` 冒充流式。CLI completion 和完整子命令分派也在 `packages.md:35` 宣称但无对应入口；P2-05 现有显式参数成品不凭此被判失败。此项涉及公开契约设计，未在修补片里虚构 API。

### PD-06 / P3（架构） — I/O 越过 ByteBuffer 公开面做所有权移交

- `AGENTS.md:12` 规定跨包只走公开面；`core/src/bytes/byte_buffer.cj:105–111` 的 `takeArray` 是 `protected`，`core/src/io/tools.cj:57–91` / `core/src/io/async_tools.cj:144–165` 的成功 EOF 都直接调用它；`readToEnd` 或 `readToEndDirect` 公开反例可确定经过此边。此为同一模块可见性耦合，不是指针泄漏/运行不正确。可判定验收：外部合法的窄生产面及原同步/Async exact/empty/read-limit 用例仍通过，检查不增加尾端全量复制；或把 accumulator 迁到 io 同包而保留 O(1) 移交。不要把 `toArray()` 当等价替代。未在本分区补丁改 I/O 所有权。

### 其他确认项 P3

| ID／精确定位 | 最小正常 API 反例、影响和可判定验收 | 处理 |
| --- | --- | --- |
| PD-07 `core/src/csv/csv.cj:48–52,309–340,347–354` | `renderCsv([Record({a:"1",b:"2"}), ArrayValue([Text("x")])])` 能生成自家 parser 拒绝的 CSV；`CsvOptions(separator: 0xC3)` 接受不能独自成 UTF‑8 的单字节，可切坏合法 UTF‑8（非 ASCII 分隔值在 writer 每个边界都 `String.fromUtf8([separator])`）。另 `ArrayValue([ArrayValue([])])`（header=false）写作一条空串字段，重读变 1 字段而非 0；空 record 同理。用相同默认 Options 拒绝宽度不足/过多，声明拒绝非 ASCII，零字段不可表示应结构化拒绝，正常一列空字段仍往返。 | 补丁含宽度与 ASCII；零字段追加建议在 `writeRow` 第一行拒绝 `fields.size==0`，回归零字段与一个空字段对照。 |
| PD-08 `core/src/cli/cli.cj:20–29,49–52,183–208,251–290` | `Command("run").option("x", short: Some(0xC3u8))` 可声明但 `usage` 解码非法单字节；`short: '-'` 被长选项/终止优先拦截永远不匹配。重名或重 shortcode 可声明：例如不同长名共 `-a` 时第二个选项由短名不可到达；同长名的必填规格则可被更早规格 `Match.provided` 冒领。`usage` 把可选位置参数也渲染成 `<arg>`。声明时拒绝非法或歧义，失败后原规格仍可解析；按真实必填前缀以 `[<optional>]` 区分。 | 补丁已含。 |
| PD-09 `core/src/text/fmt/fmt.cj:29–38,49–51,74–80` | `signed(-42,width:-1)` 静默成功而正数同参数结构化拒绝；极端 `Int64.Min` 更会在未校验前做 `width-1`。`pad("",1,fill:0xC3)` 不是合法用单字节生成一个 rune：留到 std 会绕过 `FormatWidthError`。验收对极值和负号一致拒绝、非法填充值判定在分配之前、正常 ASCII 和 Unicode input 不变。 | 补丁已含。 |
| PD-10 `core/src/text/parse/parse.cj:27–29,59–73,117–125`、`core/src/encoding/encoding.cj:120–135` | `integer("ab9223372036854775808", from:2)` 溢出 `position=2` 而非首个越界位 20；`base64Decode("Zm8=AAAA")` 提前 padding 报 2（合法 `8`）而不是 `=` 字节 3。把 signed limit 下推到逐位判定，base64 指向检测到的第一个 padding；独立验证精确字节 offset 和类别。 | 补丁已含；JSON 溢出的位置当前刻意定位 token 起点，不在此项偷改。 |
| PD-11 `core/src/log/log.cj:52–63,78–95,200–206` | Sink 收到声称 immutable 的 `Record` 后 `record.fields[0]=field("k","changed")`（取公开数组描述符后写元素）会改变同一条记录随后格式化出来的值。自定义 sink/formatter 链可变更其他观察者结果。私有拥有的字段数组加 snapshot getter，包内格式器直接读持有数组，公开回归写快照后格式化同一记录仍是原字段；顺便修“排序”注释（外部按插入顺序已有精确测试）。 | 补丁已含。此处不是新增多线程承诺。 |
| PD-12 `core/src/path/path.cj:114–129`、`core/src/csv/csv.cj:124–137` | 很多个相同长度的路径段经 `normalize()` 用 `+=` 重建不可变连续字符串，复制前缀的总量是二次；构造多列合法唯一 header 后 `parse` 全部成对比列名，`Limits(maxItems:1)` 限的是行数，不限列数。至少用 StringBuilder 一趟回拼、CSV 用散列保持输入中的首个重复位置；结果测试覆盖 Unicode/绝对/相对与真正重复位置，复杂度宜源路径或定向度量分别核对。 | Path 已附语义回归，复杂度由源码核对，没有计时；建议补 CSV 线性索引，勿静默把 maxItems 从行改成列。 |

## 逐文件实施、见证和缺口（每行文件均读完）

`T`=`examples/tools/src/main.cj`；`B`=`examples/bytes/src/{main,storage,large_overlap}.cj`；`U`=`examples/url/src/main.cj`。外部用例是已读的断言，不是执行记录。

| `core/src/` 文件 | 核查实现与不变量 | 外部见证／缺口 |
| --- | --- | --- |
| `algorithm/algorithm.cj` | callback 搜索短路；merge 排序按相等选左且不写输入；reverse comparator 交换参数而不取负；分组与切片的剩余量检查；`window` 先 materialize 后按不重叠批次分割。排序 O(n log n)，逐层分配；chunk 返回标准切片描述符，非拷贝语义不应暗称独立。 | T:358–374 稳定性、升降序、array 原样、chunk 余数大小和检索；没有精确 `groupRuns/splitWhen/window`、没有其别名断言。`window` 需要有限源，额外 staging 可优化；没有已承诺滑窗语义可据函数名判违约。 |
| `binary/binary.cj` | 大小端 precheck 用减法；ULEB 最多十组、canonical/最小值告警；cursor 读成后才前进；补码解码 `Int64.Min`；位序。`packBits` 的 `size+7`/`unpackBits` 的 `size*8`、`ByteWriter.bytes` 复制及固定写临时数组有极值/分配改进，未证可构造 UInt64 机器表示极限。 | T:50–147 固定读写、`Int64.Max` 偏移、ULEB 非最小/过宽、两端 signed、位图、EOF；漏 `varIntBits` 名义/实际是解 ZigZag 后补码（源码注释矛盾）、短输入后 position 保持及 writer 视图别名成本。 |
| `bytes/byte_buffer.cj` | `begin≤end≤capacity`；不变更空 append/no-op reserve；几何增长成功后提交，不捕获 OOM；alias+压缩用独立快照，增长旧存储未写；consume/clear 可失效视图，`takeArray` O(1) 交移。索引朴素 O(nm)，消费一个再 append 一个满缓冲每轮 O(n) 紧凑。 | B `storage` 覆盖 2 种别名、范围、复用、比较；`examples/sync/src/storage_qualification.cj:51–155,362–376` 区分原错误、失败后同实例恢复与快照；不能把小 append 的几何成本外推到持续满载 consume/append（环形归 `oros.io.ByteQueue`）。PD‑06。 |
| `bytes/byte_view.cj` | Foundation §2：`Array`/`String.rawData` 共享描述符、子区间减法校验、`toArray` 单 clone；`copyTo` 两个方向依据同生命周期地址，短 pin 不带过等待，未输出可写数组；长分块逆序 preserve memmove。 | B 边界/非零 source+dst/两方向/空及嵌套别名、UTF‑8 半字节切片、>2 GiB 哨兵；固定 Daily lowering 和实际零 native 最终链接本轮未验证。 |
| `cli/cli.cj` | 参数显式；`--`、两种带值长选项、附着短选项；最后检查 required，按需共享 `text.parse.integer` 并把 ParseError 变 UsageError；重复 argv 值是后写值语义，未承诺拒绝。 | T:555–633 普通语法、类型访问、Unicode 未注册选项、help 基本断言；无重复声明/非法别名字节/可选位置准确帮助；无 completion/root dispatcher，PD‑05/08。 |
| `config/config.cj` | 显式顺序 first-wins、`origins` 保存输家次序、`require` 与 strict 类型区分 absent 与 mismatch；数组为 leaf；值引用不被冻结。`keys()` 插入排序 O(n²)。 | T:845–909 两顺序、来源与 shadow、fallback 和类型错、独立 literal/nested；未检测同源冲突、空合法段、外部 mutate 复合值；PD‑01。通用验证器/转换策略未见，不把 getter 的类型校验扩写成所有约束。 |
| `csv/csv.cj` | 行扫描处理 CRLF/LF/CR、裸/闭合引号、双引号及 LF 物理计数；maxItems 对 rows、maxTextBytes 对单字段 decoded 字节；header mode 按列名生产 `Map`；写端 quote 一致性。 | T:636–750 文本不自动转数字、引号/多行/双引号、重排序 record、位置、row/text limit；PD‑07/12。header-only 树不保留 schema，零字段不可编码；headerless 不要求统一宽度的口径需公开限定；shape error 使用 InvalidUtf8 名称误导。 |
| `encoding/encoding.cj` | Hex、RFC 4648 Base64 的 padding/余位、percent unreserved 大写、form 的 plus 独立规则；`hexEncodeTo` 先完成结果再处理 `ByteBuffer` alias；`formDecode` 重新编码再扫描，通常有可免中间复制。 | T:402–456 canonical 向量、基本非法字符、短 percent、alias compaction；PD‑05/10；`hexEncode` 乘法在地址空间实际数组上未证溢出，不标故障；明确 form 规则不是完整 HTML 表单规范。 |
| `env/env.cj` | `Environment` 从 map 复制快照，current 显式读 std.env，extended 不改原值；`names` O(n²)，`current/extended` 多做一次被构造器再复制；`Args` 共享数组描述符，不是进程启动快照。 | T:378–400 快照、派生、缺项、PATH 空段、字面参数；未查系统目录 policy，`directory` 只查具名键，`current` 快照未验。process 另负责冻结绝不搜 PATH。 |
| `iter/iter.cj` | std→Cursor adapter；map/filter/take/skip/chain/indexed 逐步归推进；take 到限不再拉，None 的终止依赖 source 契约；非有限源的 `toArray` 理所当然无界。状态不承诺线程安全。 | T:336–355 特别独立计 transform 次数证明 take 未过拉；skip 空源、chain alias 及回调抛错后的 cursor 恢复策略无断言；并不将新 Cursor 称为 std Iterator 的透明替代。 |
| `json/json.cj` | 格式位置和树状态分别在 Parser；拒绝 duplicate、dangling token、raw control、lone surrogate；Escapes UTF‑8 和整数共用 `text.parse`；depth/item/text 限额；渲染保序及合法 utf8 span。 | T:460–552 误格式、整数/异常位置、Unicode、三种资源上限与 TypeError；`process_tool` 同一公开 parse 进一步证深度、顶层类型和拒绝无 spawn。公开树允许自行用可写 Map 构造环，render 无 cycle 上限、调用前提是 tree；非常大 maxDepth 的递归栈保障本轮无相同 SDK 结果。PD‑05。 |
| `log/log.cj` | Clock/Sink 显式注入；severity gate 在内部字段前；scope 不改 parent；格式器逃逸 LF/CR/TAB，以发布顺序格式化；MemorySink / FixedClock 共有可变状态无同步，不假定线程安全。 | T:913–938 固定时钟、阈值、字段顺序/quoting、换行和分立 scope；原未检验持有数组变更，PD‑11。Sink 文案提“失败报告给调用方”但接口为 Unit，未定义 sink 自有报告协议；默认 fmt/log 依赖时间源形状与 `oros.time` 设计表不等同。 |
| `path/path.cj` | POSIX 词法 profile；NUL 拒绝，join 不归一化，绝对右操作数替换；parent 保留根斜线拼写，绝对 `..` 不越根，relative 未解保留；等值/哈希基于拼写。 | `examples/path`:14–54,56–94 22 矩阵/11 join、保拼写、NUL、Unicode、幂等；PD‑12，不把词法组合当文件系统 containment。 |
| `serialization/value.cj` | `Map` 维护插入次序和 lookup，同 key 替换不变序、remove 调整次序；strict accessors、Limits 正数；Array/Record 暴露可写引用，文本注释还写浮点原文但 enum 只有 Int64。 | T:460–552 用 JSON 侧落实保序与类型错，CSV/TOML 经同一 Map；表的 remove/reinsert 顺序与有意 alias 没独立证。字段/流接口缺口 PD‑05；不把章首浮点落后注释当 support 变更。 |
| `text/text.cj` | 标准 String UTF‑8，码点计数/切片步宽、不把 `start+count` 当合法边界；ASCII 转义对精确字节和 Unicode透传，异常不暴露半成品。 | `examples/text`:19–56 多宽度 UTF‑8、末尾和整数极值、非法转义、ASCII trim；字素／显示宽度不是该包义务。 |
| `text/fmt/fmt.cj` | 码点宽度、locale/输出独立；零填充在负号之后，固定点用 UInt64 幅值、除法前比例守卫，负数/大 scale 不溢；模板 literal span 保 UTF‑8。 | T:150–190 非 ASCII、Int64.Min、模板缺值、定点大比例；PD‑09。 |
| `text/parse/parse.cj` | radix 和偏移先守卫、signed/unsigned/decimal 通用逐位处理；TextCursor.expect 不消耗失败，报告首差或 EOF；`takeWhile` / `advance` 走字节，混合 Unicode predicate/字节中间位置的 string slice 语义需目标 SDK 证明，不将其断言为确定故障。 | T:192–333 含双符号/比例超限、cursor 三种 expect 信号；PD‑10；`lineColumn(at)` 每次重扫，诊断循环可累成 O(n²)，契约未要求摊销。 |
| `toml/toml.cj` | Map 建表、length-prefixed 区分 dotted identities、值/数组/注释/quote、裸键文本/数组/item 限额、类型/OOM 边。 | T:753–842 两种字符串/quote 身份、显式表重复、text/depth/item 负例；独立配置 app 以真实 argv/TCP 核对选择。PD‑04/05。 |
| `url/url.cj` | 区分空/无 authority、query、fragment；RFC 相对合并、点段用 stack O(n)、保护 no-authority 路径意外 `//`；normalization 不解 reserved；HTTP 特化留 HTTP。 | U:31–109,116–219,226–336 RFC 分解/解析/回渲染、resolve/normalize 矩阵及身份；原规范和测试不足见 PD‑02/03。 |
| `oros.cj` | 仅根声明，无可见重导出/启动；`core/cjpm.toml:1–6` 静态且无外部包依赖，样例 manifest 指 `../../core`；符合 `wirestack-interfaces.md:9` 无根重导出。 | 纯项目 `examples/{bytes,text,path,tools,pure_io,url}` 与 packaging 独立用例存在；实际 .cjo/动态依赖/ABI/SDK 锁未重新取证。 |

## 跨包链、九维边界及无运行证据的结论

1. **P2 工具链（TERM-FILE/JSON/ARGV/CAPTURE/STATUS/OBSERVE/REAP/PACK）**：`examples/process_tool/src/cli.cj:29–61` argv→ `text.parse.unsigned`/`Path`/`ProcessCommand`，单 argv 数组并非 shell；`input.cj:10–33` file backend→`readToEndDirect`拥有工作 ByteBuffer→正好 `FILE_MAX` 或 +1，`input.cj:36–60` UTF‑8/JSON/strict Value→预检错 2；`main.cj:23–37` 仅成功进入 capture；`pipeline.cj:74–115,159–218` 两观察者与 owner 的捕获分开，reportResult 不把观察失败当捕获结果，OS exit 优先级 `3>4>5`，finally 拥有 shutdown；`output.cj:14–25` output.prefix 通过 `ByteView` 小片调用纯 hex encoder。`consumer/interop/process_tool_interop.py:249–319,350–405` 独立比较实际字面参数/文件/准确二进制前缀、内核写量、PID wait 状态、观察者/退出次序；不把日志模板、进程消失或 `oru.cli` 的示例替代工具断言。没有重审 Linux 各 lane 状态机或底层 C shim，本分区只核对所涉跨包边。
2. **P3 配置＋网络（APP-SOURCES/PREFLIGHT/BODY/TRUNCATED/CLOSE/PACK）**：`settingsFrom`→两个显式 TOML Reader→`Value.Record(Map)` 的键/值→`Resolved` 每键优先级与 Origin→`HttpOrigin.parse/withTarget`（PD‑03）→`CountingDialer` 实际数值装配；`examples/config_http/src/main.cj:55–83` streamBody 用 4096 字节请求以及 1 字节 overflow probe，只交付允许前缀；`:89–131` response/client/network/streams 各自主体释放并保留失败；`consumer/interop/config_http_interop.py:56–79,82–253,256–280` 两真实监听方、真实 connect、Host/target bytes、应用 prefix/独立 FIN 或 reset/实际 OS 状态；无参数秘密进 stdout/诊断以该独立场景为设计，不本轮声明通过。
3. **架构和制品**：确认归属与公开 import 关系、无生产 `oros.testing`、无根 provider 自动启动、无隐式文件/网络读取（`Environment.current` 单独显式读取标准环境）。设计列的 `encoding→io`、`serialization→io`、`json→io`、`url→encoding` 等在当前源码并不都出现；这不是“严格少一个 import”违反分层，真正缺口是能力未接入/发行范围没有准确标识。`takeArray` 为直接可辨架构违例。排除纯文档历史绿灯跨头复用。
4. **并发生命周期／异常取消／FFI**：纯函数无 own/delete/cancel 协议，mutable values/cursors/sink/clock 经同步外观交给调用方；外部 tool/app 明确资源拥有者。所读基础包唯一 `unsafe` 为 ByteView 短期托管存储互操作；短路径无 FFI，实际 SDK pin/copy 分块依赖固定版本，未实测。值解析统一抛结构化错误的已确认缺口见 PD‑04/07–10，异常失败不自动扩大取消义务。`String` 上限、递归栈、2 GiB 分块、低堆 OOM 都不能用别的 SDK 或同名用例宣称通过。
5. **验收**：当前至少 PD‑01–05 使相应 P2/P3 义务不能整体记已闭合。Main 可先对 `tools`、`url`、`path` 外部用例及 `config_http` 拒绝／HTTP 两入口作同 HEAD 后的定向 Daily 检验，再走授权的发布门；本分区未执行。未读范围限未被分配的语言实现/native backend、夹具剩余部分及历史日志原件；20 个归属实现中没有未读文件或区间。
