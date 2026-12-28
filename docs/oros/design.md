# Oros 社区库设计与建设顺序

> 设计记录（冻结输入）。本文面向库设计者、实现者与评审者。包名、依赖和阶段出口是设计选择；已交付的公开入口、选配边界与限定平台资格以 [API 手册](api.md) 为准，本页不复述现行构建事实。

## 1. 定位与阅读入口

Oros 在官方仓颉语言、运行时和公开 std API 上提供可组合的社区库。需要原生能力时使用可选自有 C FFI provider，不要求替换编译器或 Runtime。
本轮只确定全库边界与接入条件；代码包、cjpm 布局与最低 SDK 承诺以实际交付为准。

| 文档 | 唯一职责 |
| --- | --- |
| [packages.md](packages.md) | 全量包职责、生产依赖、可选集成与包布局规则 |
| [platform.md](platform.md) | 固定源码证据、官方复用边界、适配器资格与后端接入条件 |
| [foundations.md](foundations.md) | 已有共享类型 ByteView、CancellationToken、CancellationSource、MonotonicInstant 的唯一规范 |
| [同步 I/O 设计](../oros-io/design.md) | 同步能力、短传输、缓冲、文本与生命周期 |
| [Async／Direct I/O 设计](../oros-io/async/design.md) | 两个等待前端及共同停止、退役和精确进度语义 |
| [Native I/O Engine](native-io.md) | 可选的 OS 等待后端：命令／完成队列、通知协议、请求退役与退出顺序 |
| [宿主与 Provider 接入](provider.md) | 扩展面契约：接纳、停止登记、完成发布、时钟端口与合规检查表 |

Native Engine 是可选后端，不是官方 Runtime 的替身：它只替换“在 OS 上等待”，不替换调度、GC 或标准 `net`／`fs` 实现。
未启用该 provider 时，既有 I/O 契约与纯内存路径不变。

Provider 接入页规定扩展面的**形状**，不规定业务 API：它服务于实现方，让独立包只依赖公共接口即可满足既有义务。
该扩展面已按 [Provider 规范](provider.md) 与 [API 手册](api.md) 的入口实现并被 Linux 叶子文件、流、进程与网络后端使用；新后端接入仍须逐项满足该契约。

共享类型立即采用固定归属：ByteView 属于 `oros.bytes`；取消令牌与源属于 `oros.concurrent`；MonotonicInstant 属于 `oros.time`。
IOOptions、Operation、IOErrorKind、IOException、CopyException 仍属于 `oros.io`，不保留旧包别名。

## 2. 基础依赖图

箭头表示“调用包 → 直接 Oros 生产依赖包”。图只展示首期八包；没有 Oros 依赖的包仍可使用公开 std API。
全库其余包的依赖、可选集成与宏构建边见[包边界](packages.md)，不在此重复绘制。

```mermaid
flowchart TB
    accTitle: Oros 首期八包生产依赖
    accDescr: 箭头从调用包指向依赖包，bytes、time 和 path 是基础叶节点，testing 依赖生产接口且不被生产包反向依赖。
    bytes["oros.bytes"]
    time["oros.time"]
    path["oros.path"]
    text["oros.text"]
    concurrent["oros.concurrent"]
    io["oros.io"]
    fs["oros.fs"]
    testing["oros.testing"]
    text --> bytes
    concurrent --> time
    io --> bytes
    io --> time
    io --> concurrent
    fs --> path
    fs --> bytes
    fs --> io
    testing --> bytes
    testing --> time
    testing --> concurrent
    testing --> io
```

ByteQueue、MemoryStream、BytesReader 与严格 UTF-8 流包装器继续归 io。
bytes 的可增长／分段缓冲只负责存储，text 只提供纯文本操作；二者都不另造流状态或关闭链。
通用 Promise／任务完成设施归 concurrent 的规划职责，不等同 I/O Operation 的热启动、所有者和退役契约。

## 3. 四阶段落地顺序

### 3.1 P1：基础与精确 I/O 主线

先确定 bytes／time／path，再 concurrent／text，随后 io／testing／fs。testing 随被测契约同步建设，生产包不依赖它。

出口是共同字节与时钟契约、拥有者取消及退役、有界管道、精确文件传输的设计闭环。
后端须说明精确失败进度、取消通知、原请求退役和跨包公共接入，不因标准 File 或 Future 的存在就默认合规。
首期不要求复制全部标准集合，也不以新增编译器设施作为起步前提。

fs 的后端资格由 [Native Engine 协议](native-io.md)给出：可选 `oros.io.native` provider 提供 OS 等待与退役，
fs 显式选择它，io 不反向依赖。后端建设顺序为通知桥／队列与退役 → 有界文件 provider → TCP／OS pipe → process → 其余资源能力；
这条顺序映射既有 P1／P2／P3 阶段，不改变四阶段的定义与出口。
[Provider 接入规范](provider.md)先于任何后端实现定型：接入面未验证前，后端即使能运行也不得宣称合规。

### 3.2 P2：工具开发链与纯库支撑

补齐 binary、text.fmt／text.parse、按工具需求选取的 collection、iter／algorithm 及 env，
用 encoding／serialization／json／cli／process 串起工具链；term 由应用选择启用。

出口组合为“显式参数输入 → 文件字节流 → 有限额 JSON 处理 → 子进程管线 → 有界输出及退出收尾”。
进度、取消和流生命周期沿用 io；格式化不隐式输出，CLI 参数不强制来自进程全局状态。

### 3.3 P3：网络与应用配置链

建设 net／url／http，以及 csv／toml／config／log。UDP 保留报文边界，HTTP body 使用流式 I/O。

出口是可选配置来源合并与网络流处理。调用方显式指定配置优先级；总览不规定固定覆盖顺序。
config 的文件、环境、CLI、JSON／TOML 来源，log 的输出 sink 和 HTTP 的 TLS 均通过显式可选集成启用。

### 3.4 P4：按应用需求启用

按[包表](packages.md#1-生产包职责与阶段)引入 providers、值类型及策略包；不要求所有应用携带所有平台能力。

出口是启用的能力有明确 provider、所有权和平台资格。缺少 provider 时能力明确不可用，
不降级为不安全密码算法、伪随机安全生成或不精确 I/O。数据库驱动与观测导出器独立选择和发布。

## 4. 官方边界与交付闭包

沿用标准 String／Array／Option／Range、Iterable、Resource 与异常根，优先复用基础数学、BigInt／Decimal、公开反射、std.ast 及测试 runner。
不另建 GC／弱引用引擎、内部调度器、反射元数据 ABI 或标准宏 ABI。ORM、完整 Web 框架、GUI、AI 框架留在外围生态。

[平台页](platform.md)把固定源码事实、库层设计选择与仍需 SDK／平台验证的条件分开。
公开同步与 spawn 可以组合 Oros 作用域，标准 Future.cancel 不自动提供可注册通知；标准写包装器也不自动提供精确失败进度。

完整规范的内容集合为十四页：本目录六页、`oros-io/` 四页与 `oros-io/async/` 四页。
Native Engine 与 Provider 接入是其中的可选后端与扩展面设计页，未启用 provider 时它们与既有 I/O 契约分离，不改变同步／异步已达成的公共形状。
完整归档必须包含同一版本的全部十四页，并保持相对目录结构；仅本目录六页只能作为全库规划增量包，
不能据此宣称完整规范已交付。旧异步 tar 与其他历史归档不作为当前规范入口。

跨包接纳、停止登记与注销、完成发布和时钟端口的提案签名见 [Provider 接入规范](provider.md)。
这些签名已随限定平台交付实现；独立外部包接入仍须按该契约逐项核对，目标 SDK 与各后端资格按 [Native Engine 最小验证方案](native-io.md#12-最小验证方案)分别取证。
文中的轨迹是判据与历史观测，不是对当前源码的重新验收。

## 5. Frozen 使用策略

`@Frozen` 是有明确维护成本的性能特性，默认不使用。它允许跨包优化，但不保证内联或泛型单态化。
函数体可能进入消费方制品，其依赖的字段布局和内部入口也要按 ABI 管理。
一旦旧实现进入消费方，仅替换 `liboros.so` 就不能保证修复生效，应用和第三方依赖可能都需要重编。

按函数或属性访问器分类，不按整个类型或包授权。

| 分类 | 典型场景 | 策略 |
| --- | --- | --- |
| F0 | 普通业务逻辑 | 禁止使用 `@Frozen`。 |
| F1 | 简单 getter、稳定数学计算 | 使用原生 `@Frozen`，限实现和依赖都稳定的部分。 |
| F2 | 泛型容器核心热路径 | 有充分的跨包性能证据后，才允许对获益的入口使用 `@Frozen`。 |
| F3 | 复杂状态转换、资源生命周期 | 原则上禁止使用 `@Frozen`，优先将稳定计算与状态提交、资源释放分开。 |
| F4 | 必须支持动态修复的关键逻辑 | 保留普通动态调用，关键实现必须留在动态库中。 |

分类重叠时，F4 优先。F2 的性能证据不能豁免 F3 对状态转换、失败原子性和生命周期的评审。
例如，读取计数的 getter 可归 F1，但会触发资源回收的 getter 按 F3 处理。若回收逻辑必须能通过换库修复，则按 F4 处理。
