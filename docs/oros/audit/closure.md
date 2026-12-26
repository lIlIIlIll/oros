# 整改与验收索引

被审基线是 `9e62e2ab5e67e83ae3db9335ee2a92402130d763`。这里解释整改后的观察对象；[主报告](../delivery-audit.md)单独给出运行所对应的冻结版本、最终裁决及限制。分区报告的「未运行」指独立静态审阅者没有运行，不是整轮没有运行。正确的总返回码不能替代下列分项断言。

| 发现／范围 | 改动的边界 | 可区分的证据入口 |
|---|---|---|
| ProviderEngine 终结、祖先停止、文件外观事务 | 合法域先锁存；异常不免除退役；公开结果不得先于真实归还；构造外观失败不夺走调用方资源 | `core/src/io/engine_test.cj` 的读钟、注销、绑定槽及 scope 案例；`scripts/matrix.py` 的 `SR-CLOSE-RESERVE`。原 HEAD 的同一读钟用例因真实调用成功而失败，不是负编译。 |
| Provider 时钟重入（D-016） | 首次终结登记时，宿主无法预言未决同绑定操作是否能独立完成；只拒绝回调线程上对仍可能依赖本次 `Closed` 的同步等待。另一绑定和已封存、只待退役的操作仍可等待。拒绝不等于退役 | `terminalClockRejectsItsStopDependentReadButWaitsForSiblingRead`、`terminalClockMayWaitForSameFileAlreadySealedOnAnotherExecution`、`terminalClockRefusesUndecidedReadThatLaterSucceedsOnSameFile`。最后一个反例在同一回调内先被拒，独立任务交付后再观察同一读成功，核对原始哨兵、闹钟注销与唯一释放。见 [D-016](../../../DECISIONS.md#d-016首次终结时钟回调中的同步等待边界)。 |
| `PD-01` 至 `PD-04`、`PD-07` 至 `PD-12` | 单来源同一路径的冲突不能静默覆盖；URL 组件／HTTP origin-form、TOML 表深度／重定义、CSV 列和形状、重复 CLI 参数、负宽度、溢出字节位置、日志字段隔离与路径重建 | `examples/{tools,url,path}/src`；真实 `config_http` 在请求前核实合法性，独立对端检查 Host、目标、字节前缀与断开。CSV 空行不能与一个空字段混为零字段。 |
| `PD-05`：数据、CLI 对外缺口 | 八个短读短写的同步编码转换；JSON 按调用方限额迭代建树、验证再渲染；显式字段映射；TOML 有限生成；CLI 分支／补全 | `examples/{encoding_stream,json_stream,tools}` 静态独立消费；JSON 的 2,049 层、深度／条目分别超限、环与非环共享、已知语法错后的读故障哨兵。应用限长读整份输入不是此项证据。 |
| `PD-06`、同步 I/O／缓冲／文本 | 通过 `ByteBuffer` 公开入口取得存储；连续内存与队列返回切片、绕回才整理；准确计数不得为负；已交付前缀、失败后缀与缓冲状态分别保留 | `examples/sync` 检查精确恢复内容；`core/src/io/{byte_queue,memory_stream,tools}.cj` 中的测试证明 backing 与偏移／缩读窗口，未实际传输 `Int64.Max` 字节。 |
| 托管组合、管道、时钟、测试支持 | 父级停止、已登记的终结任务、普通读写槽、半关闭、作用域归属及公开操作是不同状态；清理不得吞程序错误 | `core/src/io/{composition_test,pipe_test}.cj`、`examples/{pipe,testing,sync}`。用真实退役闩、已占槽的 Busy、源／目标哨兵和观察时序，不用 sleep 或单一输出总量代证。 |
| `LNX-01` 至 `LNX-09`、`F-EXIT`、`R2-EXIT` | 原生文件实现专享 backend stop；指标在 free 前快照。file 与 stream 分别确认 quiescent、真实 join、原因、ack、控制块退役和 free。一个 lane 的故障不能遗留另一个。文件 errno 与流的每代晚原因不混用 | `consumer/native/file_probe_surface.c` 真实 `pread`；`shutdown-final`、`nm-m6-notify`、`nm-m7-final-join`、`stream-mixed-{init,exit,file-wake,stream-wake}`。`scripts/matrix.py` 按 lane、资源类型和故障窗口分段判真。 |
| 进程、数值网络、系统 resolver | 提前失败撤销 native 分配，通知恢复不能遗漏第十六次 `EINTR`，结果报告分配失败后仍退役；UDP 保留报文而非 EOF；观察退出失败不能被下一次清理改写 | [逐项复核](process-net-followup.md)；`net-hint-read-error`、`net-final-hint`、`resolver-notify-fault` 同时断言原对象与真实 destroy；`consumer/interop/process_tool_interop.py` 区分实际等待失败、非零退出和捕获超限，不以 PID 消失代证。 |
| HTTP、time、concurrent、testing | 所有权、首错误、正文进度、连接可复用条件分别判断。需要终结时同时停止交换及消息正文，禁止同任务等待自己的借用；100／103 与最终响应不同 | `core/src/http/{connection,body_reader,chunked,head_parser}_test.cj`；空 pipe 上的 response opener 读请求体，归还后原所有者还能用；真实终结只发生在 Owned 传输且只发生一次。 |
| `NP-01` 至 `NP-06`、验收资料 | 不把历史数量重释成现行时序；区分 peek 封存后但未观察、真实在途取消、短写后的准确后缀、不同输入的分组／分块与错误位置 | `nm-m36-byte-peak` 只对同一真实文件请求排序并禁止重复 copy；管道、同步与工具三个外部消费者分别断言所承诺的内容。见[治理勘误](governance.md)。 |
| `DEL-01` 至 `DEL-05`、选配及发布 | 两次真实打包相等、各自原始链接证据、规范 tar 内容／元数据与许可；负编译必须命中正确原因。只从带锚的成功三门中选择公开 payload，不输出原始本机日志 | `scripts/release_selftest.py`、`scripts/release_export_selftest.py` 的负控只证明校验器。真实 `scripts/release_runner.py`、`scripts/release_export.py`、迁移后 `sha256sum -c`、确认实际动态加载路径再运行，另用静态 Linux 归档重链运行。 |

**不合并的证据**：文件 M1–M36 不代替 TCP／OS pipe；受控扣留不是无限时长实测；已识别的字节／错误身份不意味着可以猜测未知进度；注入的可捕获分配异常不等于实机各分配点都已耗尽；静态源码、纯 combined 以及带 Linux 原生库的静态消费分别签发。未选择 P4、TLS、其他平台或 SDK。
