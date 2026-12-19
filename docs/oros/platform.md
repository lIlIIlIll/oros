# Oros 平台依据与接入资格

> 设计记录（冻结输入）。本文面向库设计者、实现者与评审者，把固定源码事实转为库层接入条件。本页记录的是设计依据；实际 SDK 运行与跨平台结论以 [API 手册](api.md) 和交付证据为准。

入口：[全库设计](design.md)、[包职责与依赖](packages.md)、[共享基础契约](foundations.md)、[Native Engine 资格](native-io.md)。

## 1. 固定源码与证据层级

| 官方仓库 | 固定 SHA |
| --- | --- |
| cangjie_compiler | `5f3e8d623ce145562ee33a7add7e1ccb6c70395b` |
| cangjie_runtime | `9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c` |
| cangjie_stdx | `3f6b60ca0a42250ba56bb6a1a48a38b41978618a` |

下文链接均固定到官方 Cangjie 组织仓库的完整 SHA，不采用本地 feature 分支行号。
相同内容可由 `https://raw.gitcode.com/Cangjie/<repo>/raw/<SHA>/<path>` 取证；固定源码不等于已发布 SDK 的能力承诺。

| 层级 | 本页能说明什么 | 仍需确认什么 |
| --- | --- | --- |
| 源码事实 | 该快照中的公开入口、信息边界、标准类型身份与调度分支 | 不推导全部发布版已有相同实现 |
| 设计选择 | Oros 采用公开 std 组合、自有取消源、精确 native 后端及完成式中转 | 本页不逐项规定其实现范围；已交付入口见 [API 手册](api.md) |
| SDK／平台验证 | 发布前确认必要公开入口、目标平台、FFI ABI、回调寿命与调度条件 | 本轮不承诺最低 SDK 版本，不用本地 feature SDK 代替证明 |

某 SDK 缺少必要入口时，只能标记它尚未满足对应接入前提。不能静默改为复制却继续声称零字节复制，也不能把不精确后端列为合规。

## 2. 源码事实与库层决策

| 证据组 | 固定源码 | 结论及对应决策 |
| --- | --- | --- |
| Intrinsic 与标准类型身份 | [src/Sema/Collector.cpp:308–320](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/Collector.cpp#L308-L320)；[src/AST/Types.cpp:446–594](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/AST/Types.cpp#L446-L594)；[src/CodeGen/Base/CGTypes/CGCustomType.cpp:233–254](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/CodeGen/Base/CGTypes/CGCustomType.cpp#L233-L254)；[src/CodeGen/Utils/CGUtils.h:413–428](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/CodeGen/Utils/CGUtils.h#L413-L428) | Intrinsic 有包白名单，core／WeakRef／Future／同步类型的语义与代码生成依赖标准身份，不能靠改包名替换。GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME、IS_SUBTYPE_TYPES_FUNC_NAME 两个 headless 函数名例外不是普通扩展机制。 |
| 上下文、quote 与 mock | [src/Sema/TypeCheckClassLike.cpp:78–103](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckClassLike.cpp#L78-L103)；[src/Sema/TypeCheckExpr/QuoteExpr.cpp:15–27](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckExpr/QuoteExpr.cpp#L15-L27)；[src/Sema/Test/MockManager.cpp:349–366](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/Test/MockManager.cpp#L349-L366) | ThreadContext 继承受白名单限制；quote 依赖 std.ast；编译器 mock 有专门识别。Oros 仍可用普通包装、语法工具、fake 与断言，不把这些限制写成“社区不能做宏或 mock”。 |
| 扩展与包可见性 | [src/AST/Node.cpp:1240–1258](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/AST/Node.cpp#L1240-L1258)；[src/Sema/TypeCheckExtend.cpp:539–592](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckExtend.cpp#L539-L592)；[include/cangjie/Modules/ModulesUtils.h:71–77](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/include/cangjie/Modules/ModulesUtils.h#L71-L77) | 外部直接扩展不导出，接口扩展受孤儿规则约束，internal 不跨兄弟包。包布局采用自由函数、自有包装类型与明确公共提供者契约；接口扩展须核对类型、接口及其全部继承接口归属。 |
| 标准协议与普通宏 | [src/Sema/TypeCheckExpr/LoopExprs.cpp:17–36](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckExpr/LoopExprs.cpp#L17-L36)；[src/Sema/TypeCheckExpr/TryExpr.cpp:20–38](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckExpr/TryExpr.cpp#L20-L38)；[src/Sema/TypeCheckExpr/ThrowExpr.cpp:24–37](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/TypeCheckExpr/ThrowExpr.cpp#L24-L37)；[src/Macro/MacroCallResolve.cpp:43–65](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Macro/MacroCallResolve.cpp#L43-L65)；[src/Macro/MacroExpansion.cpp:37–52](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Macro/MacroExpansion.cpp#L37-L52) | for、资源管理和 throw 依赖标准 Iterable／Resource／Exception 或 Error 身份。普通宏包可以加载，宏定义与消费自身宏分包。异步 Resource 不能冒充同步 Resource.close，异步收尾须按 I/O 契约等待。 |
| FFI 注解 | [src/Sema/FFI/CFFICheck.cpp:74–88](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Sema/FFI/CFFICheck.cpp#L74-L88)；[src/Parse/ParseAnnotations.cpp:164–176](https://gitcode.com/Cangjie/cangjie_compiler/blob/5f3e8d623ce145562ee33a7add7e1ccb6c70395b/src/Parse/ParseAnnotations.cpp#L164-L176) | FastNative 并非包名专属，但受顶层 foreign 等声明条件限制，不是所有 FFI 的必选项。ConstSafe 的内建含义限于 std。 |
| 反射 | [stdlib/libs/std/reflect/intrinsic_cjnative.cj:13–97](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/reflect/intrinsic_cjnative.cj#L13-L97) | 类型信息获取与查询接入 intrinsic。可基于公开反射做对象映射与诊断，不自行解释反射元数据 ABI。 |
| 取消、等待与任务组合 | [stdlib/libs/std/core/future.cj:132–149](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/core/future.cj#L132-L149)；[stdlib/libs/std/core/thread.cj:333–345](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/core/thread.cj#L333-L345)；[stdlib/libs/std/sync/mutex_cjnative.cj:65–143](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/sync/mutex_cjnative.cj#L65-L143)；[runtime/src/CJThread/src/runtime/schedule/src/cjthread.cpp:1259–1315](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/runtime/src/CJThread/src/runtime/schedule/src/cjthread.cpp#L1259-L1315)；[stdlib/libs/std/concurrent/thread_group.cj:9–154](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/concurrent/thread_group.cj#L9-L154) | Future.cancel 仅经 setCancellationRequest 原子置位。公开 Mutex／Condition、原子量和 spawn 可组合库层等待与作用域；Condition 普通 CJThread 路径进入调度器，foreign／exclusive 另走路径。ThreadGroup 展示任务组合，不自动提供 Oros 的 I/O 登记、无丢通知与退役。 |
| 标准写的精度边界 | [stdlib/libs/std/io/stream.cj:44–58](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/io/stream.cj#L44-L58)；[stdlib/libs/std/fs/native/file_system_unix.c:775–792](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/fs/native/file_system_unix.c#L775-L792)；[stdlib/libs/std/fs/file.cj:755–763](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/fs/file.cj#L755-L763)；[stdlib/libs/std/net/socket_ffi_cjnative_impl.cj:369–429](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/net/socket_ffi_cjnative_impl.cj#L369-L429) | 公开 write 返回 Unit；文件 native 循环仅返回 Bool，异常不带失败前累计量，TCP 写也丢失这一边界的信息。泛型包装层不能还原精确失败进度；read 返回计数也不能单独证明任意 InputStream 的异常路径合规。 |
| 数组指针与字符串共享 | [stdlib/doc/libs/std/core/core_package_api/core_package_funcs.md:3–14](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/doc/libs/std/core/core_package_api/core_package_funcs.md#L3-L14)；[stdlib/libs/std/core/string.cj:400–405](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/core/string.cj#L400-L405)；[stdlib/libs/std/core/string.cj:640–643](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/core/string.cj#L640-L643) | acquire/release 之间受简单 foreign 调用等限制，不是长期异步 pin。公开 unsafe rawData 返回共享数组描述符，toArray 分配复制；Oros 可在库内封装 rawData，只提供只读 ByteView，不访问私有字段或要求新增 std API。 |
| 事件回调入口 | [runtime/src/Cangjie.h:541–567](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/runtime/src/Cangjie.h#L541-L567)；[runtime/src/CangjieRuntimeApi.cpp:628–636](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/runtime/src/CangjieRuntimeApi.cpp#L628-L636) | NetPollNotifyAdd／Del 声明存在且要求 C 回调，定义的平台条件比头文件窄。声明本身没有建立跨平台、跨版本或注销后的回调退役保证，不选作已经合规的默认后端。 |
| std.net 通知通道 | [stdlib/libs/std/net/tcp.cj:304–436](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/net/tcp.cj#L304-L436)；[stdlib/libs/std/net/socket_ffi_cjnative_impl.cj:431–485](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/net/socket_ffi_cjnative_impl.cj#L431-L485) | 该快照的 `TcpSocket` 提供公开构造、`connect(timeout!)`、`read`、`readTimeout`／`writeTimeout` 与 `close`；非阻塞读落到调度等待。因此 [Native Engine](native-io.md)的通知通道可由 native 监听端与 std.net 托管客户端连接，不必提取 std socket 原生句柄；这不是目标 SDK 的运行时验证，也不使标准写成为精确 Writer。 |
| 派生宏与 effect | [stdlib/libs/std/deriving/Derive.cj:8–42](https://gitcode.com/Cangjie/cangjie_runtime/blob/9c83cf0d3c5351816fdddde9eaccd7c3d952bd4c/stdlib/libs/std/deriving/Derive.cj#L8-L42)；[README.md:103–104](https://gitcode.com/Cangjie/cangjie_stdx/blob/3f6b60ca0a42250ba56bb6a1a48a38b41978618a/README.md#L103-L104)；[doc/libs_stdx_en/effect/effect_package_overview.md:145–148](https://gitcode.com/Cangjie/cangjie_stdx/blob/3f6b60ca0a42250ba56bb6a1a48a38b41978618a/doc/libs_stdx_en/effect/effect_package_overview.md#L145-L148) | 普通派生宏与 effect 编译器机制分开。后者要求支持该机制的编译器及 --experimental／--enable-eh，不属于默认纯库能力。 |
| 可选 native provider | [src/stdx/crypto/digest/native.cj:17–29](https://gitcode.com/Cangjie/cangjie_stdx/blob/3f6b60ca0a42250ba56bb6a1a48a38b41978618a/src/stdx/crypto/digest/native.cj#L17-L29)；[src/stdx/crypto/crypto/secure_random.cj:29–42](https://gitcode.com/Cangjie/cangjie_stdx/blob/3f6b60ca0a42250ba56bb6a1a48a38b41978618a/src/stdx/crypto/crypto/secure_random.cj#L29-L42)；[src/stdx/compress/zlib/native/zlib.c:13–77](https://gitcode.com/Cangjie/cangjie_stdx/blob/3f6b60ca0a42250ba56bb6a1a48a38b41978618a/src/stdx/compress/zlib/native/zlib.c#L13-L77) | OpenSSL／zlib 的自有 FFI 路线可用于可选 provider。它们不证明未验证的平台或 ABI 兼容性，不复制不透明结构大小或把 ABI 常量视作通用常量。 |

## 3. 四类接入资格

| 资格 | 适用包／能力 | 具体限制与接纳条件 |
| --- | --- | --- |
| 公开 std 复用 | 全部普通包；String／Array、Iterable、Resource、异常根、基础数学、BigInt／Decimal、公开反射、std.ast、测试 runner／编译器 mock | 只用公开契约。具体 std 输入实现另审异常进度；标准写不因有 write 方法而获得精确 Writer 资格 |
| 纯库组合 | bytes／time／path／text、concurrent、collection／iter／algorithm、解析与配置策略、testing | Mutex／Condition、原子量、spawn 可组织状态与等待；Oros 自建通知和作用域协议，不继承 ThreadContext、不调用私有 CJThreadPark、不自行实现 GC 或元数据 ABI |
| 自有 native provider | fs／net／process／os，以及 crypto／tls／compress／regex／db 的可选后端 | 审核系统调用逐次实际量、原请求与回调退役、借用／拥有、native 存储、FFI ABI、目标平台和许可；事件接入也须实证满足注销与退役，不能仅凭头文件 |
| 工具链专属／需额外 feature | 标准 intrinsic 身份、内部调度器、quote 的标准 AST、编译器 mock、stdx.effect | 复用官方机制，不在社区包平行替换；effect 不列为默认能力。普通宏、fake 与公开反射包装仍可独立提供 |

这些类别按能力审查，不按 std／stdx 目录一一替换。跨包登记／完成钩子只能经[公共扩展面](provider.md)接入，
不能调用兄弟包 internal；该扩展面已实现，新的接入方仍须按契约逐项取证。

### 3.1 Native Engine 资格

[可选 Native Engine](native-io.md)属于“自有 native provider”：它只承担 OS 等待、完成通知与原请求退役，
不替换编译器、Runtime、调度器或 GC，因此不获得任何工具链专属能力。

| 证据项 | 固定事实 | 接纳条件 |
| --- | --- | --- |
| 参考版本 | libuv v1.53.0（[发布目录](https://dist.libuv.org/dist/)、[v1.53.0 源码](https://github.com/libuv/libuv/tree/v1.53.0)） | 版本号本身不是平台证据；每个平台须另行验证读取消与消费、写失败计数、句柄退役和线程退出 |
| 写进度 | 该版本 Unix stream 与 Windows TCP／pipe 在回调前累计实际量，公开 accessor `uv_write_nwritten` 仅在写回调内有效 | 只在回调内取值；旧版缺少 accessor 时如实报告“无法取得进度”，不读私有结构，也不用队列长度差值推算 |
| 唤醒 | `uv_async_send` 会合并唤醒 | 完成与命令队列是真实状态，唤醒次数不参与计数 |
| 退役 | `uv_close()` 的调用返回（返回类型为 `void`）与 `uv_stop` 都不证明回调、请求与线程已退役；`uv_cancel` 成功后仍等原 callback | 收尾须自建 quiescent 屏障与线程退出确认，不能以调用返回、返回值或 `isRunning` 判定完成 |
| 文件聚合写 | 该版本 Unix `uv__fs_write_all` 与 Windows `fs__write` 在累计量大于零时可返回短成功 | 文件数据路径逐次保留实际结果，不把聚合结果当成完整错误证据 |
| 池 | libuv 自有工作池跨 loop 共享且默认容量很小 | 私有有界 worker 与全局池分别说明，不把全局池当作可独占销毁的隔离后端 |

上述条目是设计选择与源码事实的交叉核对，不是运行验证；Linux 为首个验证配置，其他平台按能力独立接纳。
公共 std.net 只作为控制通知通道使用，这不改变[第 4 节](#4-精确-io-的适配判定)的结论：
标准写仍不能包装成精确 Writer，std 连接的可等待性也不证明任意宿主上下文合规。

## 4. 精确 I/O 的适配判定

[同步 Writer](../oros-io/interfaces.md#32-writerwritesource-byteview-int64)和
[Async／Direct Writer](../oros-io/async/interfaces.md#34-writerwrite-与-bytewriterwritebyte)都要求失败时报告本次已经接受的精确前缀。
标准 OutputStream.write、标准文件与 TCP 写的泛型包装器不列为合规 Writer／AsyncWriter／DirectWriter，不用新增“弱 Writer”补洞。
仍可按原 std 契约使用这些入口，但不赋予它们 Oros 的更强保证。

**拒绝轨迹。** 请求写 abcde，native 第一次写出 abc，实际量为 3；第二次失败，公开包装层只收到异常。
外层既不能填 transferred=0，也不能填请求长度 5 或猜测 3。上述 3 是后端轨迹的已知事实，不是该包装层可观察的数据。
重新查询文件长度或共享游标无法区分本次进度与并发变更，对 TCP 也没有通用对应手段；重试可能重复前缀，flush 不会恢复已丢失计数。

原生 fs／net 后端或提供等价失败进度的其他入口可以接入：逐次累计系统调用实际量，保留原请求最终结算，不在取消锁存时冻结计数。
输入适配器也按具体实现审查，确认异常前实际消费量与交付前缀；仅凭 read 返回 Int64 不能批准任意第三方 InputStream。
IOErrorKind、IOException 与 CopyException 继续以[同步错误规范](../oros-io/interfaces.md#4-错误模型)为唯一来源。

## 5. 标准类型与句柄互操作

| 输入／资源 | 互操作规则 | 所有权与资格边界 |
| --- | --- | --- |
| `Array<Byte>` → ByteView | O(1) 共享数组与区间，源数组别名改写仍可见；toArray 才生成独立快照，copyTo 重叠按 memmove | 不冻结、不转移数组所有权，视图只暴露只读入口；完整契约见 [ByteView](foundations.md#2-byteview) |
| String → ByteView | 库内封装公开 unsafe rawData，保留共享描述符，不经 toArray、不复制 UTF-8 字节，不暴露可写数组 | 不访问私有字段，不要求调用方 unsafe 或新增 std API；保活不等于长期 native pin，目标 SDK 必须有该公开入口 |
| 具体 std 输入实现 | 逐项证明成功计数、异常前消费与目的有效前缀 | 未证明时不能宣称 Reader／AsyncReader／DirectReader 合规；不得将未知量填 0 |
| std OutputStream／File／TCP 写 | 可继续按 std 原契约使用 | 泛型包装器缺少失败累计量，不能承诺 Oros 精确 Writer 语义 |
| native 句柄 | 明确借用或拥有，给出重复外观、关闭与在途请求的协调责任 | 借用不自动转移关闭权；所有权转移必须显式约定。本轮不新增打开或句柄构造函数签名 |

## 6. 仓颉等待与稳定内存边界

宿主取消指 Oros concurrent 作用域，或显式接入且满足通知／登记契约的外部宿主停止事件。
任意标准 Future.cancel 只是请求标志，不能推导会立即通知 Oros 等待者。显式桥接必须有真实的通知路径，不能用轮询标志冒充无丢通知。

公开 Condition 的普通 CJThread 路径可作为 Direct 协作等待基础；foreign／exclusive 不据此获得批准。
绑定仅接纳自身建立或已验证的可挂起上下文，不假定能用公开 API 读取全部私有调度状态。
缺少合规上下文时，在 I/O 前抛 IllegalStateException；await 是规范动作，仓颉可用普通方法与协作等待表达，不要求新的 async/await 语法。

即时非阻塞 foreign 调用可在许可范围内短期 acquire/release，指针不跨挂起或下一轮登记。
跨等待的完成式请求使用拥有所有权的 native buffer，不设计长期托管数组 pin；写在提交前中转，读在原请求退役、最终前缀 k 确定后才交付该 k 字节。
取消确认、Future 标志、NetPollNotifyDel 返回都不能单独证明原请求或通知已退役。
完整发布、复制和释放顺序以[异步内存契约](../oros-io/async/interfaces.md#53-借用与保活)为准；无法验证退役的后端不获得合规声明。

### 6.1 受管工具与单文件发布的后端准入

D-044、D-045 只通过显式选配模块提供 `FileSnapshotSource`、`AtomicFilePublisher` 和 `ToolRunner`。Linux 同步元数据事务只允许在已持有目录内复制描述符、核对路径和对象身份、独占创建、同目录改名和清理；不得用快速原生调用执行这些可能等待 VFS 的操作。数据走原文件 worker。进程控制只作用于本次显式创建的进程组，回收权失效即禁止信号。

其他平台尚未签收，沿用应用现有实现：

- macOS 在真实 Apple Silicon 上验证 Darwin `posix_spawn`、进程组、唯一回收、目录相对打开、排他暂存及 `renameatx_np(RENAME_EXCL)`。缺少可靠的禁止覆盖操作就不提供 `CreateOnly`。重放 PTY 输入、窗口变化和退出恢复。
- Windows 独立验证宽字符路径、卷与重解析点、独占创建、同卷替换及禁止覆盖；验证 `CreateProcessW` 参数引用、环境块、句柄继承清单、Job Object 先归属后执行、管道退役和原进程句柄退出。不用 POSIX 路径或模拟 TERM；终止策略不等价时另行评审。

两平台都须先验证默认链接隔离、启用与缺失 provider、退出回收，以及下游原生 CI 的 PTY／ConPTY 场景，再选择应用入口。

## 7. 可向官方争取的支持

这些支持可扩大互操作或优化范围，不是替换工具链的前提。

| 期望支持 | 需要它的具体 API／能力 | 没有该支持时的路线 |
| --- | --- | --- |
| 失败也可观察精确进度的低层入口 | Writer.write、AsyncWriter／DirectWriter 与 CopyException 的精确计数 | 使用逐次累计实际量的自有 fs／net 后端，不包装信息已丢失的标准写 |
| 可注册取消通知 | 任意标准 Future 与 Oros CancellationToken／作用域的显式桥接 | 使用 Oros CancellationSource，外部停止只接纳已验证通知路径 |
| 长期缓冲区寿命机制 | 完成式 I/O 的可选零复制优化 | 使用 native 中转，退役后复制读前缀，不声称跨等待数组 pin |
| 事件回调与注销退役契约 | native 就绪后端的登记、唤醒与安全回收 | 使用经过验证的其他事件接入；适用时使用精确且隔离有界的阻塞后端，不降低 Direct 等待或精度要求 |
