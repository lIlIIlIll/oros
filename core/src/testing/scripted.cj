package oros.testing

import oros.bytes.ByteView
import oros.io.{BufferedRead, IOException, IOErrorKind, Writer}
import std.collection.ArrayList
import std.sync.Monitor

/*
 * One scripted step. `Emit` produces bytes, `Fail` reports an exact transferred
 * prefix before failing, and `Eof` ends the source. A script is consumed in
 * order; reading past its end observes EOF.
 */
public enum Step {
    | Emit(Array<Byte>)
    | Fail(Int32, Int64)
    | Eof
}

/*
 * Deterministic source for short transfers, exact failure progress and EOF.
 * It implements `BufferedRead`, so it can drive text and tool code directly.
 * `Emit` steps optionally cap how much one `read` returns, which is how short
 * reads are produced without relying on scheduling.
 */
public class ScriptedReader <: BufferedRead {
    private let gate = Monitor()
    private let steps: ArrayList<Step>
    private var next: Int64 = 0
    /* Bytes of the current Emit step already delivered. */
    private var offset: Int64 = 0
    private var current: Option<Array<Byte>> = None
    private var finished = false
    private let chunk: Int64
    private var consumed: Int64 = 0
    /*
     * A failure observed while this call already produced bytes. It is reported
     * on the next call, matching the buffered-read "data first, error later"
     * ordering rather than throwing away the prefix.
     */
    private var deferred: Option<IOException> = None
    /* Set while a read call has already copied bytes from this script. */
    private var deliveredThisCall = false

    public init(steps: Array<Step>, chunk!: Int64 = Int64.Max) {
        if (chunk <= 0) { throw IllegalArgumentException("Chunk must be positive") }
        this.steps = ArrayList<Step>()
        for (step in steps) { this.steps.add(step) }
        this.chunk = chunk
    }

    /* Total bytes actually delivered to callers. */
    public prop bytesConsumed: Int64 {
        get() { synchronized(gate) { consumed } }
    }

    public prop position: Int64 {
        get() { synchronized(gate) { consumed } }
    }

    /* Reports a held failure once no data is left, then clears it. */
    private func takeDeferred(): Unit {
        if (let Some(error) <- deferred) {
            deferred = None
            throw error
        }
    }

    public func peek(): ByteView {
        synchronized(gate) {
            if (current.isNone()) { takeDeferred() }
            if (finished || current.isNone()) { return ByteView.empty }
            let pending = current.getOrThrow()
            ByteView(pending).slice(offset, pending.size - offset)
        }
    }

    public func consume(count: Int64): Unit {
        synchronized(gate) {
            if (finished || current.isNone()) {
                if (count != 0) { throw IllegalArgumentException("Nothing to consume") }
                return
            }
            let pending = current.getOrThrow()
            let available = pending.size - offset
            if (count < 0 || count > available) {
                throw IllegalArgumentException("Consume past the exposed interval")
            }
            offset += count
            consumed += count
            if (offset == pending.size) { current = None; offset = 0 }
        }
    }

    public func readByte(): Option<Byte> {
        synchronized (gate) {
            if (current.isNone()) { takeDeferred() }
            if (finished) { return None }
            if (current.isNone() && !advance()) { return None }
            let pending = current.getOrThrow()
            let value = pending[offset]
            offset++
            consumed++
            if (offset == pending.size) { current = None; offset = 0 }
            Some(value)
        }
        /* `advance` inside the lock does not call out, so no user code runs here. */
    }

    public func read(destination: Array<Byte>): Int64 {
        synchronized(gate) {
            if (destination.size == 0) { return 0 }
            if (current.isNone()) { takeDeferred() }
            if (finished) { return 0 }
            /* `chunk` caps this whole call, so one read is one short transfer. */
            let limit = if (destination.size < chunk) { destination.size } else { chunk }
            var written: Int64 = 0
            while (written < limit) {
                if (current.isNone()) {
                    deliveredThisCall = written > 0
                    if (!advance()) { deliveredThisCall = false; break }
                }
                let pending = current.getOrThrow()
                let available = pending.size - offset
                var take = limit - written
                if (take > available) { take = available }
                for (i in 0..take) { destination[written + i] = pending[offset + i] }
                written += take
                offset += take
                consumed += take
                if (offset == pending.size) { current = None; offset = 0 }
            }
            written
        }
    }

    /* Loads the next Emit step, or reports the scripted failure. Called under gate. */
    private func advance(): Bool {
        if (finished || next >= steps.size) {
            finished = true
            return false
        }
        match (steps[next]) {
            case Emit(bytes) =>
                next++
                if (bytes.size == 0) { return advance() }
                current = Some(bytes.clone())
                offset = 0
                true
            case Fail(kind, transferred) =>
                next++
                finished = true
                let error = IOException(kind, "Scripted failure", transferred: transferred)
                /*
                 * Reached only when the current read already produced bytes in
                 * this call; the prefix is real, so the error waits one call.
                 */
                if (deliveredThisCall) {
                    deferred = Some(error)
                    return false
                }
                throw error
            case Eof =>
                next++
                finished = true
                false
        }
    }
}

/*
 * Records accepted bytes and can accept only a prefix per call, or fail with an
 * exact transferred count. `accepted` is the authoritative log of what the
 * caller successfully handed over.
 */
public class ScriptedWriter <: Writer {
    private let gate = Monitor()
    private let perCall: Int64
    private let failAt: Int64
    private let failKind: Int32
    private let log = ArrayList<Byte>()
    private var accepted: Int64 = 0

    public init(perCall!: Int64 = Int64.Max, failAt!: Int64 = Int64.Max, failKind!: Int32 = IOErrorKind.Other) {
        if (perCall <= 0) { throw IllegalArgumentException("perCall must be positive") }
        if (failAt < 0) { throw IllegalArgumentException("Negative failure point") }
        this.perCall = perCall
        this.failAt = failAt
        this.failKind = failKind
    }

    public prop bytesAccepted: Int64 {
        get() { synchronized(gate) { accepted } }
    }

    public func toArray(): Array<Byte> {
        synchronized(gate) {
            let copy = Array<Byte>(log.size, repeat: 0)
            for (i in 0..log.size) { copy[i] = log[i] }
            copy
        }
    }

    public func write(source: ByteView): Int64 {
        synchronized(gate) {
            if (source.size == 0) { return 0 }
            if (accepted >= failAt) {
                throw IOException(failKind, "Scripted write failure", transferred: 0)
            }
            var room = perCall
            let untilFailure = failAt - accepted
            if (untilFailure < room) { room = untilFailure }
            var take = source.size
            if (take > room) { take = room }
            for (i in 0..take) { log.add(source[i]) }
            accepted += take
            if (accepted >= failAt) {
                throw IOException(failKind, "Scripted write failure", transferred: take)
            }
            take
        }
    }
}
