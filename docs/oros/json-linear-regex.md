# Y06：正则执行与大文档验证

本次以 `e62db959612c801a270ac43ed342874ee162aae3` 为基线，限 `oros_json_algorithms`。不改变 API 签名、方言、格式注册或预算上限。LR06 改变部分 Schema 模式的执行计费。STS 1.2.1 的归档兼容前置单列：`putOctal` 用 `UInt8` 表示 48–55 的八进制字符；两侧都应用，不能计为 JSON 收益。

## LR02–05：为什么改这些路径

冻结 Doc IR /20（非当前主线生成）在纯库诊断构建中进入对象模式 1,878,822 次，解析 295,195 次引用，进入同样次数的 Pointer 遍历；构造实例路径 1,051,310 次、模式路径 3,840,831 次。只有 21 次正则编译，匹配却有 46,029 次、3,071,579 轮、6,189,187 次闭包入栈调用。未走 evaluated properties/items 收集，不改组合关键字和标注合并。编译图原已脱离调用方，Pointer 按资源上下文返回原节点，不需要再移植旧版深拷贝修复。

- `linear_regex_match.cj`：每次调用独占两组消费状态、位置标记和待处理分支。共四个长度为 S 的 Int64 数组，S ≤ 65,536，载荷至多 2 MiB。空输入也有初始化成本。仅首次访问 Split 才暂存右分支，先走左分支；每位置每状态至多一次。标记初值 −1，代际是从 0 到 EOF 的标量索引，不大于 UTF-8 字节长度，不跨调用递增。只保存前一标量和迭代器返回的当前值。编译期解析模式和 syntaxOnly 不变。
- `lib_json_schema.cj`：长度和 pattern 共享一次取值。字节数仅用作标量数上界；同时决定两个比较才停，允许上下界矛盾，按 min、max、pattern 顺序报错。Pure 节点/紧凑文档读取已有字符串；custom-native 取值仍可能复制一次，不能承诺整个验证零复制。仅有 type 的模式仍检查资源词汇；成功时不构造 type 路径。无 `~`、`/` 的路径段直接复用。
- 单次验证仅保存入口资源中静态本地 Pointer 的成功解析目标，按完整绝对 URI 区分，最多 256 项，每个键至多 4,096 字节。命中仍计引用和后续求值，保留目标所属资源、有效基址和路径。动态引用、嵌套资源及超容量未命中按原路径处理。无跨验证缓存。

## LR06：预算边界

编译阶段按解析器显式 `step`（消费语法、扫描组/类/转义等）、编译节点和添加状态计数，不是每模式字符恰好一步。Schema 编译遍历入口与外部图，共享一次编译预算，相同文本只编译一次。每次验证另建预算，pattern、patternProperties、引用中的正则和启用的 regex 格式检查共享；JSONPath 单次执行则编译与匹配共享。

NFA 路径中，每个输入位置首次展开一个状态收一步（含 epsilon、Split、锚点、边界、Accept 和消费状态）；每尝试一个消费状态另收一步，无论是否匹配。重复访问、取标量、字符类内各项比较和栈操作不单独收费。非 full 每位置含 EOF 注入起点。恰好达到限制可以完成；下一步抛 `work_limit_exceeded`。总体最多 (N+1)S 次展开和 NS 次消费尝试，字符类成本还取决于模式内容。

旧 NFA 在原预算 35,913,728 下拒绝冻结合法图片，失败前缀包含先前关键字；总计 24,297,711 次状态访问和 11,616,018 次消费尝试（含触发拒绝的一步）。最后模式 23 个状态。即便每标量只消耗一个状态并到达一个后继，完整接受 22,369,624 个标量也需要至少 44,739,248 步。因此只优化分配不能解决该契约冲突。

**确定化 v1（仅 Schema）。** 强制编译成功后，若不同模式不超过 64 个，将编译剩余额度均分，按每个模式的 NFA 状态数 S 预留 `S² + 128 × (S + 16)` 个构造单位：闭包首次访问、状态字符判定和子集转移。每个字符类至多检查 8 个正 ASCII 范围，每个转移至多扫描 32 个状态和 16 个子集。预算不足、S 超过 32、出现第 17 个非空子集或遇到不支持的断言、字符类时，不发布部分表，直接使用原 NFA。每表最多 2,048 个 UInt8 转移和 16 个接受标记，编译临时数组不随实例增长。

优化要求入口为不可再次进入的 `^`，所有成功路径仅能经末端 `$` 到达 Accept。闭包只展开 Split 和 Epsilon，`$` 只作为 EOF 接受标记，不允许中途成功。每个表匹配扣启动一步和每个实际尝试的输入字符一步，空串也扣启动；所有消费状态都只接受 ASCII，因此首个非 ASCII 字节可直接判失败。空子集不可恢复。合法图片字段完整匹配需 22,369,625 步，其他字段仍从同一预算扣除。计费变化可能让原先超限的调用返回成功、违规或后续错误；不改变匹配语言。JSONPath、正则格式语法检查不使用该表。

## LR01、LR07–08：复跑

Linux x86_64 GNU，Python 3.11+。先加载指定 Daily `1.3.0-alpha.20261126001016`；STS 1.2.1 在另一棵树独立运行。`A`、`B` 指向仓库外新建的基线和候选源码副本；`RUN` 指向空的磁盘任务目录，`INPUT` 指向只读历史输入。探针副本在 `$RUN/<side>.probe` 下按旧（`core/`、`json_algorithms/`）或新（`src/core/`、`src/json/json_algorithms/`）目录布局绑定依赖后构建，无需改动基线副本，也不要把构建产物写回冻结源。锁定清单见 [inputs.sha256](../../src/json/json_qualification/linear_regex/inputs.sha256)。

```bash
export TMPDIR="$RUN" TMP="$RUN" TEMP="$RUN"
P=src/json/json_qualification/linear_regex
for side in A B; do
    root=${!side}
    python3 -B "$B/$P/differential.py" --probe "$root" "$RUN/$side.probe" || exit 1
    (cd "$RUN/$side.probe/probe" && cjpm build) || exit 1
    cp "$RUN/$side.probe/probe/target/release/bin/main" "$RUN/$side" || exit 1
    if [[ $side == B ]]; then
        python3 -B "$B/$P/boundaries.py" "$INPUT" "$RUN/$side" "$RUN/$side.edges" || exit 1
    fi
    python3 -B "$B/$P/differential.py" "$root" "$RUN/$side.oracle" || exit 1
    (cd "$RUN/$side.oracle/json_algorithms" && cjpm build &&
        cjHeapSize=2GB timeout 90 target/release/bin/main > "$RUN/$side.log") || exit 1
    grep -E '^[RSV] ' "$RUN/$side.log" > "$RUN/$side.compare"
    test "$(grep -c '^R ' "$RUN/$side.compare")" = 1536 || exit 1
    test "$(grep -c '^S ' "$RUN/$side.compare")" = 1536 || exit 1
done
cmp "$RUN/A.compare" "$RUN/B.compare" || exit 1
python3 -B "$B/$P/measure.py" "$INPUT" "$RUN/A" "$RUN/B" "$RUN/check" --check
```

`B` 行依次是字节数、循环数、一次编译 ns、匹配总 ns；首轮预热，后续三轮保留。`--check` 每个真实输入各运行一对，仅验证功能。计时版仅在独立服务器确认空闲、CPU 和 NUMA 绑定后去掉 `--check`，换新输出目录。basic 和 self 各预热 AB 后执行三轮 ABBA。limit 只做功能对照：A 必须为原预算拒绝，B 必须验证成功，不比较两者吞吐。self 必须验证通过且重新序列化摘要为 `495608926866e0377d5afc6a92dff67db9577984a02cd04edaad71eb1f1d1167`。所有原始文件留在仓库外。
