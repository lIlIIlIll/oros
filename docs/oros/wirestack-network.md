# Wirestack → Oros：连接计划与 DNS 策略切片

本页记录 `NET / CONNECT` 与 `NET / DNS` 两个切片中**已落地**的部分。来源为[固定树](wirestack-intake.md#来源锚点) `d496a242fec98cc3271f8f71b5a79a3aba60feea`；目标为 `src/core/src/net`。Apache-2.0，逐文件来源和改动声明写在目标文件头，不再单独重复。

状态：候选交错、真实 TCP 竞速与显式 DNS 都有运行回执。两条成功 TCP 连接中只移交一个 `TcpConnection`，独立对端观察到输家 EOF。八个 DNS UDP/TCP 场景包含经校验的 TC 回退及其失败路径。系统策略、HTTP 高层装配和其余上游断言不据此签收。

## 已落地能力

| 能力 | 目标文件 | 现在能做什么 |
| --- | --- | --- |
| 稳定交错候选计划 | `src/core/src/net/attempt_plan.cj` | 由**已解析**端点构建 RFC 8305 式候选序列：稳定去重、首端点决定起步族、交替取址、单族耗尽后按原序补齐、显式正上限。计划不解析、不拨号、不起线程。 |
| 错峰拨号与唯一移交 | `src/core/src/net/racing_connector.cj` | `connectRacing` 在调用方作用域和一个 TCP 阶段期限内运行。没有在途候选时立即尝试下一项；迟到成功由协调方 abort 并等退役；返回候选顺序的处置和原错误。 |
| DNS 名字与 hosts 策略 | `src/core/src/net/dns_policy.cj` | 有界 `resolv.conf`、search/ndots、不可变代际和 hosts 快照。`lookup` 与 `HostsFileResolver` 不做 DNS 传输；仅显式 [withDns](api.md#静态-hosts-与显式-dns-组合d-054) 在精确未命中时委托借用的客户端。 |
| 显式 DNS 客户端 | `src/core/src/net/dns_client.cj` | 注入 `DatagramSocket` 工厂与 `TcpDialer`；UDP 至多 16 包、来源/ID/问题三重校验、TC 后走双字节长度帧、A/AAAA 与 CNAME 链（8 跳、最小 TTL、环与冲突）、按代际与类型隔离的正/负缓存（RFC 2308 SOA 夹取）、每个操作一个 Oros `CancellationSource` 接调用方与 owner 停止、份额到期才 failover。事务 ID 由显式注入的 `DnsTransactionIds` 提供。 |
| Linux 事务 ID 提供者 | `src/platforms/linux/src/net/dns_ids.cj` | 唯一读取 `/dev/urandom` 的位置；两字节读不满即失败，无预测回退。不起线程、不建第二个 I/O 宿主。 |

`connectResolved`、`NetworkBudget`、`network_event*` 与 `resolveEndpoints` 由其他切片负责，本页只在需要说明边界时引用。

## D-041 解析器观察

[资源快照](api.md#按需观察解析器和服务端d-041)由持有接纳状态的实现主动采样。注入的回退解析器仍是独立所有者；DNS 不把回退解析的工作线程归为自己的线程。Linux 以原生引擎锁下发布的单个计数样本为准，不按托管等待者推算。与上游提前返回的后台解析不同，取消后仍等原始结果退役。服务端只报告应用回调边界，不能用处理器完成事件推断传输退役。

## 来源 ⇄ 目标映射

| 上游源（SHA-256） | Oros 目标 | 保留 | 改动 |
| --- | --- | --- | --- |
| `src/internal/connector/package.cj` (`bdbc2d51…d8d579`) | `src/core/src/net/attempt_plan.cj` | 族偏好、交替、族内序、`ordinal`／`familyOrdinal`、非负 `attemptDelay`、空输入与负延迟拒绝 | 端点改为 `IPSocketAddress`（已含族、地址字节、zone、端口），端口不再单独传入；去重改为单次有序扫描；新增 `limit`（`1..MaximumLimit`），输出恒为**完整交错序列的前缀**；候选构造器转为包内可见，计划只能由 `buildAttemptPlan` 产生 |
| `src/internal/connector/attempt_plan_test.cj` (`4bf68ec5…138032`) | `src/core/src/net/attempt_plan_test.cj` | 4 个上游用例 | 断言覆盖完整端点（族、地址、zone、端口）；新增上限、前缀性、单族耗尽、zone 区分与参数错误用例 |
| `src/net/dns_resolver.cj` (`7f905434…8e1eb1`) | `src/core/src/net/dns_policy.cj` | `resolv.conf` 有界读取与 fail-closed、最后一条 `search`／`domain` 生效、`ndots` 夹取、hosts 快照与族过滤、数字 zone 归一 | `DnsNamePolicy` 与 `DnsHostsFile` 分离；组合借用 `DnsClient`，不接管客户端或复制其配置、缓存和传输逻辑。 |
| `src/net/dns_resolver_test.cj` (`cca178e4…accdb9`) | `src/core/src/net/dns_policy_test.cj` | 配置解析、hosts 快照/别名/刷新、zone、边界与 fail-closed 用例 | 不再启动 UDP 服务器；nameserver 保留与分类断言随客户端切片 |
| `src/net/dns_client.cj` (`75f2a3db…88f3e36`) | `src/core/src/net/dns_client.cj` | 有界准入与队列、UDP 16 包/来源/ID/问题校验、TC→TCP 双字节帧、A/AAAA 与 CNAME 规则、RFC 2308 负缓存与 TTL 夹取、总预算不重启 | 事务 ID 显式注入；系统解析回退由调用方注入；缓存键纳入 search 策略代际，返回实际尝试过的 nameserver |
| `src/net/dns_client_test.cj` | `src/core/src/net/dns_client_test.cj`、`tests/consumer/interop/dns_interop.py` | 包括独立 UDP/TCP、重复截断、过短 TCP 长度、关联错误回复与缓存失效 | 原断言按[逐方法账本](wirestack-assertions.tsv)继续核对 |

## 旧断言映射

| 上游用例 | 目标断言 |
| --- | --- |
| `alternatesFamiliesAndPreservesFamilyOrder` | `AttemptPlanTest.alternatesFamiliesAndPreservesFamilyOrder` |
| `firstFamilyControlsPreferenceAndDuplicatesAreRemoved` | `AttemptPlanTest.firstFamilyControlsPreferenceAndDuplicatesAreRemoved` |
| `distinctIpv6ZonesAreNotDeduplicated` | `AttemptPlanTest.distinctIpv6ZonesAreNotDeduplicated` |
| `rejectsEmptyCandidatesAndNegativeDelay` | `AttemptPlanTest.rejectsEmptyCandidatesInvalidLimitAndNegativeDelay` |
| `fromSystemParsesTabsCommentsLastSearchAndClampedNdots` | `DnsNamePolicyTest.resolvConfParsesTabsCommentsLastSearchAndClampedNdots` |
| `hostsSnapshotRetainsOnlyUsableIpv6Zones` | `DnsHostsSnapshotTest.hostsSnapshotRetainsOnlyUsableIpv6Zones` |
| `hostsAliasesFilterFamiliesAndRemainSnapshotted` | `DnsHostsSnapshotTest.hostsAliasesFilterFamiliesAndRemainSnapshotted` |
| `systemFilesFailClosedWhenMissingOversizedOrNonregular` | `DnsNamePolicyTest.missingOversizedAndNonregularConfigurationFallBack` |
| `ipv4LiteralsBypassHostsSearchAndNameservers` | `HostsFileResolverTest.numericHostsBypassTheSnapshotAndStopsAreHonoured` |
| `trailingRootSkipsSearchWhileNdotsSelectsSearchOrAbsoluteFirst` | `DnsNamePolicyTest.trailingRootSkipsSearchWhileNdotsSelectsSearchOrAbsoluteFirst` |

上游未迁移用例不在此表登记；它们仍属于[全能力矩阵](wirestack-matrix.md)中 `2 · NET / CONNECT` 与 `2 · DNS` 的未销账部分。

## 独立可复跑证据入口

只跑本切片，不跑全套、不跑上游 Daily。基线为仓库 HEAD 的 `src/core/`，叠加当前工作树的 `net` 与 `io` 文件，因此不会把他人未完成的 `http` 改动拉进构建：

```bash
repo=<oros-checkout>
sdk=$HOME/cangjie_sdk/main/linux_x64/vanilla/20261126
work=$(mktemp -d "$HOME/.cache/agent-tmp/oros-net-slice.XXXXXX")
mkdir -p "$work/src" "$work/tmp"
(cd "$repo" && git archive HEAD src/core | tar -x -C "$work")
# Only the four files under test are overlaid; a sibling slice mid-edit in the
# same package therefore cannot make this check pass or fail.
for name in attempt_plan.cj attempt_plan_test.cj dns_policy.cj dns_policy_test.cj; do
    cp "$repo/src/core/src/net/$name" "$work/src/core/src/net/$name"
done
# `IOOptions.checkActive` is the shared io entry check consumed above.
cp -a "$repo/src/core/src/io/." "$work/src/core/src/io/"
rm -rf "$work/src/core/target"
export TMPDIR="$work/tmp" TMP="$work/tmp" TEMP="$work/tmp"
export CANGJIE_HOME="$sdk/cangjie"
export PATH="$CANGJIE_HOME/bin:$CANGJIE_HOME/tools/bin:$HOME/.cjpm/bin:$PATH"
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative:$CANGJIE_HOME/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cd "$work/src/core"
# A second `--filter` replaces the first, so each class is one invocation.
for filter in AttemptPlanTest DnsNamePolicyTest DnsHostsSnapshotTest HostsFileResolverTest; do
    cjpm test --timeout-each=30s --no-progress --no-color \
        --target-dir "$work/target" --filter "$filter"
done
```

以上是早期候选／策略切片的局部门槛，不证明 DNS 数据面。当前 `src/net` 的 68 个用例及 8 个真 UDP／TCP 场景已分别复跑；[测试名](../../evidence/wirestack/wirestack-d011-dns-peers/unit-cases.txt)、[对端记录](../../evidence/wirestack/wirestack-d011-dns-peers/dns.txt)、[编译输入](../../evidence/wirestack/wirestack-d011-dns-peers/inputs.sha256)。

`DnsClientQueryTest` 恢复了 `validatedTruncationFallsBackToExactTcpFrame` 和 `tcpResponseCannotRemainTruncated`：作用域内通过 `ProviderEngine` 读写真实帧前缀，断言原请求字节、响应内容或协议错误、对端及释放。实际 Linux socket 另由 `examples/dns_loopback` 和独立 Python peer 核对。一个错误 TC 后仍能接收有效 UDP，且监听端无 TCP 连接；长度小于 DNS 头时仅发送长度，不发送正文，要求客户端立即拒绝。

## 未解决项

1. **竞速装配显式选用。** `HttpCleartextAssembly`、`HttpsAssembly` 与 `Http2TlsConnector` 都接受 `race: Some(TcpRacePolicy(...))`；省略时保留顺序、重复候选和原错误。竞速需要调用方的 Oros 作用域，先去重并交错地址族，再按 `maximumAttempts` 截取；`attemptDelay: Duration.Zero` 允许立即启动。只有赢家进入后续 HTTP／TLS，证书身份与 authority 使用原 DNS 名。[四个独立对端回合](../../evidence/wirestack/wirestack-d011-route-race-peers/race-routes.txt)证明明文 H1、TLS 1.3/H1、TLS 1.3/H2 和赢家证书拒绝；每次两条 native TCP，输家零字节 EOF，未发起新拨号。退役先于移交的保证另由协调器的 join 和受控退役测试验证，不从对端调度顺序推断。
2. **DNS 验收范围。** 一个逻辑调用共用准入和绝对预算，按名称及类型保留正负缓存，NXDOMAIN 不清空无关名；中间 CNAME 失效由真实对端验证。取消已进入的 receive 会归还 socket；调用方能区分缓存、入线前停止及已尝试的服务器。未穷尽平台系统解析、所有搜索/超时/饱和交错，不以 8 个回环场景代表全部上游断言。复跑 `bash scripts/validate_wirestack_protocols.sh <新目录> <已构建TLS制品目录>`。
3. **系统解析策略未合并。** 平台 `getaddrinfo` 仍由 `oros_linux.net.resolver` 独立承担；它不读取 `DnsNamePolicy` 的 search／ndots，也不消费 hosts 快照。二者如何组合（谁先、预算如何收紧、停止如何传递）由 `NetworkBudget`／`resolveEndpoints` 切片决定，本页不预设。
4. **TCP 创建已覆盖，运行期控制未覆盖。** `TcpSocketOptions` 在原连接请求的 socket 创建后、`connect` 前或已 accept 但移交前应用。`TcpListenOptions` 在 bind 前应用 `SO_REUSEADDR`、`SO_REUSEPORT`、`IPV6_V6ONLY` 和缓冲区。IPv4 显式设置 IPv6-only 返回原生 `EOPNOTSUPP`，不会创建监听 socket；无选项的旧入口延续原设置。[FG 的真实内核与移交证据](../../evidence/wirestack/wirestack-d011-tcp-creation-fg/run.txt)覆盖相同端口的两个监听者、内核实值、监听关闭在已认领前后的两种胜序。TCP 建立后查询／更新、IPv6-only 的正向双栈回归、UDP 与 Unix 端点仍不签收。
