# Oros Agent 实施规则

## 从哪里开始

[十四篇提案](docs/oros/design.md#4-官方边界与交付闭包)定义目标契约；现有 API、包名和构建依赖以源码与 `cjpm.toml` 为准。先读 [PROGRESS.md](PROGRESS.md) 找恢复点，再按 [IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md) 领取前置已满足的工作包。阶段边界见 [ROADMAP.md](ROADMAP.md)，判定口径见 [ACCEPTANCE.md](ACCEPTANCE.md)，已有取舍见 [DECISIONS.md](DECISIONS.md)，已实测的支持范围见 [SUPPORT.md](SUPPORT.md)。

发现源码与提案不一致时，记录受影响的规范义务和证据。现状不是修改契约的依据；需要改变契约时，先提交决策并同步修订规范与验收范围。

## 架构约束

- 保持 [包职责与依赖](docs/oros/packages.md) 中的单向关系。生产包不依赖 `oros.testing`，运行时主包不反向依赖派生宏；资源包可显式选择 provider，基础包和 I/O 宿主不反向依赖它。当前原型是 `oros_consumer` 消费静态库；纯基础包 `oros` 承载 `oros.bytes`、`oros.time`、`oros.path`、`oros.text`、`oros.concurrent`，`oros.io` 与 `oros_linux` 都依赖它，`oros_linux` 另依赖 `oros.io`。这不是最终发布布局。
- 标准类型和公开 std 契约优先。跨包只走公开接入面，不用兄弟包 `internal`、私有 Runtime API、自建调度器或平行标准类型。可选集成由调用方选择，不因导入纯库而启动线程或加载 native provider。
- Async 和 Direct 共享语义核心。当前 `LinuxEngine.openExisting` 经 `ProviderEngine` 返回共享文件状态和普通槽的 `FileViews`。参数和上下文校验可同步抛出；普通接纳拒绝由 Async 返回已完成的失败操作，由 Direct 在调用内抛出。记账属于宿主；不得隐式排队或把分配失败伪装成 `Busy`。
- 作用域拥有操作，观察者不接管操作。通过 `spawnScoped` 发起受管文件 I/O；任务正常或异常退出均等它拥有的请求退役，即使操作句柄已丢弃。不能把 `Future.cancel` 或轮询停止标志当作通知协议。
- 分清停止、原请求退役、数据交付、发布、ack 和控制引用归还。读只交付已验证的精确前缀；委托请求的宿主额度和作用域登记在 `authorityRetired` 归还。禁止猜测失败量、提前归还借用、吞掉原异常或用取消确认充当退役证据。
- Native worker 只拥有原生存储与句柄，不持有跨等待的托管地址或调用托管回调。通知只唤醒，队列承担命令与完成事实。控制关闭不依赖普通数据额度；没有真实退出确认，不得报告引擎可销毁。

## 编码与验证惯例

- 四空格缩进；类型和 Cangjie 常量用 `PascalCase`（如 `BeforeClaim`），方法和变量用 `camelCase`，文件名用 `snake_case`。C ABI 符号用 `ol_`，常量用 `OL_`；变更同时更新 `foreign` 声明与 [`ol_native.h`](linux/native/ol_native.h)。
- 共享状态用 `Monitor` 谓词循环，清理放入 `finally`；注销通知时等已进入的回调退出。注入 provider 用 `ProviderBinding`／`ProviderHost`，时钟用 `ClockPort`，缓冲写的 sink 用构造闭包。保留 `IOException.transferred` 与原 `Exception`／`Error`。
- 从 [`scope.cj`](core/src/concurrent/scope.cj)、[`byte_view.cj`](core/src/bytes/byte_view.cj)、[`contracts.cj`](core/src/io/contracts.cj)、[`engine.cj`](core/src/io/engine.cj)、[`buffered_writer.cj`](core/src/io/buffered_writer.cj) 和 [`linux.cj`](linux/src/linux.cj) 定位职责。独立消费测试入口是 [`consumer/src/main.cj`](consumer/src/main.cj)；编译失败夹具留在 `consumer/negative/`，独立原生探针留在 `consumer/native/`。
- 回归优先断言公开结果、准确数量和可区分的事件顺序。并发用 `Latch`、`ManualClock` 或 `LinuxProbe` 固定窗口，不靠 sleep 判断胜负。新增场景接入消费包分派和 [`validate.sh`](validate.sh)；若用于 M1–M36，同时更新 [`matrix.py`](matrix.py) 的映射与对应证据判定。`budget-negative` 必须匹配全部三个预期诊断。

## 实施与交接

1. 开工前声明工作包、范围、前置及规范义务 ID。没有前置证据的条目记为阻塞；不以扩大范围、临时公开 API 或降级为弱语义绕过。
2. 对每项义务定位实现分支、断言和证据入口。修复须有定向回归；先验证改动路径，关闭合规缺口还须跑 [ACCEPTANCE.md](ACCEPTANCE.md) 规定的 Daily 门槛。
3. 完成后更新 [PROGRESS.md](PROGRESS.md) 的状态、证据索引和下一动作。规范取舍变化才追加 [DECISIONS.md](DECISIONS.md)；事实、错漏和未决项不写成设计决策。
4. 不用全绿、行覆盖率、进程退出或一个 SDK 的结果宣布完整合规。原始证据与发布范围必须对应同一源码；禁止夹带本地路径、主机、账号或未审查的日志制品。

## Linux 原型验证入口

在已加载 Cangjie Daily `1.3.0-alpha.20261126001016` 的 Linux x86_64 环境运行；清单里的 `cjc-version = "1.1.3"` 不是这份基线的 SDK。需要 Bash、C17 编译器、`ar`、GNU `timeout` 和 Python 3。各包用兄弟路径依赖，无根工作区。验证脚本构建并链接测试用 `liboros_linux_native.a`，裸 `cjpm build` 不会生成它。

```bash
mkdir -p -m 700 "$HOME/.cache/agent-tmp"
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros.XXXXXX")
bash validate.sh "$work/evidence"
```

脚本要求 `evidence` 尚不存在。已构建时，可用新夹具单跑冒烟；预期输出包含 `PASS smoke`，其他场景的特殊数据见脚本。

```bash
printf '%s' AAAAAAA > "$work/a"
printf '%s' BBBBBBB > "$work/b"
timeout 15s "$work/evidence/target/release/bin/main" smoke "$work/a" "$work/b"
```

验证脚本用 `-Wall -Wextra -Werror` 编译 C；脚本语法可用 `bash -n validate.sh` 检查。查看 `scenarios.tsv`、`matrix.tsv` 和原始日志；`python3 matrix.py "$work/evidence"` 只重算矩阵，不重跑场景。同一轮验证的退出码含义和覆盖边界见 [ACCEPTANCE.md](ACCEPTANCE.md)。
