package oros.random

import std.collection.HashMap
import std.overflow.*

/*
 * A deterministic SplitMix64 stream for reproducible batch sampling.
 *
 * SplitMix64 is not a cryptographic random source. One Sampler belongs to one
 * serial caller; it is not safe for concurrent use. The exact seed, input order
 * and call sequence reproduce the same draws on every run.
 */
public struct Sampler {
    private static let Gamma: UInt64 = 0x9e3779b97f4a7c15u64
    private static let Mul1: UInt64 = 0xbf58476d1ce4e5b9u64
    private static let Mul2: UInt64 = 0x94d049bb133111ebu64

    private var state: UInt64

    /* Creates a stream at the given SplitMix64 seed. */
    public init(seed: UInt64) {
        state = seed
    }

    /*
     * Draws a uniformly distributed integer in [0, upper).
     *
     * `upper` must be positive; otherwise IllegalArgumentException is thrown
     * before the state advances. Rejection sampling removes modulo bias.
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

    /*
     * Returns `count` items selected without replacement by index.
     *
     * The input array is not mutated. `count` must be in 0..=items.size;
     * otherwise IllegalArgumentException is thrown before any draw.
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

    /*
     * Shuffles `items` in place with Fisher-Yates using unbiased draws.
     * Every ordering of the input indices is equally likely.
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
