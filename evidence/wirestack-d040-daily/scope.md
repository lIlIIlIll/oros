# D-040 · HTTP 内容缓冲额度

Linux x86_64 GNU、Cangjie Daily `1.3.0-alpha.20261126001016`（cjnative），上游 Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`。`changes.tsv` 以源文件及用例名为键，含 D-039 的全部 106 个键和 21 个受影响的原有映射；只将两条 SSE 候选升为定向。`unit-cases.txt` 收录 99 个直接目标和压力复跑补充项，去重后共 131 个，每项在所属包内只有一处测试定义及一条 Daily 通过记录。

- 独立设计与增量复核：排队者在注销期间保留队首，注销失败、封存、取消和过期均不交付；立即接纳也须校验取样版本。解码失败以协议错误为主，内容占用在下层终结前归还。HTTP/1 编码拒绝在传输 abort 回调中重新取得全部额度。SSE 保留已提交游标，不跨响应累积第二份预留。
- `attempts.sha256`：core1 的 840 项早于两项复核修正；core2 捕获可变局部变量导致编译拒绝；改为原子见证后 core3 以 `cjpm test src/http src/http/gzip src/http/sse -j1 --no-color --no-progress --timeout-each=15s` 通过 843 项。`binaries.sha256` 与 `stress*` 绑定五组 44 项各 10 轮，均成功。app1、app2 的独立 gzip 对端各收到 17 个请求，完整协议门禁也得到同一结果；持有 gzip 预留时，竞争 SSE 未到达对端。
- `daily-pass.sha256`：570 输入、6 项覆盖、563 资格文件、199 份日志。2,031 个核心用例、195 个场景、95 行矩阵通过；矩阵副本重放一致，移除半关闭事件后 NET-TCP 失败。IPv4／IPv6 独立组播复用同一消费二进制。`protocol-inputs.sha256` 绑定 628 个实网输入，与 Daily 重合的 452 项摘要一致。`review.sha256` 与 D-039 的独立根分别核验。`negative-controls.tsv` 记录 39 项拒绝，包含历史网络日志变异。
- `gates.sha256` 绑定受信入口、Daily 和两轮打包回执。两轮 810 项输入及 146 项制品与锁文件逐字节一致。`export.sha256` 对应的 485 个普通归档成员逐一匹配解包字节，所有者名为空、数字 ID 及时间戳为零、无扩展头。基础重定位通过，`installation.sha256` 和 `relocation.sha256` 绑定选配 AWS-LC 组合，独立 ALPN 与自适应池输出一致。`protocol-results.sha256` 索引独立协议原始运行的 106 个输出。
- `GzipClient` 的缓冲等待继承调用方绝对截止和父取消，未配置另一个更短的客户端总超时。该条仍为候选。共享预算按实例计费，不代替按路由／源站分层的缓冲池，不证明服务端观察、正式性能、其他平台或长稳资格。
