# 文件 M25 / PR27：记录缺席时不能结算

范围：Linux 文件 provider；`docs/oros/provider.md` PR27 与 `docs/oros/native-io.md` M25。假设 `invoke` 逃逸时普通原请求已委托。停止通知、对端关闭、另一绑定的一条完成记录均不是该请求的退役记录。

| 可证伪条件 | 实际观察入口 |
|---|---|
| 原记录已取但未放行：目的区、operation、scope、shutdown 不得提前交付；放行后只能有一次原 ack、封存与权威退还，最终归还额度 | `daily/escaped-invoke.log`：`record-taken native-ack=0`；随后 key=1 的 ack、publish、同步 `authority-returned`；`trusted-record completion=closed:0 scope-return=7 shutdown=returned host-credits=0 host-bytes=0`。`authority-retired` 是调用返回后的输出，只计次数，不用于和观察者排序。 |
| 原记录未重放：同一 dispatcher 必须仍能关闭另一个绑定，但不得借它释放原请求 | `daily/escaped-invoke-withheld.log`：`original record withheld`、`peer-closed=true`、`host-credits=1 host-bytes=2048`、`remained-pending-after-ready`、进程由外部 watchdog 以 124 结束。`consumer/src/evidence_matrix.cj:33–48` 重复核对未改的目的字节、scope、真实 native 账本、未 join、未停止与宿主额度。`scripts/matrix.py:683–712` 对原 key 的 ack/copy/publish/retirement 及提前释放另作负断言。 |

**任意时长的结论来自转移条件，不来自 watchdog 时长。** `ProviderEngine.faultDispatch` 只置故障、停接纳、请求停止和启动 shutdown，不产生 `Completion`。`LinuxEngine.drain` 没有记录即返回；非本代只 ack 该记录，不进入 `returnRecord`；只有匹配的记录才读取计数、复制、封存。`Pending.publish` 在 `host.publish` 后实际释放原生引用，再调用 `authorityRetired`。`ProviderEngine.publish` 对 delegated 请求只写 `sealed`；`authorityRetired` 缺封存或重复到达均拒绝，只有成功分支释放槽/额度、交付结果并注销 scope。终结 worker 在资源不 idle 时不能发出 close；`shutdown` 在 bindings/worker 未清空时不能置 `stopped`。停止位、超时和另一个绑定的记录均不能满足缺失前置。因此只要原记录持续缺席，公开完成或可销毁就不可达；这不承诺失联请求最终进展。

原生侧也独立阻止提前退出：`linux/native/ol_native.c:2002–2004` 取走记录时从 done 转入 unacked，仍计 outstanding。匹配的 ack 才归还 buffer、扣 outstanding 和 unacked；未预先置 `free_on_ack` 时，请求块仍由调用方持有，须等其调用 `ol_request_free`。仅在已经请求延后释放时，由 ack 一并销毁请求块（`:2345–2382`）。reaper 在 `ol_file_records_retired` 的各项都归零前不进入 quiescent（`:1648–1662`）；成功 join 后仍要等 exit ack 才进入 destroyable，否则 `ol_engine_free` 返回 `EBUSY`（`:1677–1683,2458–2469`）。原始记录 ack、请求对象释放、宿主权威归还和引擎可销毁是不同的事实。
