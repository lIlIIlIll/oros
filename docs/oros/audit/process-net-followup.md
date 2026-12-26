# ProcNet：复核交接（仅增量；不把历史绿灯当验收）

原树 `9e62e2ab5e67e83ae3db9335ee2a92402130d763` 的 22 个归属文件和九维结论见 分区记录 `ProcNet-report`。本文区分已落实的修改、源内可判定断言与本次未亲见的运行回执；未更改共享仓库或运行构建、编译、测试。

## 资格边界：无需再加新公开控制

- `scripts/validate.sh:75–103` 将显式 overlay 应用至独立 qualification 副本；同一资格 CJO 分别正编两个网络负例源和 `consumer/negative/resolver_qualification_surface.cj`。`scripts/release_inputs.py:79–92,165–166` 登记 resolver overlay、两份强制正编日志。
- `scripts/validate_packaging.sh:452–464` 真正编译并运行外部正常 DNS 消费程序，对单槽 Busy、正常地址与后继处理、时钟清理和原错有正断言；`528–551` 再用**这批正常 resolver CJO**负编 resolver 专用 fixture。网络对应正常 CJO 是独立 HTTP-loopback 外部消费的产物。两个包分别比较 overlay 的完整 `public func` 集与负例调用集；每个名称须出现精确 `undeclared identifier`，编译器失败/超时/无关诊断不算拒绝。`scripts/release_inputs.py:102–110,145–148` 把负例、检查源及两份正常负编日志列入同源清单。
- 新网络故障注入在同一个资格 setter 中切换 stage/settle/report/endpoint，并不新增公共名；新 DNS 控制已由正常解析包的独立负例覆盖。物理 destroy 计数字段与函数只在 `OL_TEST_PROBES` 有定义；普通产物的 `ol_test_`/`ol_resolver_test_` 本就受到 `scripts/validate_packaging.sh:88–96` 的 nm 拒绝。不存在给正常构造器添入调试参数的路径。

## 修复和可判定断言（必须取同一个修后清单）

|范围|实际触发 → 公共效果|独立资源/因果判据|
|---|---|---|
|native staging ENOMEM、控制预算、初始化 fd|拒绝 6-byte 申请；15 次 EINTR 后第 16 次实读但保留 stale errno；另 16 次均 EINTR；拒绝冗余 F_SETFL|后续两个真实 UDP 包/长度/source、无 native fault、ack/join/destroy；两次预算边界有不同 marker；真实 socketpair 两端 CLOEXEC/NONBLOCK。见 `network-kernel`、分区记录 `ProcNet-native.patch`、分区记录 `ProcNet-peer-fd.patch` 及 分区记录 `ProcNet-destroy-eintr.patch`。|
|网络 endpoint 索引/准备分配|在索引追加前和端点已 pin 的 staging 边界各拒绝→原 Error；接着能建同容量端点并完成真实收发|索引先于 socket/admission；无 request 可归还的假 pin 不能留住 `close()`。中间非尾端点释放后，随后关闭被移位的端点，三条真实 TCP 监听在持有时各须 EADDRINUSE、退休后由新引擎重绑成功。|
|网络已提交结果分配 N4|结果包装失败时原请求获同一 OOM；后继发送成功，真实接收 `a`,`b` 均到且 source 符合|`ol_test_net_completed_destroys` 仅在正常非空引擎通过引用/端点/在途检查并实际释放通道与引擎之后增加；同一进程同轮两次 shutdown 前后差必须恰 1。`net-hint-read-error` 强制日志 `storage-fault ... destroy=1 replay=same`。|
|DNS 失败包装 R1|真实 worker 处理 `a..b`，lookup 次数 +1；失败包装拒绝时原 lookup、重复 shutdown 同一 OOM|`ol_resolver_test_completed_destroys` 只在真实通道、工作者控制块、mutex 和引擎释放后增长；同轮差恰 1。`resolver-notify-fault` 强制 `storage-fault worker=1 ... destroy=1`。|
|网络早/晚 native 错误包装|早：真实控制端 EPIPE 先于托管读抛另一个 IOException；晚：最终真实 EPIPE 在 dispatcher 排空后出现。包装单独拒绝，两个重叠 shutdown 各收到同一原 Error；不拒绝的成对正对照仍收到同一 Faulted(0)/32|均单验真实 destroy 差 1、未交付 UDP 缓冲仍为 5859、原 receive=Closed；晚路径还核对最终真实 peer EOF 和三 TCP 占用/重绑。`net-hint-read-error` / `net-final-hint`。|
|DNS 已决定成功但硬故障**报告**分配|真实 `127.0.0.1:756` 返回；真实坏 hint 封锁下一次调用为 Closed；随后两次 shutdown 均收到报告分配的同一 Error|同轮实际 resolver destroy 差恰 1。正常报告正对照保留 prior EPIPE/nativeStatus=32。`resolver-notify-fault`。|
|进程、接入及 IPv6 其余已交付|三个等待口取消/超时及对应 ECHILD 不被 WakeToken 清理错盖掉；TCP 的两端为 kernel 对端而非回显入参；原 UDP 占用不是 SO_REUSEADDR 假阳性；已探明支持 IPv6 的宿主 provider 失败不算 LIMIT|Process 的原错误实例、真实收割/退出；tcp 两向地址与传输、UDP 同一无重用 OS socket 前后 bind，IPv6 raw 正对照之后 provider 失败必须报错。补丁/文件详见原文。|

末次递交：分区记录 `ProcNet-shutdown.patch`（两个 provider 无分配封栅、联网关闭从 open 时维护的紧凑表退役）和 分区记录 `ProcNet-shutdown-tests.patch`（同一版本消费）。`scripts/matrix.py:1053–1064,1082–1100` 已设需出现新资格证据串的收集点。此处只确认源码约束，不用修前日志或“重放同一 Error”替代真实销毁记录。没有其它已确证、尚未给修复的本分区源码缺陷。本分区未亲见修后冻结源的 Daily/packaging 通过回执；发布结论由主审依据这些门的实际同版产物作出。
