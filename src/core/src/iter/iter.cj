package oros.iter

import std.collection.ArrayList

/**
 * 按需拉取元素的单向游标，第一次返回 None 即表示迭代结束。
 */
public interface Cursor<T> {
    /**
     * 向前推进一次。
     *
     * @return 下一个元素；耗尽后始终为 None。
     */
    func next(): Option<T>
}

/**
 * 把标准库迭代器适配为共享其进度的游标。
 */
public class FromStd<T> <: Cursor<T> {
    private let inner: Iterator<T>

    /**
     * 从迭代器的当前位置开始读取。
     *
     * @param inner 耗尽后不再产出元素的迭代器。
     */
    public init(inner: Iterator<T>) { this.inner = inner }

    /**
     * 直接推进底层迭代器。
     *
     * @return 本次读取的元素，耗尽时为 None。
     */
    public func next(): Option<T> { inner.next() }
}

/**
 * 从数组开头按下标顺序迭代，不复制数组。
 *
 * @param items 提供元素的数组。
 * @return 使用数组迭代器的新游标。
 */
public func cursor<T>(items: Array<T>): Cursor<T> { FromStd<T>(items.iterator()) }

/**
 * 从列表开头按列表顺序迭代，不复制列表。
 *
 * @param items 提供元素的列表。
 * @return 使用列表迭代器的新游标。
 */
public func cursor<T>(items: ArrayList<T>): Cursor<T> { FromStd<T>(items.iterator()) }

/**
 * 耗尽游标并按读取顺序收集元素。仅适用于可在内存中容纳的有限输入。
 *
 * @param source 从当前位置开始读取的游标。
 * @return 包含剩余元素的新数组。
 */
public func toArray<T>(source: Cursor<T>): Array<T> {
    let out = ArrayList<T>()
    while (true) {
        let next = source.next()
        match (next) {
            case Some(value) =>
                out.add(value)
            case None => break
        }
    }
    out.toArray()
}

/**
 * 按需逐项转换源元素，保留顺序。
 */
public class MapCursor<T, R> <: Cursor<R> {
    private let source: Cursor<T>
    private let transform: (T) -> R

    /**
     * 创建映射游标，此时不读取元素。
     *
     * @param source 提供原值的游标。
     * @param transform 每取出一个原值调用一次的转换函数。
     */
    public init(source: Cursor<T>, transform: (T) -> R) {
        this.source = source
        this.transform = transform
    }

    /**
     * 取一个源元素并转换；转换抛错时该元素已被消费。
     *
     * @return 转换结果，源耗尽时为 None。
     */
    public func next(): Option<R> {
        match (source.next()) {
            case Some(value) => Some(transform(value))
            case None => None
        }
    }
}

/**
 * 把转换延迟到读取时执行。
 *
 * @param source 提供原值的游标。
 * @param transform 将原值映射为输出值的函数。
 * @return 与源共享读取进度的映射游标。
 */
public func map<T, R>(source: Cursor<T>, transform: (T) -> R): Cursor<R> {
    MapCursor<T, R>(source, transform)
}

/**
 * 按需跳过不符合条件的元素，保留其余元素的顺序。
 */
public class FilterCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private let keep: (T) -> Bool

    /**
     * 创建筛选游标，不预读源。
     *
     * @param source 待筛选的游标。
     * @param keep 返回 true 表示保留当前元素的判定函数。
     */
    public init(source: Cursor<T>, keep: (T) -> Bool) {
        this.source = source
        this.keep = keep
    }

    /**
     * 持续读取直到找到满足条件的元素；判定抛错时该元素已被消费。
     *
     * @return 下一个满足条件的元素，未找到则为 None。
     */
    public func next(): Option<T> {
        while (true) {
            match (source.next()) {
                case Some(value) =>
                    if (keep(value)) { return Some(value) }
                case None => return None
            }
        }
        None
    }
}

/**
 * 按原顺序惰性筛选元素。
 *
 * @param source 提供候选元素的游标。
 * @param keep 返回 true 表示保留当前元素的判定函数。
 * @return 只产出满足条件元素的游标。
 */
public func filter<T>(source: Cursor<T>, keep: (T) -> Bool): Cursor<T> {
    FilterCursor<T>(source, keep)
}

/**
 * 限制拉取数量，达到上限后不再访问源。
 */
public class TakeCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private var left: Int64

    /**
     * 设置最多产出的元素数。
     *
     * @param source 提供前缀的游标。
     * @param limit 非负上限，零表示不读取。
     * @throws IllegalArgumentException 上限为负数。
     */
    public init(source: Cursor<T>, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("negative take limit") }
        this.source = source
        this.left = limit
    }

    /**
     * 在剩余额度内拉取一个元素。
     *
     * @return 下一个元素，达到上限或源耗尽时为 None。
     */
    public func next(): Option<T> {
        if (left == 0) { return None }
        match (source.next()) {
            case Some(value) =>
                left--
                Some(value)
            case None =>
                left = 0
                None
        }
    }
}

/**
 * 截取当前位置起的有限前缀，不多读下一个元素。
 *
 * @param source 提供前缀的游标。
 * @param limit 最多产出的元素数，允许为零。
 * @return 受数量限制的游标。
 * @throws IllegalArgumentException 上限为负数。
 */
public func take<T>(source: Cursor<T>, limit: Int64): Cursor<T> { TakeCursor<T>(source, limit) }

/**
 * 首次读取时丢弃指定长度的前缀。
 */
public class SkipCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private var pending: Int64

    /**
     * 记录待读取并丢弃的元素数。
     *
     * @param source 提供元素的游标。
     * @param count 跳过的元素数，零表示全部保留。
     * @throws IllegalArgumentException 跳过数量为负数。
     */
    public init(source: Cursor<T>, count: Int64) {
        if (count < 0) { throw IllegalArgumentException("negative skip") }
        this.source = source
        this.pending = count
    }

    /**
     * 先消费尚未跳过的前缀，再读取一个元素。
     *
     * @return 前缀之后的下一个元素，源耗尽时为 None。
     */
    public func next(): Option<T> {
        while (pending > 0) {
            match (source.next()) {
                case Some(_) => pending--
                case None =>
                    pending = 0
                    return None
            }
        }
        source.next()
    }
}

/**
 * 惰性跳过前缀，源较短时将其耗尽。
 *
 * @param source 提供元素的游标。
 * @param count 跳过的元素数，允许为零。
 * @return 产出剩余元素的游标。
 * @throws IllegalArgumentException 跳过数量为负数。
 */
public func skip<T>(source: Cursor<T>, count: Int64): Cursor<T> { SkipCursor<T>(source, count) }

/**
 * 依次耗尽多个游标，自动越过空游标。
 */
public class ChainCursor<T> <: Cursor<T> {
    private let parts: Array<Cursor<T>>
    private var index: Int64 = 0

    /**
     * 按数组顺序连接游标，不复制数组。
     *
     * @param parts 保存各段读取进度的游标数组。
     */
    public init(parts: Array<Cursor<T>>) { this.parts = parts }

    /**
     * 从当前段读取，耗尽后继续尝试后续段。
     *
     * @return 下一个元素，全部段耗尽时为 None。
     */
    public func next(): Option<T> {
        while (index < parts.size) {
            match (parts[index].next()) {
                case Some(value) => return Some(value)
                case None => index++
            }
        }
        None
    }
}

/**
 * 把多个游标按数组顺序串接为一个游标。
 *
 * @param parts 按访问顺序排列的游标数组，直接保留引用。
 * @return 依次产出各段剩余元素的游标，空数组对应空游标。
 */
public func chain<T>(parts: Array<Cursor<T>>): Cursor<T> { ChainCursor<T>(parts) }

/**
 * 元素及其在迭代序列中的位置。
 */
public struct Indexed<T> {
    /**
     * 记录元素的位置。
     *
     * @return 由编号游标产生时从零开始的序号。
     */
    public let index: Int64
    /**
     * 保留编号对应的原元素。
     *
     * @return 未经转换的元素值。
     */
    public let value: T

    /**
     * 将给定序号与元素配对，不校验序号。
     *
     * @param index 与元素关联的位置。
     * @param value 该位置上的元素。
     */
    public init(index: Int64, value: T) {
        this.index = index
        this.value = value
    }
}

/**
 * 为每个成功读取的元素分配从零递增的序号。
 */
public class IndexedCursor<T> <: Cursor<Indexed<T>> {
    private let source: Cursor<T>
    private var index: Int64 = 0

    /**
     * 从源的当前位置开始重新编号。
     *
     * @param source 提供待编号元素的游标。
     */
    public init(source: Cursor<T>) { this.source = source }

    /**
     * 读取一个元素并分配当前序号。
     *
     * @return 序号和元素组成的值，耗尽时为 None。
     */
    public func next(): Option<Indexed<T>> {
        match (source.next()) {
            case Some(value) =>
                let current = Indexed<T>(index, value)
                index++
                Some(current)
            case None => None
        }
    }
}

/**
 * 按读取顺序为剩余元素编号。
 *
 * @param source 提供待编号元素的游标。
 * @return 首项序号为零的惰性游标。
 */
public func indexed<T>(source: Cursor<T>): Cursor<Indexed<T>> { IndexedCursor<T>(source) }
