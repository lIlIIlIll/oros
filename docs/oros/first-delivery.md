# 限定平台首版交接

接收对象是 **Linux x86_64 GNU（`x86_64-unknown-linux-gnu`）+ Cangjie Daily `1.3.0-alpha.20261126001016`**。纯库可选源码依赖或已验证的纯 combined 库；Linux 文件、流、网络等后端使用显式静态选配。进程后端依赖 glibc 2.34 起提供的 `posix_spawn_file_actions_addclosefrom_np`，不由此承诺任意 glibc 版本可用。musl、其他 SDK、跨版 ABI、native combined、TLS 和 P4 不在本次交付内。见[支持矩阵](../../SUPPORT.md)。

| 接收对象 | SHA-256 |
|---|---|
| `oros-linux-x86_64-daily.tar`（由交接方在 Git 仓库外提供，35,788,800 字节） | `11baa5cad5c9a8aa5ba556701dd38575b5816f246bb8f6a5c99e63b93c110ae5` |
| [三门锚点](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/gates/release-anchor.json) | `0631bb73c10cc17792bbf9418a258ad8e3c18d0ba6e467081d6696c6bc80103a` |
| [公开收据](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/receipt.json) | `4a7bc9a3b1ca389b1d06a8a3821d81ae02264ae3f70ddbc7b13bce6977779828` |
| [逐项裁决](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/attestation.json) | `fa25f44940e73ae5e20e1520eb28fc8b54c9ef03c65727c6ec040ee287287a15` |
| [交接文件总清单](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/DELIVERY-SHA256SUMS)，下文的 `EXPECTED` | `be056b76995011405e1f37d3143e62394044f8d7459198c1946aee788e21160d` |

公开 API 文档和两个 `adopt` 入口的声明注释都属于冻结输入。因此从同一快照重新跑了 Daily 和两轮独立生产打包，未沿用归档 `1d0cd5a8…` 的签收。Daily 覆盖 184 个场景和 95 行矩阵；两轮打包的 95 项制品逐项相同。归档内清单覆盖 216 个载荷文件，另有清单本身。单独复跑的[四对进程性能基线](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/benchmarks/summary.tsv)用于回归对照，不代表消费者的实际负载。

[1,099 行裁决表](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/current.tsv)重放结果：1,079 项通过，20 项沿用原范围不适用，范围内无未关闭项。新[补证索引](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/evidence-index.json)绑定 66 份原件。对比上一归档，95 项生产制品中仅规范 tar 改变；[归档成员差异](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/member-delta.tsv)另含 API 指南、两个声明源文件和内部清单。原始诊断与带路径的 loader 输出不对外分发。

**谁在试用：** 本仓的[发布接收工具](trial.md)从归档安装，分别用纯库与显式 Linux 后端对这次交付的数据做对账。它是实际接收方，不是第三方组织的部署证明。试用反馈和性能测量单列，不反过来充当该归档的资格证据。

## 从分发目录安装

从交接方取得完整分发目录，以及另行传递的 `DELIVERY-SHA256SUMS` 信任摘要。下列命令在 `dist/oros-linux-x86_64-daily-11baa5ca/` 或其完整副本中运行。仓库的同名 `evidence/` 子目录只镜像公开记录，不含 tar；其中的总清单是分发目录的清单，不是证据目录自身的清单。

```bash
# EXPECTED 是从可信交接记录取得的摘要，而不是从待验目录生成的摘要。
printf '%s  DELIVERY-SHA256SUMS\n' "$EXPECTED" | sha256sum --check --strict - &&
sha256sum --check --strict --quiet DELIVERY-SHA256SUMS &&
mkdir oros-install && tar -xf oros-linux-x86_64-daily.tar -C oros-install &&
(cd oros-install && sha256sum --check --strict --quiet SHA256SUMS)
```

`oros-install/README.txt` 给出归档布局，[API 指南](api.md)说明如何选配。仅使用纯库不应配置 Linux provider。把已有 fd 移交给 `LinuxStreamEngine.adopt` 或 `LinuxCombined.adoptStream` 前，应阅读[两个入口共有的所有权契约](api.md#移交已有描述符-adopt-与-adoptstream)；接管不是借用。

## 摘要核验与资格重放的区别

`DELIVERY-SHA256SUMS` 校验由接收方拿到的文件是否一致。重新裁决还需取得**同一轮**三门根、冻结源码和工具、补证原件，以及对照用的历史原始配置。不要用新目录现算的摘要替代受信摘要，也不要把公开摘要校验称为重跑原始场景。参见[资格重放步骤](audit/signoff-replay.md)。

[`qualification-tools.sha256`](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/qualification-tools.sha256) 只列出 `tests/supplemental/` 补证文件的摘要；要核对这些摘要还需对应的源码。根目录的 `scripts/release_runner.py`、`scripts/release_export.py` 等工具另见[公开收据](../../evidence/daily/oros-linux-x86_64-daily-11baa5ca/receipt.json)的 `tools` 字段。这两份清单都不是可单独执行的完整工具包。
