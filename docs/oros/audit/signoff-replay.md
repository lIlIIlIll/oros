# 指定平台发布裁决的独立复核

先区分三个对象：分发 tar 是消费者安装的字节；三门根是构建者的原始输入、运行记录与收据；逐项裁决使用同一 tar、三门及另行实测的补证。公开的 PASS 投影不能代替后两者。应从独立交接记录取得归档、收据和裁决摘要；从待验目录自己计算一份摘要不能建立信任。

## 生成自己的候选

在 Linux x86_64、Cangjie Daily `1.3.0-alpha.20261126001016` 已加载的环境中，从仓库根运行。`$work` 必须是磁盘上私有的新目录；两个脚本都拒绝覆盖。

```bash
umask 077
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-release.XXXXXXXX")
mkdir "$work/tmp"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
python3 -B scripts/release_runner.py --work "$work/gates"
python3 -B scripts/release_export.py --anchor "$work/gates/release-anchor.json" \
  "$work/gates/daily" "$work/gates/packaging-a" \
  "$work/gates/packaging-b" --output "$work/oros-linux-x86_64-daily.tar"
```

这会生成自己的候选，不能替代重放已签候选。自建结果须按本次运行的源清单和收据重新判断。两次打包均须实际构建，不能复制 A 冒作 B。

## 补证入口

以下入口以通过相同来源验证的输入运行。传给工具的 ELF 摘要取自签收过的门清单，不是运行前对任意二进制的自我声明。

| 需要区分的事实 | 入口及原始输入 |
|---|---|
| 单次完成存储，M11 的实际等待/唤醒；嵌套子任务实际 drain | `file-observers.sh` + `file-observer-controls.py`（Daily ELF）；`scope-drain.sh` + `scope-drain-replay.py`（Packaging-A testing ELF）。脚本在 `supplemental/`，只读观测当前进程；不向生产库添加符号。 |
| 错误绑定、代际、准备和 `Future` 等文件边界 | `supplemental/file-extra.sh DAILY NEW_DIR`。先按清单检查 source 和 overlay，仅在新的资格副本编译观测点；不可将其 patch 应用到生产树。 |
| 进程启动/回收、预退出、流不预取 | `supplemental/stream-proc.sh GATES ARCHIVE`，核对实际发布程序和两个打包 ELF；输出实际补证目录。 |
| Resolver 并发关闭 | `supplemental/resolver-overlap.sh DAILY NEW_DIR VERIFIED_DAILY_RECEIPT_SHA`，同时核对源码、函数机器码及真实退出；顺序重放不算重叠。 |
| 文件关闭错误、重复终结与同号 FD 复用 | `bash supplemental/fd-reuse.sh DAILY SDK_ROOT NEW_DIR` 验证固定的 Daily ELF；查看 `p1-close-eio.log`、`m33.log`、`shutdown-final.log` 和 `double-close.log`。最后一个必须出现原消费者 `PASS` 但 FD 见证 `FAIL`。 |
| 托管 async、fs、空入口；同步对象、分配；已运行回调的注销 | `supplemental/{managed-async,managed-sync,cancel-quiet}/run.sh GATES VERIFIED_ANCHOR_SHA NEW_DIR`，每个工具使用不同的新目录。保留正例、负编译、负控及同一执行内的顺序。 |
| 缺少可选提供方 | 用 `supplemental/bytes-absent.py` 的 `--archive --archive-sha256 --sdk-home --out` 运行，另用新目录加 `--direct-cjc`。分别保留白名单、工具与实际程序输出。 |
| 迁移与性能 | `supplemental/relocated.sh ARCHIVE VERIFIED_TAR_SHA NEW_DIR`；`supplemental/bench_replay.py --repo <repo> --archive <tar> --archive-sha256 <pin> --out <new>`。保留原始 loader 结果；性能基线是四对独立进程，不是挑选单轮作比较。 |

`fd-reuse.sh` 的 ELF 信任起点是 [`fd-reuse-trusted.sha256`](../../../supplemental/fd-reuse-trusted.sha256) 中独立复核的门锚与 ELF 摘要，不是待验目录自报的 `daily-pass.sha256`。后者只作交叉核对。未知构建须先取得可信门收据并审查后加入，不能仅因为能提取到两个观察位置就授予资格。

## 重放现有裁决

首轮六张表属于裁决基线，不是发布 tar 的载荷。首轮独立复核的原始输出 SHA-256 为 `f702b3eac89f5d60f9d10c0b5032bdd299845cb5b68ece94cb39b7ef98cb9832`。V2 驱动在读入原表后、接受其中任何 ID 或 `n/a` 之前，逐一比对从这份旧输出固定的六个 SHA-256。即使文件名、行数、ID 集或各种结论的计数没有变化，调换任何一行仍拒绝签发。旧制品收据和随后生成的裁决摘要均不能代替这一步。

准备独立可信的原候选和新候选配置。每份配置有 `public`（归档和公开收据目录）、`run`（保留三门）、`tools`（可信 verifier 和 exporter）、`checkout`（对应源码）、`receipt_sha256`。新候选另需 `extra_root`、`extra_index`、`extra_index_sha256`，指向实际生成并独立保全的补证。配置文件中的相对路径以它的所在目录为准。保留收据要求的各项原始文件；没有 loader 原始见证、只剩公开投影时，不能重放对应条款。

Git 中的 `evidence/` 只收录公开收据、判定表和清单，不是三门运行目录。V2 `evidence-index.json` 的 66 个路径（包括 `supplemental/fd-reuse/` 下四份原始日志）均相对于受托保留的 `extra_root`，不是相对于仓库。仅凭 Git 检出不能复放该次裁决。四份日志可公开的[逐行 FD 观察](fd-reuse-observations.tsv)附原文件摘要、行号及负控结果，便于离线审阅；它不是原始日志，也不能替代摘要校验。取得原始输入后才可重放；另行运行夹具只能生成新的见证。

运行裁决包内的 `replay.sh`，传入 `--checker supplemental/signoff_check.py`、`--checker-sha256`、两份 `--original-config` / `--candidate-config` 及相应的 `--original-receipt-sha256` / `--candidate-receipt-sha256`、`--attestation-sha256`。驱动重新验证两个 release 身份、全部 ID 及 P1 的真实独立前置，随后逐字节比对结果。`0` 表示此范围的证据重放成功；`3` 表示仍有适用义务未关；身份或文件错误不能按跳过处理。即使重放成功，也不给其他平台、资源种类、未选配 provider 或外部发布操作授予资格。

按归档摘要选择驱动。[限定平台首版交接](../first-delivery.md)列出当前包、证据和重放入口。归档 `1d0cd5a8…` 使用自己的 [V2 `replay.sh`](../../../evidence/daily/oros-evidence-1d0cd5a8-v2/replay.sh) 和[信任摘要](../release-signoff.md#发布决定)；更早的签收仍用其目录自带驱动和原 62 项索引，不混用不同归档的证据。
