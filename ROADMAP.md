# Oros 路线图

按 [全库设计 §3](docs/oros/design.md#3-四阶段落地顺序) 划分 P1–P4。包清单和直接依赖以 [包边界](docs/oros/packages.md) 为准。本页规定何时可以进入下一建设阶段；执行顺序见 [docs/engineering/IMPLEMENTATION_PLAN.md](docs/engineering/IMPLEMENTATION_PLAN.md)，通过证据见 [docs/acceptance/ACCEPTANCE.md](docs/acceptance/ACCEPTANCE.md)，当前所处位置见 [docs/engineering/PROGRESS.md](docs/engineering/PROGRESS.md)。

以下四阶段是建设顺序记录。限定平台（Linux x86_64／指定 Daily）上，本页 P0–P3 所列的**已选范围**已通过并留有同源证据；未列出的条目与其他平台不随阶段推进自动获得资格。P4 未纳入本次交付，仍按应用需求逐项启用。

| 阶段 | 建设范围 | 依赖 | 阶段出口 |
| --- | --- | --- | --- |
| P0：原型工程化 | 分离正常与故障注入制品；迁移原型至正式包结构；按实际 SDK 和构建模式验证选配 | 正常构建可先行；正式包布局依赖共享类型归属与 Provider 扩展面；发布须另有后端资格 | 正常与注入消费方分别取证，纯库制品不引入 native，保留全部回归；不冻结实验探针。 |
| P1：基础与精确 I/O | `bytes`／`time`／`path` → `concurrent`／`text` → `io`／`fs`；`testing` 随契约建设；可选 Native Engine 验证 Linux 叶子文件 | 公开标准类型和目标 SDK；Provider 公共接入先于后端定型 | 共同字节与时钟契约、作用域取消及退役、有界内存管道、精确文件传输均有独立消费方证据。文件资格必须通过自己的最小门槛，不能由纯库结果替代。 |
| P2：工具开发链 | `binary`、`text.fmt`／`text.parse`、按需 `collection`、`iter`／`algorithm`、`env`；`encoding`／`serialization`／`json`／`cli`／`process`；可选 `term` 和派生宏 | P1 精确 I/O、限额、取消与作用域；原生进程后端还需 TCP／OS pipe 的底层 stream 资格，不依赖 P3 的公开 `oros.net` | 独立工具从显式参数出发，读取文件字节流，执行有限额 JSON 处理，经子进程管线得到有界输出并完成收尾；验证失败进度与取消。格式化不隐式输出。 |
| P3：网络和应用配置 | `net`、`url`、`http`；`csv`、`toml`、`config`、`log`；按需集成来源、sink 和派生宏 | P1 I/O 及对应平台的 stream 资格；P2 提供 `encoding`、`serialization`、`text.fmt` 等公共契约 | 独立应用证明配置来源显式合并、优先级与来源可追踪，以及网络流处理。HTTP body 保持流式，UDP 保留报文边界；HTTP 核心可不链接 TLS，不据此宣称已提供 HTTPS。 |
| P4：按应用需求启用 | 按 [包表](docs/oros/packages.md#1-生产包职责与阶段) 选择平台、密码／TLS、压缩／归档、值类型、资源策略、数据库与观测能力 | 只采用已选能力的依赖闭包；例如 TLS 需要合格的 crypto 和 net，D-050 的 cache 复用标准集合和 `oros.time` | 对每项启用能力分别证明所有权、可选链接与目标平台资格；缺少 provider 时明确不可用，禁止不安全或不精确的隐式降级。驱动与观测导出器可独立选择、发行。 |

## 原生能力的单向门槛

按 [Native I/O §12.7](docs/oros/native-io.md#127-门槛顺序) 推进：独立包经公共接口装配并收拢作用域 → 通知桥与队列 → Linux 叶子文件 → TCP／OS pipe → process → 其余资源。P2 所需的 OS pipe 和 P3 所需的 TCP 共用这一底层资格顺序，不形成 `process → oros.net` 生产依赖。纯库工作只受实际包依赖约束；可以并行建设，不提前宣告阶段通过。

阶段通过须满足全部适用义务。未启用的可选能力单列，禁止当作已交付。P1 的 Linux 验证不批准 libuv、stream、完整 `fs` 或其他平台；同样，P4 不要求实现全部候选包才允许发布单项已验收能力。
