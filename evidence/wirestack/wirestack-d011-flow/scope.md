# D-011 双工清理、接纳与 HTTP/2 流窗

Linux x86_64 GNU，Cangjie Daily 1.3.0-alpha.20261126001016（cjnative）。固定上游 d496a242fec98cc3271f8f71b5a79a3aba60feea。`changes.tsv` 按上游文件、方法覆盖既有判定：新增 8 原文、10 定向、25 替代；58 项重绑不计新增。`assertion-balance.tsv` 独立统计替代。47 个核心目标在本轮 Daily 所属包内各有唯一通过记录。

- `attempts.sha256` 包括修复前 3 字节流窗上传超时、修复后一次 multipart 变异用例超时（原因未定）和定向 1,323 项通过的运行。HTTP/2 隔离切片与 writer 合计 143 项通过，RFC 7541 两表一致。`stress.sha256`、`binaries.sha256` 对应合并前定向二进制：4 项流控各 20 轮，7 项清理、4 项 TLS 及真实网络场景各 10 轮，不冒充合并版压力测试。
- 较早的隔离树缺 fs-publish、process-tool-run，矩阵两行未执行，不作交付。合并后在新目录运行 `release_runner.py`。607 个 Daily 输入、6 项覆盖、202 份日志，2,089 项核心、198 个场景、97 行矩阵通过。副本重算逐字节一致；删除半关闭事件后 NET-TCP 失败。独立组播命名空间绑定同一消费程序。
- `validate_wirestack_protocols.sh` 独立对端通过，662 个输入与 Daily 重叠 466 项，摘要一致。`protocol-results.sha256` 绑定 106 份输出。文件服务沿用主表 D041-files 三项原判，另强制核对本轮实际原生实现、根目录操作及 HTTP 和上传生命周期重放，不能只用旧回执。原生 mTLS 另核对七项客户端测试和对端事件。
- `gates.sha256` 绑定发布锚点与双轮回执。两轮 844 个输入、146 项制品分别一致。`export.sha256` 对应 504 个普通文件，属主名称为空，数字 ID 和时间为零，无扩展头，逐项与安装字节一致。基础重定位及选配 AWS-LC 安装消费通过。`negative-controls.tsv` 记录判定、日志和源码变异拒绝。
- cloc 2.10 按 C 近似：相对 D-041，http2_connection.cj 1,272 → 1,264，接收正文处置归入 http2_received_body.cj；flow_control.cj 631 → 636，接收窗和信用仍由同一把锁仲裁。回执常量与校验器分离。语言感知复杂度门禁未运行。非 Linux、正式性能、混合长稳和剩余断言未经本轮验收。
