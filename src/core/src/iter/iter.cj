package oros.iter

import std.collection.ArrayList

/*
 * Pull-based iteration over the standard collection protocol. `Cursor` is a
 * deliberate subset of std's `Iterator`: `next()` returning `None` is terminal,
 * which keeps "finished" out of the yielded value type.
 */
public interface Cursor<T> {
    func next(): Option<T>
}

/* Adapts any std iterator so the combinators below accept std collections. */
public class FromStd<T> <: Cursor<T> {
    private let inner: Iterator<T>

    public init(inner: Iterator<T>) { this.inner = inner }

    public func next(): Option<T> { inner.next() }
}

public func cursor<T>(items: Array<T>): Cursor<T> { FromStd<T>(items.iterator()) }

public func cursor<T>(items: ArrayList<T>): Cursor<T> { FromStd<T>(items.iterator()) }

/* Materializes a cursor. Bounded only by the source, like std's collect. */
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

/* Applies a pure function per element; lazily. */
public class MapCursor<T, R> <: Cursor<R> {
    private let source: Cursor<T>
    private let transform: (T) -> R

    public init(source: Cursor<T>, transform: (T) -> R) {
        this.source = source
        this.transform = transform
    }

    public func next(): Option<R> {
        match (source.next()) {
            case Some(value) => Some(transform(value))
            case None => None
        }
    }
}

public func map<T, R>(source: Cursor<T>, transform: (T) -> R): Cursor<R> {
    MapCursor<T, R>(source, transform)
}

/* Keeps elements matching a pure predicate; lazily. */
public class FilterCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private let keep: (T) -> Bool

    public init(source: Cursor<T>, keep: (T) -> Bool) {
        this.source = source
        this.keep = keep
    }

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

public func filter<T>(source: Cursor<T>, keep: (T) -> Bool): Cursor<T> {
    FilterCursor<T>(source, keep)
}

/* Yields the first `limit` elements and then stops pulling the source. */
public class TakeCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private var left: Int64

    public init(source: Cursor<T>, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("negative take limit") }
        this.source = source
        this.left = limit
    }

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

public func take<T>(source: Cursor<T>, limit: Int64): Cursor<T> { TakeCursor<T>(source, limit) }

/* Skips a prefix, then yields the rest; the source is pulled once per skip. */
public class SkipCursor<T> <: Cursor<T> {
    private let source: Cursor<T>
    private var pending: Int64

    public init(source: Cursor<T>, count: Int64) {
        if (count < 0) { throw IllegalArgumentException("negative skip") }
        this.source = source
        this.pending = count
    }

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

public func skip<T>(source: Cursor<T>, count: Int64): Cursor<T> { SkipCursor<T>(source, count) }

/* Concatenates cursors in order; each is drained before the next starts. */
public class ChainCursor<T> <: Cursor<T> {
    private let parts: Array<Cursor<T>>
    private var index: Int64 = 0

    public init(parts: Array<Cursor<T>>) { this.parts = parts }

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

public func chain<T>(parts: Array<Cursor<T>>): Cursor<T> { ChainCursor<T>(parts) }

/* Yields (index, value) pairs starting at zero. */
public struct Indexed<T> {
    public let index: Int64
    public let value: T

    public init(index: Int64, value: T) {
        this.index = index
        this.value = value
    }
}

public class IndexedCursor<T> <: Cursor<Indexed<T>> {
    private let source: Cursor<T>
    private var index: Int64 = 0

    public init(source: Cursor<T>) { this.source = source }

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

public func indexed<T>(source: Cursor<T>): Cursor<Indexed<T>> { IndexedCursor<T>(source) }
