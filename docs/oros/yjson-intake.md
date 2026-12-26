# yjson 来源准入与验收索引

`Y01` 固定迁入 Oros 的 yjson 源码、许可和断言输入。`Y02`–`Y08` 的目标路径是迁移映射，不代表已发布接口或已通过的测试。工作状态见 [PROGRESS](../engineering/PROGRESS.md#yjson-独立恢复点)，新数字契约见 [D-018](../../DECISIONS.md#d-018json-保留合法十进制数字的原字面)。

## 固定输入

| 账本简称／仓库 | 提交 | Git tree |
| --- | --- | --- |
| R／[yjson](https://github.com/lIlIIlIll/yjson/tree/419990fa8978f45ae2537c06b598bccb61e960e0) | `419990fa8978f45ae2537c06b598bccb61e960e0` | `e5bc61c81b45633e7cc65ecec11e0743c954645b` |
| M／[yjson_macros](https://github.com/lIlIIlIll/yjson_macros/tree/78c7e32bc70fcf5975e7b8f704c669e655bb2e4b) | `78c7e32bc70fcf5975e7b8f704c669e655bb2e4b` | `ead852e3121d20da4a497dda37bc60bbd3a33d17` |

R 的 `packages/yjson_macros` 是指向 M 的 `160000` gitlink。`.gitmodules` 的仓库、`cjpm.toml` 的测试依赖、`cjpm.lock` 的 commitId、发行图的测试边一致。只接受此 `0.2.0` 候选；不用 `0.1.1` 的 `.cjp`、二进制、日志、性能或发布结论。

| 清单 | 用途 |
| --- | --- |
| [yjson-sources.tsv](yjson-sources.tsv) | 2,171 个文件与 1 个 gitlink 的模式、摘要、许可及目标。`port` 改包名或适配，`equivalent` 用 Oros 实现相同义务，`retain` 保留原件，`replace-official` 专用于下述 yyjson 文件，`test-only` 不进入发行库，`no-distribution` 只审计。除 `no-distribution` 的 `-` 和 `test-only` 的 `@upstream` 外，目标必须是仓库中的普通文件。`@upstream` 表示从固定 Git 树获取原测试输入，没有本地副本；实际执行与否以断言账本为准。 |
| [yjson-api.tsv](yjson-api.tsv) | 1,128 行固定公开快照，包括 64 条 C 声明和 4 个宏声明。按上游声明与目标路径／符号对照；变更按各自阶段和理由验收，不以名称相似视为 ABI 兼容。 |
| [yjson-assertions.tsv](yjson-assertions.tsv) | 890 个 `@TestCase`、1 个独立 `@Test func`，另有负例、C 用例、fuzz、基准和消费入口。需要宏展开的测试进 Y05 独立消费工程；混合文件逐测试分配，不能给 Pure 增加宏依赖。标准语料按文件／零基 case（Schema 还按 group）逐项列出；须加载国际化格式插件的向量由 Y07 执行。 |
| [yjson-oros-obligations.tsv](yjson-oros-obligations.tsv) | Oros 保留及替换的 JSON／序列化断言、Terminal 零启动回归及新精确数值、格式和收据断言。首版审计表只用来核对义务 ID，不把其历史通过复制到此表。 |

本页及四份清单保留 [D-022](../../DECISIONS.md#d-022json-使用-oros-的命名和基础能力) 之前的源文件与符号映射。验证历史记录时，从对应 Oros 冻结源码运行同版验证器，不能用后续工作树的字节替代已签收输入。

校验两个固定提交的 Git checkout：

```bash
python3 scripts/verify_yjson_intake.py "$runtime" "$macros" --corpora "$suites"
```

`runtime` 和 `macros` 是上表两个 checkout。`suites` 包含下表中经 SHA-256 校验的压缩包，文件名为 `<仓库名>-<提交>.tar.gz`。不提供 `--corpora` 时用固定索引摘要校验向量身份；提供时逐条与语料原件核对。成功输出 `PASS yjson intake`，表示账本与输入一致，不表示运行时功能通过。公开声明另按固定 `generate_public_api_snapshot.py` 对真实 CJ 声明、独立宏及 C 头生成并核对；生成器运行时将配对宏源码放入 gitlink 对应路径，不同步分支。生成协议须在 Y05 用真实展开、已编译 V1 消费者和错误版本拒绝验证。

`not-run` 行不填执行结果或摘要。常规实测行引用 `evidence/yjson/yjson-…/` 内的 JSONL 记录，绑定判定、原断言 ID（仓库、源路径、case）、Oros 入口和同轮 `sources.sha256` 摘要。验证器同时核对 Oros 入口文件字节和日志摘要；上游日志或历史同名事件不能作为当前通过证据。

搬迁后的 combined JSON 消费单独核对[分支回执](../../evidence/yjson/yjson-branch-combined/results.tsv)：打包门实际输出 `PASS combined-json-stream`，在无原源码的搬迁目录用交付件重链后输出 `PASS json-stream`，并核对装载的 `liboros.so`。回执绑定这次消费的源码清单和两个输出，不替代冻结归档的资格记录。

## 许可与分发

- R 与 M 第一方分别附[原 Apache-2.0 文件](../../third_party/yjson/LICENSE)、[宏原 Apache-2.0 文件](../../third_party/yjson_macros/LICENSE)。迁入文件保留适用版权与署名，清楚标注修改过的文件。需要单列的四个基准源码带 Huawei 版权和 Cangjie Runtime Library Exception 声明，不按这两份根许可发布。新制品只带其实际装入代码需附的许可与 notices。
- [原 R notices](../../third_party/yjson/THIRD_PARTY_NOTICES.md)记录 yyjson 0.12.0。R 中 `yyjson.c` 的实际摘要是 `f6523bb477c3b43118f397a0d5f2738551332176b5df21cc4de5535d7f15482f`；与[官方固定源码](https://github.com/ibireme/yyjson/tree/8b4a38dc994a110abaec8a400615567bd996105f)只有第 154 行的 MSVC 选项注释不同。Y07 从官方提交取得 `src/yyjson.c`、`src/yyjson.h`、`LICENSE` 原字节，SHA-256 分别为 `ac2e9bbb2e2d9149d90878d40506a1d624fa0b33c979a11b61075c54782c6d6a`、`175867c5493a5df648cec566717fa1c29aa2f6096f5f0cf1efad0b65e1f6d7b3`、`45e384d3d52c73cba3a64d6e6c25d47cd738cd8a55c30629e3201046eda62947`。后二者与 R 相同。适配器和符号隔离单独实现；Pure 不装入 yyjson。
- 共链接对照为 yyjson 0.11.1，tag 解引用到 `9e24d6bcead647231f81173cc5c6bb6c097c00e4`；上游 CI 使用 tag 压缩包，SHA-256 `610a38a5e59192063f5f581ce0c3c1869971c458ea11b58dfe00d1c8269e255d`，原 MIT 许可。仅用于 Y07 独立夹具，不装入制品。`libidn2` 是 Y07 扩展格式的显式系统依赖；验证实际开发头、动态库、版本与许可，不复制或静态装入系统库。未确定可再分发的输入不进入制品。

| 外部语料（仅测试缓存） | 固定提交 | 压缩包 SHA-256 | 归属与断言 |
| --- | --- | --- | --- |
| [JSON-Schema-Test-Suite](https://github.com/json-schema-org/JSON-Schema-Test-Suite) | `b01af8c8d50244a2eb4dd3e01073e24823aa8691` | `76915a25b6333f77cc37f2a9ff714f8feb9435b588ed2a7e48f6236257afa6d7` | MIT；2020-12 必选 1299、可选 964；跨 draft 与旧 `dependencies` 兼容两个文件不属此范围。 |
| [jsonpath-compliance-test-suite](https://github.com/jsonpath-standard/jsonpath-compliance-test-suite) | `7be7c1fc28057c91e8eefaf197060fba7ed43acd` | `e4dd491e865f756b4e060d338217d329c1423e7e40a6987bf803b88c230f57e5` | BSD-2-Clause 与 NOTICE；703 条按具体结果、顺序或语法拒绝判定。 |
| [json-patch-tests](https://github.com/json-patch/json-patch-tests) | `2a928f9044aad35c74e2788d498bcf2c6b91adea` | `4b7d9e50bcd6be33d8c36818084c572b3e641f38608ba88522159a0a9fd700c4` | 原 README 的 Apache-2.0 声明；两个测试文件 108 条，原禁用项不计。 |

## 实施出口

Y02–Y04 在一个可构建变更中替换 Pure 文法、`Value` 解码和 Oros 流接头。单独验收精确数值、下游格式及完整流契约；不把历史整数剖面的签收结论改写成新契约。Y05 宏和 Y06 算法只依赖稳定的公共契约。Y07 每个后端有独立的来源、许可、链接与真实执行观察。Y08 在同一冻结源码与指定 Daily 上完成回归、性能、内存安全、离线向量及独立消费；现存首版与 Wirestack 证据保持原范围。

### 资格输入回放

使用项目指定的 Daily 和同一轮安装制品。`combined` 指 combined 包中含 `liboros.so` 与 `.cjo` 的目录，`install` 指 JSON 选配安装根；`new-work` 必须不存在。回放工具使用已冻结的上游输入，不改上游 checkout，不替代 `scripts/validate.sh` 或 `scripts/validate_packaging.sh`。

| 工具（从仓库根运行） | 参数顺序 | 判定 |
| --- | --- | --- |
| `python3 -B src/json/json_qualification/replay_programs.py` | `runtime macros suites combined install new-work` | 七个程序入口；运行时冻结逐进程验证，标准向量含 Pure、IDN 两条独立执行线。 |
| `python3 -B src/json/json_qualification/replay_doc_profiles.py` | `runtime doc-ir.json combined install new-work` | 输入为固定 `cjdoc` 0.7.8 生成的 Doc IR v18；对照上游声明清单，逐例执行原编译、输出或诊断契约。`runtime` 须含原声明清单和工具脚本。 |
| `python3 -B src/json/json_qualification/replay_benchmark_inputs.py` | `runtime combined install new-work` | 复跑选定输入、语义前置断言、固定工作量和 Pure／Native 校验和。SDK 的 `CANGJIE_STDX_PATH` 指向已安装 stdx。 |
| `python3 -B src/json/json_qualification/compare_java_fixtures.py` | `runtime jars combined install new-work` | 用同一输入字节核对 Fastjson2 2.0.52、Jackson 2.17.2 的模型字段；JMH 1.37 及其依赖摘要见[对照收据](../../evidence/yjson/yjson-qualified-java/checks.json)。 |
| `python3 -B src/json/json_qualification/replay_seven_preflight.py` | `runtime peers candidate sdk new-work` | `peers` 是按[外部收据](../../evidence/yjson/yjson-qualification-external/checks.json)校验并重建的比较器目录；`candidate` 是仓颉基准回放已构建的工作区。只执行七库正确性前置门，不生成正式计时收据。 |
