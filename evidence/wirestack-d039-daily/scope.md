# D-039 · 有界测试传输及网络断言

基线为 D-037 的 `entrypoints.sha256` 所指主表；上游 Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`。`changes.tsv` 以源路径和用例名为键。本轮 106 条变化中新增 28 条定向、22 条独立复核通过的替代、3 条候选；53 条保持原状态。`alternative-verified` 不算上游等价通过。`review.sha256` 绑定逐项核验和归一化事件，后续重放单独记账。

- Linux x86_64 GNU，Cangjie Daily 1.3.0-alpha.20261126001016，cjnative。`targeted-8/9/11.sha256` 分别绑定 `cjpm test` 的 testing/net/io/concurrent/http、testing/http、testing/tls/http.gzip/http.sse/http.secure，各 977、715、332 项通过，集合有重叠。第 9 轮新增同监听器两连接回收；第 11 轮加强 TLS 故障与 gzip 清理断言。独立 `examples/testing` 消费通过。`stress*` 覆盖双工、监听器、DNS 与 H2 窗口的 32 项各 10 次。`prior-attempts.sha256` 保留 DNS 零命中过滤器和 TLS 误查外层异常身份的失败；最终核对首个 cause 原对象。
- `daily-pass.sha256`：568 个输入、6 项覆盖、561 个资格文件、199 份日志，2,019 个核心用例、195 场景、95 行矩阵通过。`unit-cases.txt` 仅列本轮主表直接引用的 75 个目标，按所在包及唯一用例核对。副本重放一致；删除 TCP 半关闭事件后 NET-TCP 拒绝。IPv4/IPv6 组播独立运行复用同一消费二进制。`negative-controls.tsv` 的 25 个反例均被拒绝。
- 独立复核后修正半关闭占槽和升级后 close 加入结果；DNS 用 AAAA 否定清除 A 别名；错误坐标和通用清理竞态不足者保留候选。TLS 故障由脚本引擎触发，不作为 native 证据。`validate_wirestack_protocols.sh` 独立通过，`protocol-inputs.sha256` 绑定 626 个输入。`release_runner.py` 两轮 146 个制品及锁文件一致，`release_export.py`、`supplemental/relocated.sh` 和 `supplemental/wirestack-relocated.sh` 通过。跨平台、正式性能与长稳不在本轮结论内。
