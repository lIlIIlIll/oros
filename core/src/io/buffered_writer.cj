package oros.io

import oros.bytes.ByteView

// Owned-target wrapper for the Linux prototype's public drain/close contract.
public class BufferedWriter <: Resource {
    private let writeTo: (ByteView) -> Int64
    private let flushTo: () -> Unit
    private let closeTo: () -> Unit
    private let capacity: Int64
    private let pending: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0
    private var closed = false

    public init(writeTo: (ByteView) -> Int64, flushTo: () -> Unit, closeTo: () -> Unit, capacity!: Int64 = 8192) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.writeTo = writeTo
        this.flushTo = flushTo
        this.closeTo = closeTo
        this.capacity = capacity
        this.pending = Array<Byte>(capacity, repeat: 0)
    }

    public prop bufferedBytes: Int64 {
        get() { if (closed) { 0 } else { end - begin } }
    }

    public func isClosed(): Bool { closed }

    public func write(source: ByteView): Int64 {
        checkOpen()
        if (source.size == 0) { return 0 }
        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (end == capacity) { drain() }
            var room = capacity - end
            if (room > source.size - accepted) { room = source.size - accepted }
            var i: Int64 = 0
            while (i < room) {
                pending[end + i] = source[accepted + i]
                i++
            }
            end += room
            accepted += room
        }
        accepted
    }

    public func flush(): Unit {
        checkOpen()
        drain()
        flushTo()
    }

    // Close never stops at the first failure: pending is released, the owned
    // target is released exactly once, and one result is published. A program
    // exception (from the drain itself or from the release) outranks an I/O
    // failure; among I/O failures the drain's comes first.
    public func close(): Unit {
        if (closed) { return }
        var drainFailure: Option<IOException> = None
        var releaseFailure: Option<IOException> = None
        var program: Option<Exception> = None
        var error: Option<Error> = None
        try {
            flush()
        } catch (e: IOException) {
            drainFailure = Some(e)
        } catch (e: Exception) {
            program = Some(e)
        } catch (e: Error) {
            error = Some(e)
        }
        try {
            closeTo()
        } catch (e: IOException) {
            releaseFailure = Some(e)
        } catch (e: Exception) {
            if (program.isNone() && error.isNone()) { program = Some(e) }
        } catch (e: Error) {
            if (program.isNone() && error.isNone()) { error = Some(e) }
        }
        closed = true
        begin = 0
        end = 0
        if (let Some(e) <- program) { throw e }
        if (let Some(e) <- error) { throw e }
        if (let Some(e) <- drainFailure) { throw e }
        if (let Some(e) <- releaseFailure) { throw e }
    }

    private func checkOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func drain(): Unit {
        while (begin < end) {
            var written: Int64 = 0
            try {
                written = writeTo(ByteView(pending).slice(begin, end - begin))
            } catch (e: IOException) {
                if (e.transferred > 0 && e.transferred <= end - begin) { begin += e.transferred }
                throw e
            }
            if (written <= 0) { throw IOException(IOErrorKind.Other, 0) }
            begin += written
        }
        begin = 0
        end = 0
    }
}
