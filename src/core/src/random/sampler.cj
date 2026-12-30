package oros.random

import std.collection.HashMap
import std.overflow.*

/**
 * 可复现的 SplitMix64 采样流。相同种子、输入顺序和调用序列产生相同抽样结果。仅供单个调用方串行使用，不适用于密码学用途。
 */
public struct Sampler {
    private static let Gamma: UInt64 = 0x9e3779b97f4a7c15u64
    private static let Mul1: UInt64 = 0xbf58476d1ce4e5b9u64
    private static let Mul2: UInt64 = 0x94d049bb133111ebu64

    private var state: UInt64

    /**
     * 以给定种子初始化采样流。
     *
     * @param seed 初始的 64 位无符号状态。
     */
    public init(seed: UInt64) {
        state = seed
    }

    /**
     * 通过拒绝采样消除取模偏差。
     *
     * @param upper 不包含在结果内的正上界。
     * @return 从零到上界减一的均匀随机整数。
     * @throws IllegalArgumentException 上界不为正，采样状态不变。
     */
    public mut func nextInt(upper: Int64): Int64 {
        if (upper <= 0) {
            throw IllegalArgumentException("upper bound must be positive")
        }
        let bound = UInt64(upper)
        // Reject the first 2^64 mod bound words, leaving an integral number of periods.
        let threshold = 0u64.wrappingSub(bound) % bound
        var candidate = nextU64()
        while (candidate < threshold) { candidate = nextU64() }
        Int64(candidate % bound)
    }

    /**
     * 按下标无放回抽样，不修改输入。不同位置的相同值仍可同时入选。
     *
     * @param items 提供候选元素的数组。
     * @param count 抽样数量，允许从零到数组长度。
     * @return 按抽取顺序排列的新数组，数量为零时不抽取。
     * @throws IllegalArgumentException 数量为负或超过数组长度，采样状态不变。
     */
    public mut func sample<T>(items: Array<T>, count: Int64): Array<T> {
        if (count < 0 || count > items.size) {
            throw IllegalArgumentException("sample count must be within the input size")
        }
        if (count == 0) { return Array<T>() }
        if (count == items.size) {
            let all = items.clone()
            shuffle(all)
            return all
        }
        // Sparse Fisher-Yates: remember only displaced indices, not a copy of the population.
        let moved = HashMap<Int64, Int64>()
        let result = Array<T>(count, { i => items[i] })
        for (index in 0..count) {
            let chosen = index + nextInt(items.size - index)
            result[index] = items[moved.get(chosen) ?? chosen]
            moved[chosen] = moved.get(index) ?? index
        }
        result
    }

    /**
     * 用 Fisher-Yates 算法原地打乱数组，各下标排列等概率。
     *
     * @param items 会被重排的数组，空数组不消耗随机数。
     */
    public mut func shuffle<T>(items: Array<T>): Unit {
        for (index in 0..items.size) {
            let chosen = index + nextInt(items.size - index)
            let previous = items[index]
            items[index] = items[chosen]
            items[chosen] = previous
        }
    }

    private mut func nextU64(): UInt64 {
        state = state.wrappingAdd(Gamma)
        var z = state
        z = (z ^ (z >> 30)).wrappingMul(Mul1)
        z = (z ^ (z >> 27)).wrappingMul(Mul2)
        z ^ (z >> 31)
    }
}
