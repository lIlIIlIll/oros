package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class BitSetModToken {
    var owner: ?BitSet

    init(owner: BitSet) {
        this.owner = Some(owner)
    }
}

private class BitSetIterator <: Iterator<Int64> {
    private var token: ?BitSetModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: BitSetModToken) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(set) => set
                case None =>
                    token = None
                    throw ConcurrentModificationException("BitSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("BitSet was modified during iteration")
        }
        match (owner.nextSetBit(cursor)) {
            case Some(bit) =>
                cursor = bit + 1
                Some(bit)
            case None =>
                done = true
                token = None
                None
        }
    }
}

// SWAR reduction: each byte holds its own count before the wrapping horizontal sum.
@Frozen
@OverflowWrapping
internal func bitPopulation<T>(word: UInt64, _: T): Int64 {
    var x = word - ((word >> 1) & 0x5555555555555555u64)
    x = (x & 0x3333333333333333u64) + ((x >> 2) & 0x3333333333333333u64)
    x = (x + (x >> 4)) & 0x0f0f0f0f0f0f0f0fu64
    Int64((x * 0x0101010101010101u64) >> 56)
}

private func popcountU64(word: UInt64): Int64 {
    bitPopulation<Unit>(word, ())
}

// Generic @Frozen helpers bypass cjc 1.3.0-alpha.15's refusal to inline non-generic @Frozen
// methods that index Array<UInt64> across packages, preserving public class BitSet unchanged (D-063).
internal func throwBitIndexOob(bit: Int64, limit: Int64): Nothing {
    throw IndexOutOfBoundsException("Bit index ${bit} out of bounds for maxBits ${limit}")
}

internal func throwBitFromIndexOob(fromIndex: Int64, limit: Int64): Nothing {
    throw IndexOutOfBoundsException("BitSet fromIndex ${fromIndex} out of bounds for maxBits ${limit}")
}

@Frozen
@OverflowWrapping
internal func bitTestWord<T>(words: Array<UInt64>, limit: Int64, bit: Int64, _: T): Bool {
    if (UInt64(bit) >= UInt64(limit)) {
        throwBitIndexOob(bit, limit)
    }
    let wordIdx = Int64(UInt64(bit) >> 6)
    if (UInt64(wordIdx) >= UInt64(words.size)) {
        return false
    }
    (words[wordIdx] & (1u64 << UInt64(bit & 63))) != 0u64
}

@Frozen
@OverflowWrapping
internal func bitSetFast<T>(bs: BitSet, bit: Int64, _: T): Bool {
    let w = bs.words
    let wordIdx = Int64(UInt64(bit) >> 6)
    // Fold OOB, lazy growth, and iterator invalidation into one cold call so cjc -O2 inlines the hot path.
    if (UInt64(bit) >= UInt64(bs.limit) || UInt64(wordIdx) >= UInt64(w.size) || bs.hasIter) {
        return bs.setSlow(bit)
    }
    let mask = 1u64 << UInt64(bit & 63)
    let oldWord = w[wordIdx]
    let updated = oldWord | mask
    if (updated == oldWord) {
        return false
    }
    w[wordIdx] = updated
    bs.setCount++
    true
}

@Frozen
@OverflowWrapping
internal func bitClearFast<T>(bs: BitSet, bit: Int64, _: T): Bool {
    let w = bs.words
    let wordIdx = Int64(UInt64(bit) >> 6)
    if (UInt64(bit) >= UInt64(bs.limit)) {
        throwBitIndexOob(bit, bs.limit)
    }
    if (UInt64(wordIdx) >= UInt64(w.size)) {
        return false
    }
    let mask = 1u64 << UInt64(bit & 63)
    let oldWord = w[wordIdx]
    let updated = oldWord & (!mask)
    if (updated == oldWord) {
        return false
    }
    w[wordIdx] = updated
    bs.setCount--
    if (bs.hasIter) { bs.invalidateIterators() }
    true
}

@OverflowWrapping
internal func bitNextSetScan(words: Array<UInt64>, startWord: Int64): Option<Int64> {
    let size = words.size
    var wordIdx = startWord
    while (wordIdx < size) {
        let word = words[wordIdx]
        if (word != 0u64) {
            return Some((wordIdx << 6) + popcountU64((word - 1u64) & (!word)))
        }
        wordIdx++
    }
    None
}

@Frozen
@OverflowWrapping
internal func bitNextSet<T>(words: Array<UInt64>, limit: Int64, setCount: Int64, fromIndex: Int64, _: T): Option<Int64> {
    if (UInt64(fromIndex) >= UInt64(limit) || setCount == 0) {
        if (UInt64(fromIndex) > UInt64(limit)) {
            throwBitFromIndexOob(fromIndex, limit)
        }
        return None
    }
    let wordIdx = Int64(UInt64(fromIndex) >> 6)
    if (UInt64(wordIdx) >= UInt64(words.size)) {
        return None
    }
    let word = words[wordIdx] & (0xffffffffffffffffu64 << UInt64(fromIndex & 63))
    if (word != 0u64) {
        // Subtracting one sets just the trailing zero bits outside the original word.
        return Some((wordIdx << 6) + bitPopulation<Unit>((word - 1u64) & (!word), ()))
    }
    bitNextSetScan(words, wordIdx + 1)
}

private func effectiveWordLength(arr: Array<UInt64>): Int64 {
    var len = arr.size
    while (len > 0 && arr[len - 1] == 0u64) {
        len--
    }
    len
}

/**
 * Bounded lazily allocated bitset over `0..<maxBits` backed by `UInt64` words.
 * Trailing bits above `maxBits` in the final word are kept zero. Not thread-safe; does not
 * define content equality/hashCode.
 */
public class BitSet <: Iterable<Int64> {
    internal let limit: Int64
    private let maxWords: Int64
    internal var words = Array<UInt64>()
    internal var setCount: Int64 = 0
    // Weakly reference the shared token so an exhausted iterator leaves no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<BitSetModToken> = None
    // Tracks live weak token without exposing BitSetModToken/WeakRef inside @Frozen mutator bodies (D-063).
    internal var hasIter: Bool = false

    /// Create an empty bitset covering bit indices `0..<maxBits` without preallocation.
    /// Negative `maxBits` throws `IllegalArgumentException`.
    public init(maxBits: Int64) {
        if (maxBits < 0) {
            throw IllegalArgumentException("BitSet maxBits must not be negative")
        }
        this.limit = maxBits
        this.maxWords = if (maxBits == 0) { 0 } else { ((maxBits - 1) >> 6) + 1 }
    }

    /// Configured bit upper bound in O(1).
    @Frozen
    public prop maxBits: Int64 {
        get() { limit }
    }

    /// Exact count of set bits in O(1).
    @Frozen
    public prop cardinality: Int64 {
        get() { setCount }
    }

    /// Whether zero bits are set in O(1).
    @Frozen
    public prop isEmpty: Bool {
        get() { setCount == 0 }
    }

    @When[test]
    internal prop wordCapacityForTest: Int64 {
        get() { words.size }
    }

    /// Return whether `bit` is set. Throws `IndexOutOfBoundsException` outside `0..<maxBits`.
    @Frozen
    public func test(bit: Int64): Bool {
        bitTestWord<Unit>(words, limit, bit, ())
    }

    /// Set `bit` and return `true` only if it transitioned from 0 to 1.
    @Frozen
    public func set(bit: Int64): Bool {
        bitSetFast<Unit>(this, bit, ())
    }

    /// Clear `bit` and return `true` only if it transitioned from 1 to 0.
    @Frozen
    public func clear(bit: Int64): Bool {
        bitClearFast<Unit>(this, bit, ())
    }

    /// Clear all bits while retaining backing word storage. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (setCount == 0) {
            return
        }
        let storage = words
        for (i in 0..storage.size) { storage[i] = 0u64 }
        setCount = 0
        invalidateIterators()
    }

    /// Return the lowest set bit index `>= fromIndex`, or `None`.
    /// Throws `IndexOutOfBoundsException` outside `0..=maxBits`.
    @Frozen
    public func nextSetBit(fromIndex: Int64): Option<Int64> {
        bitNextSet<Unit>(words, limit, setCount, fromIndex, ())
    }

    /// Mutate this set to the union with `other`; returns `true` if any bit changed.
    public func unionWith(other: BitSet): Bool {
        checkSameMaxBits(other)
        if (refEq(other, this) || other.setCount == 0) {
            return false
        }
        let effOther = effectiveWordLength(other.words)
        applyGrowingOp(other.words, effOther, false)
    }

    /// Mutate this set to the intersection with `other`; returns `true` if any bit changed.
    public func intersectWith(other: BitSet): Bool {
        checkSameMaxBits(other)
        if (refEq(other, this)) {
            return false
        }
        if (other.setCount == 0) {
            return clearAndReport()
        }
        let storage = words
        let rhs = other.words
        let overlap = min(storage.size, rhs.size)
        var total: Int64 = 0
        for (i in 0..overlap) {
            let updated = storage[i] & rhs[i]
            storage[i] = updated
            total += popcountU64(updated)
        }
        for (i in overlap..storage.size) { storage[i] = 0u64 }
        // Intersection can only remove bits, so equal cardinality proves equality.
        if (total == setCount) { return false }
        setCount = total
        invalidateIterators()
        true
    }

    /// Mutate this set to `this \ other`; returns `true` if any bit changed.
    public func subtractWith(other: BitSet): Bool {
        checkSameMaxBits(other)
        if (refEq(other, this)) {
            return clearAndReport()
        }
        if (other.setCount == 0) {
            return false
        }
        let storage = words
        let rhs = other.words
        let overlap = min(storage.size, effectiveWordLength(rhs))
        var removed: Int64 = 0
        for (i in 0..overlap) {
            let oldWord = storage[i]
            removed += popcountU64(oldWord & rhs[i])
            storage[i] = oldWord & (!rhs[i])
        }
        if (removed == 0) { return false }
        setCount -= removed
        invalidateIterators()
        true
    }

    /// Mutate this set to the symmetric difference with `other`; returns `true` if any bit changed.
    public func xorWith(other: BitSet): Bool {
        checkSameMaxBits(other)
        if (refEq(other, this)) {
            return clearAndReport()
        }
        if (other.setCount == 0) {
            return false
        }
        let effOther = effectiveWordLength(other.words)
        applyGrowingOp(other.words, effOther, true)
    }

    /// Return an independent ascending array of all set bit indices.
    public func toArray(): Array<Int64> {
        let out = Array<Int64>(setCount, repeat: 0)
        var outIdx: Int64 = 0
        var cursor: Int64 = 0
        while (let Some(bit) <- nextSetBit(cursor)) {
            out[outIdx] = bit
            outIdx++
            cursor = bit + 1
        }
        out
    }

    /// Borrow a fast-fail ascending iterator over set bit indices.
    public func iterator(): Iterator<Int64> {
        let existing: Option<BitSetModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = BitSetModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        BitSetIterator(token)
    }

    // Keep growAndSet reachable from frozen code: D-063 clients link it from combined builds.
    @Frozen
    internal func setSlow(bit: Int64): Bool {
        if (bit < 0 || bit >= limit) {
            throwBitIndexOob(bit, limit)
        }
        let wordIdx = Int64(UInt64(bit) >> 6)
        let mask = 1u64 << UInt64(bit & 63)
        if (wordIdx >= words.size) {
            return growAndSet(wordIdx, mask)
        }
        let oldWord = words[wordIdx]
        let updated = oldWord | mask
        if (updated == oldWord) {
            return false
        }
        words[wordIdx] = updated
        setCount++
        if (hasIter) {
            invalidateIterators()
        }
        true
    }

    internal func growAndSet(wordIdx: Int64, mask: UInt64): Bool {
        let needed = wordIdx + 1
        let grown = int64ArrayGrowCap(words.size, maxWords)
        let target = if (needed > grown) { needed } else { grown }
        let next = Array<UInt64>(target, repeat: 0u64)
        if (words.size > 0) {
            words.copyTo(next, 0, 0, words.size)
        }
        next[wordIdx] = mask
        words = next
        setCount++
        invalidateIterators()
        true
    }

    private func combineWord(oldWord: UInt64, otherWord: UInt64, isXor: Bool): UInt64 {
        if (isXor) { oldWord ^ otherWord } else { oldWord | otherWord }
    }

    private func applyGrowingOp(otherWords: Array<UInt64>, effOther: Int64, isXor: Bool): Bool {
        if (effOther > words.size) {
            return applyGrowingCopy(otherWords, effOther, isXor)
        }
        applyInPlace(otherWords, effOther, isXor)
    }

    private func applyGrowingCopy(otherWords: Array<UInt64>, effOther: Int64, isXor: Bool): Bool {
        let next = Array<UInt64>(effOther, repeat: 0u64)
        var changed = false
        var total: Int64 = 0
        for (i in 0..effOther) {
            let oldWord = if (i < words.size) { words[i] } else { 0u64 }
            let updated = combineWord(oldWord, otherWords[i], isXor)
            next[i] = updated
            if (updated != oldWord) {
                changed = true
            }
            total += popcountU64(updated)
        }
        words = next
        setCount = total
        if (changed) {
            invalidateIterators()
        }
        changed
    }

    private func applyInPlace(otherWords: Array<UInt64>, effOther: Int64, isXor: Bool): Bool {
        let storage = words
        var changed = false
        var total = setCount
        for (i in 0..effOther) {
            let oldWord = storage[i]
            let updated = combineWord(oldWord, otherWords[i], isXor)
            if (updated != oldWord) {
                storage[i] = updated
                if (isXor) {
                    total += popcountU64(updated) - popcountU64(oldWord)
                } else {
                    total += popcountU64(updated ^ oldWord)
                }
                changed = true
            }
        }
        setCount = total
        if (changed) {
            invalidateIterators()
        }
        changed
    }

    private func clearAndReport(): Bool {
        let hadBits = setCount > 0
        clear()
        hadBits
    }

    private func checkSameMaxBits(other: BitSet): Unit {
        if (other.limit != limit) {
            throw IllegalArgumentException("BitSet maxBits mismatch: ${limit} vs ${other.limit}")
        }
    }

    internal func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
        hasIter = false
    }
}
