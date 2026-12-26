# Oros 真实下游试用

本仓的发布接收工具 `tests/trial/` 是这次试用的消费者。它从交接包构建，对本次发布的真实逐项表、门清单和收据进行对账。两条消费路径都不写交付数据；Linux 文件配置需要可读写的副本。结果属于本项目的实际使用，不代表已有第三方部署。

**接受对象：** `dist/oros-linux-x86_64-daily-11baa5ca/` 与其归档 `oros-linux-x86_64-daily.tar`，SHA-256 `11baa5cad5c9a8aa5ba556701dd38575b5816f246bb8f6a5c99e63b93c110ae5`（35,788,800 字节，217 个普通成员）。上一包 `1d0cd5a8…` 只用于打通消费者；本文的数字全部来自新包实际运行。

## 消费者与用途

| 位置 | 选配 | 用途 |
|---|---|---|
| `tests/trial/trialcore` | 纯库 `oros`（`cli`、`csv`、`json`、`serialization`） | 共享的判定逻辑：解析保留表、核对声明计数、跨文档比对摘要字符串 |
| `tests/trial/pure` | 纯库，无 provider、无 native 归档 | 文件经 `std.fs` 进入；用一个可执行文件承载全部纯库判定 |
| `tests/trial/backend` | 显式 `oros_linux` + 归档 `native/liboros_linux_native.a` | 用 `openWith(Some(LinuxFileBackend(engine)), …, OpenMode.ReadWrite)` 打开，`readToEndDirect` 读取，`file.direct.length()` 取长；目录枚举用 `std.fs` |
| `tests/trial/run.sh` 和 `tests/trial/receive.py` | Bash、GNU `sha256sum`、`tar` 和 Python 3 | 用独立传递的摘要绑定所有交接文件，再解包、构建、验证拒绝路径，并将两条消费路径的结果与收据比较 |

两个可执行文件共享同一份 `trialcore`，差别只在文件打开方式。这正是试用要证明的分界：纯库不因导入而加载 provider，选配了 provider 的消费者能对同一批真实数据得出完全相同的结论。

## 复现命令

首版 `11baa5ca` 的 `oros.serialization` 尚未提供 `ExactNumber`；复核它时使用首版接收工程，
不要用现版接收程序编译旧库。在已加载 Cangjie Daily `1.3.0-alpha.20261126001016` 的 Linux x86_64 环境，从仓库根执行：

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-trial.XXXXXXXX")
delivery=dist/oros-linux-x86_64-daily-11baa5ca
# 从可信交接记录取得，不从待验目录计算。
manifest=be056b76995011405e1f37d3143e62394044f8d7459198c1946aee788e21160d
git archive 8365547043ea1734cea68e323e8059e80bc6f4ef trial | tar -x -C "$work"
bash "$work/trial/run.sh" "$delivery" "$delivery/oros-linux-x86_64-daily.tar" "$work/run" "$manifest"
```

`run.sh` 校验交接清单及其全部载荷，校验解包目录的内部清单，再把消费工程自身的源码复制到新目录。CJPM 的 `OROS_TRIAL_ROOT` 只指向解包根，不继承先前工程的 lockfile 或构建产物。缺参、缺文件和数据不一致分别断言退出状态；成功还须两条路径对账一致，且其场景数、矩阵数、归档身份和基准中位数与收据独立相符。

第 4 个参数须由可信交接方另行提供。如果同时用待验方改写的记录、清单和新摘要，对账一致也不能证明来源。总清单绑定 `gates/release-anchor.json` 的实际字节，消费程序比对各记录对同一锚的引用；这两步不替代签发者身份认证。

现版按[候选签收流程](release-ledger.md#现版候选从三门到接收)准备同轮完整交接目录，使用
`bash tests/trial/run.sh "$delivery" "$tarball" "$work/run" "$manifest"`。
`manifest` 必须是独立提供的 `DELIVERY-SHA256SUMS` 摘要，不是 tar 摘要。归档可在本地改名，
但清单中的唯一归档名、内容摘要必须与收据一致。接收端核对 `receipt.json` 的 `target`、
实际 `cjc -v` 和安装说明首行，拒绝跨 SDK 组合。

## 实际结果（新包）

- 归档与独立摘要一致。包内清单校验了 216 个载荷；计入清单本身，共 217 个普通文件、解出 35,595,236 字节。
- [纯库](../../tests/trial/evidence/11baa5ca/pure.facts)与[显式 Linux 后端](../../tests/trial/evidence/11baa5ca/backend.facts)各报告 42 个事实。四对交错运行均退出 `0`，事实逐项相同，收据投影独立核对通过。[消费者源码摘要](../../tests/trial/evidence/11baa5ca/consumer.sha256)独立于发布包的资格记录。
- 关键对账：义务表 1,099 行（1,079 `pass`、20 `n/a`）、`scope.txt` 1,099 行与之同集合、`nonpass.tsv` 20 行且与 20 个 `n/a` 行同集合、6 张原表摘要；evidence-index 引用同一归档与锚 `0631bb73…`，attestation 绑定的 receipt `4a7bc9a3…` 与归档同源；scenarios 184 行、matrix 95 行全 `pass`；benchmark 3 个操作各 7 批，派生中位数 `2183646.5 / 260942.3 / 2315.0 ns/op` 与声明一致；`oros=0.1.0`、`oros_linux=1.0.0` 取自归档自身清单。
- 错误的外部信任摘要在解包或构建前被拒绝。CLI 缺参退出 `2`；缺文件退出 `3`（Linux 后端对不存在的归档报告 `transferred=0` 和 `native=2`，即 `ENOENT`）；改动 `scope.txt` 使两条路径均退出 `4`，明确报告 ID 集合不符。

**独立复审。** 未编写消费程序的审阅者在新目录用同一归档重建，得到与已存事实逐字节一致的结果；纯库 ELF 未引入 Linux `ol_*` 符号。篡改交付附件、传错受信摘要、改动收据中位数、伪造范围 ID 均被拒绝。审阅者核验的是接收与安装，不把这次运行写成另一次三门签发或私有见证重放。

## API 摩擦与实际工作量

1. **JSON 整数剖面不接受小数。** 本轮 `receipt.json` 的中位数（如 `2315.0`）不能用 `oros.json` 表示；整数剖面的 `attestation.json` 和 `evidence-index.json` 可直接使用。接收端用 Python 标准库的 `Decimal` 读取收据，逐个比对消费程序从 `benchmark.tsv` 算出的中位数。摘要校验不代替数值比对。
2. **无 `std.fs` 之外的目录枚举。** `oros.fs` 明确不枚举目录，`trial` 因此用 `std.fs.Directory.readFrom` 递归，Oros 只负责内容读取。这是设计边界，不是缺陷；但“完全用 Oros 遍历一件交付”做不到。
3. **只用只读模式做不到。** 文件后端只声明 `ReadWrite`（`O_RDWR`），没有 `ReadOnly`。只读试用仍须以读写打开现有文件并保证不写；对只读介质或权限受限的归档副本，这是实际限制。
4. **`DirectFile.length()` 不易发现。** 一开始按“provider 没有 stat”自行按 8 KiB 分块 `readAt` 扫全文件来求长度，把自造的 I/O 放大计入负载；随后在 `src/core/src/io/engine.cj:1619` 找到 `DirectSized.length`，改为一次 `spawnScoped { file.direct.length() }.await()`。正向反馈：能力在 `DirectSized`/`AsyncSized` 上齐全，但需要从 trait 而非方法列表找到。
5. **作用域是调用者义务。** `DirectFile` 的读、取长、关闭都必须在 `spawnScoped` 内；漏掉会在运行期由作用域拒绝。文档已写明，但错误出现得较晚。
6. **证据表不是 RFC 4180。** 义务表的 evidence 字段含源码引号，`oros.csv` 正确以 `StrayQuote` 拒绝；`trialcore` 用固定列数切分，并把 `oros.csv` 用在 scenarios/matrix/nonpass 上（实际解析 184/95/20 条记录）。这不是 Oros 缺陷，而是保真数据与 CSV 语法边界的实测。

## 真实负载与优化顺序

已安装的程序核对同一套 1,099 行裁决、184 个场景和 217 个归档成员。每次启动一个新进程，包含启动、遍历、读取、解析和对账，不含校验摘要、解包或编译。[四对交错进程的原始时间](../../tests/trial/evidence/11baa5ca/workload.tsv)不是冷盘实验，也不是单次系统调用开销。

| 消费者 | 用时中位数 | 观察范围 |
|---|---:|---:|
| 纯库 + `std.fs` | 57.2 ms | 47.0–67.3 ms |
| 显式 Linux 文件后端 | 331.1 ms | 321.2–344.3 ms |

发行数据只读对账优先用纯库：既满足权限要求，也是在本次输入上较快的配置。若业务需要 Oros 文件作用域和取消语义，下次性能取证先分开统计每文件的打开、`length()`、读取、关闭与作用域开销；在相同外部结果下比较，再决定是减少消费者操作次数还是改后端。本次没有把差额归因给某个函数，也未据此调整库的热路径。

功能优先项与耗时分开：先解决只能用 `O_RDWR` 的权限障碍；带小数的发布收据保留明确的十进制解析路径。随后改善 `DirectSized.length()` 和 `std.fs` 枚举搭配的可发现性。数值表示或只读后端若改变正式契约，需要独立设计与取证，不随本次试用默认为支持。

## 边界

- 实测对象是同一份新归档的两种安装配置，只覆盖 Linux x86_64 和指定 Daily；确认内容来自公开证据，不替代对私有原始见证的资格重放。
- 未改其他工程工作树，未上传，未使用生产凭据；所有临时目录在磁盘侧 `$HOME/.cache/agent-tmp` 下。
- 不把本轮结果外推为其他平台、SDK、TLS、native combined 或 P4 的资格。
