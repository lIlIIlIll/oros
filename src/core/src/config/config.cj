package oros.config

import oros.serialization.{LimitError, Limits, Map, TypeError, Value, ValueContainer}
import std.collection.{ArrayList, HashMap, HashSet}
import std.math.numeric.{BigInt, Decimal}
import std.sort.sort

/*
 * Configuration is a value with provenance. Every resolved entry remembers the
 * source that supplied it, because "why is this setting 8080" is the question
 * an operator actually asks. There is no implicit environment or file read: a
 * caller supplies sources in the order it wants them consulted.
 */

/**
 * 标记配置来源的名称及其在优先级列表中的位置。
 */
public struct Origin {
    /**
     * 标识提供配置的来源。
     *
     * @return 调用方指定的来源名。
     */
    public let name: String
    /**
     * 指明来源优先级。
     *
     * @return 从零开始的位置，越小优先级越高。
     */
    public let index: Int64

    /**
     * 按给定名称和位置构造来源标记。
     *
     * @param name 来源的诊断名称。
     * @param index 来源在输入列表中的位置。
     */
    public init(name: String, index: Int64) {
        this.name = name
        this.index = index
    }
}

/**
 * 代表一个具名配置文档，优先级由调用方提供的顺序决定。
 */
public struct Source {
    /**
     * 为配置来源提供诊断标识。
     *
     * @return 来源的显示名称。
     */
    public let name: String
    /**
     * 保留提供的配置值，不深拷贝。
     *
     * @return 供解析器展开的根值。
     */
    public let value: Value

    /**
     * 将名称与配置文档关联，不进行文件或环境读取。
     *
     * @param name 用于追踪来源的名称。
     * @param value 配置根值，解析时仅展开记录。
     */
    public init(name: String, value: Value) {
        this.name = name
        this.value = value
    }
}

/**
 * 记录同一扁平键的有效值、胜出来源和被遮蔽的来源。
 */
public class Entry {
    /**
     * 保留最先提供该键的值。
     *
     * @return 生效的原始叶值。
     */
    public let value: Value
    /**
     * 指出当前值来自何处。
     *
     * @return 优先级最高的来源标记。
     */
    public let origin: Origin
    /**
     * 列出同名键未胜出的来源。
     *
     * @return 按输入顺序排列的低优先级来源数组。
     */
    public let shadowed: Array<Origin>

    init(value: Value, origin: Origin, shadowed: Array<Origin>) {
        this.value = value
        this.origin = origin
        this.shadowed = shadowed
    }
}

/**
 * 表示配置展开、必需键查找或类型转换失败。
 */
public class ConfigError <: Exception {
    /**
     * 定位出错的配置项。
     *
     * @return 发生错误的点分键名。
     */
    public let key: String
    /**
     * 追踪数值转换失败时的配置来源。
     *
     * @return 已记录的胜出来源，否则为 None。
     */
    public let origin: Option<Origin>
    /**
     * 保留底层数值转换诊断。
     *
     * @return 转换时捕获的异常，未附带时为 None。
     */
    public let conversionError: Option<Exception>

    /**
     * 构造不附带来源和转换异常的错误。
     *
     * @param key 发生错误的配置键。
     * @param message 面向调用者的错误说明。
     */
    public init(key: String, message: String) {
        super(message)
        this.key = key
        this.origin = None
        this.conversionError = None
    }

    init(key: String, origin: Origin, error: Exception) {
        super("configuration key ${key} from ${origin.name}: ${error.message}", error)
        this.key = key
        this.origin = Some(origin)
        this.conversionError = Some(error)
    }
}

private struct ConfigFrame {
    ConfigFrame(let fields: Map, let segment: String, var next: Int64) {}
}

/* Keep only the winning value. A later source contributes provenance. */
private class Resolution {
    private let value: Value
    private let origin: Origin
    private var shadowed: Option<ArrayList<Origin>> = None

    init(value: Value, origin: Origin) {
        this.value = value
        this.origin = origin
    }

    func addOrigin(key: String, next: Origin): Unit {
        let previous = shadowed
        let latest = if (let Some(list) <- previous) { list[list.size - 1] } else { origin }
        if (latest.index == next.index) {
            throw ConfigError(key, "ambiguous configuration key ${key} in source ${next.name}")
        }
        if (let Some(list) <- previous) {
            list.add(next)
        } else {
            let list = ArrayList<Origin>()
            list.add(next)
            shadowed = Some(list)
        }
    }

    func finish(): Entry {
        let losers = if (let Some(list) <- shadowed) { list.toArray() } else { Array<Origin>() }
        Entry(value, origin, losers)
    }
}

/**
 * 按来源顺序解析点分键，首个值胜出；嵌套记录用点连接，数组作为叶值，不隐式读取环境或文件。
 */
public class Resolved {
    private let entries = HashMap<String, Entry>()

    /**
     * 展开各来源并保留同名键的全部来源，忽略非记录根值和空记录。
     *
     * @param sources 按优先级从高到低排列的文档。
     * @throws ConfigError 同一来源中多个叶路径展开为相同键，或记录在当前路径上形成环。
     */
    public init(sources: Array<Source>) {
        let seen = HashMap<String, Resolution>()
        for (i in 0..sources.size) {
            let origin = Origin(sources[i].name, i)
            if (let Value.Record(root) <- sources[i].value) { collect(root, origin, seen) }
        }
        for ((key, found) in seen) { entries[key] = found.finish() }
    }

    /* Preserve each segment and the exact leaf value, including quoted dots
     * and empty names. Reaching a shared record via a new path is valid. */
    private func collect(root: Map, origin: Origin, seen: HashMap<String, Resolution>): Unit {
        if (root.size == 0) { return }
        let path = ArrayList<ConfigFrame>()
        let active = HashSet<ValueContainer>()
        path.add(ConfigFrame(root, "", 0))
        active.add(root)
        while (!path.isEmpty()) {
            let top = path.size - 1
            var frame = path[top]
            if (frame.next == frame.fields.size) {
                path.remove(at: top)
                active.remove(frame.fields)
                continue
            }
            let name = frame.fields.keyAt(frame.next)
            frame.next++
            path[top] = frame
            let value = frame.fields.get(name).getOrThrow()
            if (let Value.Record(nested) <- value) {
                if (nested.size == 0) { continue }
                if (!active.add(nested)) {
                    let key = flattenKey(path, name)
                    throw ConfigError(key, "cyclic configuration record at ${key} in source ${origin.name}")
                }
                path.add(ConfigFrame(nested, name, 0))
            } else {
                let key = flattenKey(path, name)
                if (let Some(found) <- seen.get(key)) {
                    found.addOrigin(key, origin)
                } else {
                    seen[key] = Resolution(value, origin)
                }
            }
        }
    }

    private func flattenKey(path: ArrayList<ConfigFrame>, name: String): String {
        if (path.size == 1) { return name }
        let key = StringBuilder()
        for (i in 1..path.size) {
            key.append(path[i].segment)
            key.append(".")
        }
        key.append(name)
        key.toString()
    }

    /**
     * 检查是否存在指定叶键。
     *
     * @param key 完整的点分键名。
     * @return 至少一个来源提供此键时为 true。
     */
    public func has(key: String): Bool { entries.contains(key) }

    /**
     * 查找指定配置的生效来源。
     *
     * @param key 完整的点分键名。
     * @return 最先提供该键的来源，缺失时为 None。
     */
    public func origin(key: String): Option<Origin> {
        match (entries.get(key)) {
            case Some(entry) => Some(entry.origin)
            case None => None
        }
    }

    /**
     * 追溯所有提供过该键的来源。
     *
     * @param key 完整的点分键名。
     * @return 胜出来源在前的独立数组，缺失时为空。
     */
    public func origins(key: String): Array<Origin> {
        match (entries.get(key)) {
            case Some(entry) =>
                let all = ArrayList<Origin>()
                all.add(entry.origin)
                for (shadow in entry.shadowed) { all.add(shadow) }
                all.toArray()
            case None => Array<Origin>()
        }
    }

    /**
     * 列出所有生效的叶键。
     *
     * @return 按字符串升序排列的键名数组。
     */
    public func keys(): Array<String> {
        let items = entries.keys().toArray()
        sort(items)
        items
    }

    /**
     * 读取必需的原始叶值，不进行类型转换。
     *
     * @param key 完整的点分键名。
     * @return 优先级最高的原值，不深拷贝。
     * @throws ConfigError 没有来源提供该键。
     */
    public func require(key: String): Value {
        match (entries.get(key)) {
            case Some(entry) => entry.value
            case None => throw ConfigError(key, "missing configuration key ${key}")
        }
    }

    /**
     * 按文本类型读取可选配置。
     *
     * @param key 完整的点分键名。
     * @return 文本值，键缺失时为 None。
     * @throws ConfigError 键存在但值不是文本。
     */
    public func text(key: String): Option<String> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asText()) } catch (_: TypeError) {
                    throw ConfigError(key, "configuration key ${key} is not text")
                }
            case None => None
        }
    }

    /**
     * 按 64 位整数类型读取可选配置。
     *
     * @param key 完整的点分键名。
     * @return 整数值，键缺失时为 None。
     * @throws ConfigError 值类型不匹配，异常保留来源和转换错误。
     */
    public func integer(key: String): Option<Int64> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asInteger()) } catch (error: TypeError) {
                    throw ConfigError(key, entry.origin, error)
                }
            case None => None
        }
    }

    /**
     * 精确转换为任意精度整数，不进行舍入。
     *
     * @param key 完整的点分键名。
     * @param limits 数值转换预算，默认 Limits()。
     * @return 精确整数，键缺失时为 None。
     * @throws ConfigError 类型不符、不能精确转换、溢出或超过预算，保留来源和转换异常。
     */
    public func bigInteger(key: String, limits!: Limits = Limits()): Option<BigInt> {
        numberField(key, { value => value.toBigIntExact(limits: limits) })
    }

    /**
     * 精确转换为十进制数，不进行舍入。
     *
     * @param key 完整的点分键名。
     * @param limits 数值转换预算，默认 Limits()。
     * @return 精确十进制值，键缺失时为 None。
     * @throws ConfigError 类型不符、不能精确转换、溢出或超过预算，保留来源和转换异常。
     */
    public func decimal(key: String, limits!: Limits = Limits()): Option<Decimal> {
        numberField(key, { value => value.toDecimalExact(limits: limits) })
    }

    private func numberField<T>(key: String, convert: (Value) -> T): Option<T> {
        match (entries.get(key)) {
            case None => None
            case Some(entry) =>
                try { Some(convert(entry.value)) }
                catch (error: TypeError) { throw ConfigError(key, entry.origin, error) }
                catch (error: OverflowException) { throw ConfigError(key, entry.origin, error) }
                catch (error: LimitError) { throw ConfigError(key, entry.origin, error) }
        }
    }

    /**
     * 按布尔类型读取可选配置。
     *
     * @param key 完整的点分键名。
     * @return 布尔值，键缺失时为 None。
     * @throws ConfigError 键存在但值不是布尔类型。
     */
    public func boolean(key: String): Option<Bool> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asBoolean()) } catch (_: TypeError) {
                    throw ConfigError(key, "configuration key ${key} is not a boolean")
                }
            case None => None
        }
    }

    /**
     * 读取文本，仅在键缺失时采用备用值。
     *
     * @param key 完整的点分键名。
     * @param fallback 没有来源提供该键时使用的文本。
     * @return 生效文本或备用值，空串不会被替换。
     * @throws ConfigError 键存在但值不是文本。
     */
    public func textOr(key: String, fallback: String): String {
        match (text(key)) {
            case Some(value) => value
            case None => fallback
        }
    }

    /**
     * 读取整数，仅在键缺失时采用备用值。
     *
     * @param key 完整的点分键名。
     * @param fallback 没有来源提供该键时使用的整数。
     * @return 生效整数或备用值。
     * @throws ConfigError 键存在但无法按整数读取。
     */
    public func integerOr(key: String, fallback: Int64): Int64 {
        match (integer(key)) {
            case Some(value) => value
            case None => fallback
        }
    }
}

/**
 * 展开记录为点分键，同键优先采用最早的来源。
 *
 * @param sources 从高到低排列的配置来源，非记录根值不参与解析。
 * @return 可按键查值及追溯来源的解析结果。
 * @throws ConfigError 同一来源内有歧义键或记录路径成环。
 */
public func resolve(sources: Array<Source>): Resolved { Resolved(sources) }

/**
 * 按输入顺序将键值写入一个具名记录，不解析点分路径。
 *
 * @param name 用于追溯配置的来源名。
 * @param pairs 按顺序写入的键与原始值。
 * @return 以该记录为根的配置来源。
 */
public func source(name: String, pairs: Array<(String, Value)>): Source {
    let map = Map()
    for ((key, value) in pairs) { map.put(key, value) }
    Source(name, Value.Record(map))
}
