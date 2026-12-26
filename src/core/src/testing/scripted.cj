package oros.testing

import oros.bytes.ByteView
import oros.io.{BufferedRead, IOException, IOErrorKind, Writer}
import std.collection.ArrayList
import std.sync.Monitor

/*
 * `Emit` supplies explicit bytes. `Fail(kind, n)` models a failed fill with
 * n zero-valued fixture bytes; the buffered reader delivers them before its
 * zero-progress error. The original fill count remains in that error's cause.
 */
public enum Step {
    | Emit(Array<Byte>)
    | Fail(IOErrorKind, Int64)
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
    private var failureBlock: Option<Array<Byte>> = None
    private var failureBytesLeft: Int64 = 0

    public init(steps: Array<Step>, chunk!: Int64 = Int64.Max) {
        if (chunk <= 0) { throw IllegalArgumentException("Chunk must be positive") }
        this.steps = ArrayList<Step>()
        for (step in steps) {
            if (let Step.Fail(_, count) <- step) {
                if (count < 0) { throw IllegalArgumentException("Negative scripted failure prefix") }
            }
            this.steps.add(step)
        }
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
            if (current.isNone() && !advance()) { takeDeferred(); return ByteView.empty }
            let pending = current.getOrThrow()
            ByteView(pending).slice(offset, pending.size - offset)
        }
    }

    public func consume(count: Int64): Unit {
        synchronized(gate) {
            if (current.isNone()) {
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
            if (let Some(bytes) <- current) { return readCurrentByte(bytes) }
            if (!advance()) { takeDeferred(); return None }
            readCurrentByte(current.getOrThrow())
        }
        /* `advance` inside the lock does not call out, so no user code runs here. */
    }

    private func readCurrentByte(pending: Array<Byte>): Option<Byte> {
        let value = ByteView(pending).byteAt(offset)
        offset++
        consumed++
        if (offset == pending.size) { current = None; offset = 0 }
        value
    }

    public func read(destination: Array<Byte>): Int64 {
        synchronized(gate) {
            if (destination.size == 0) { return 0 }
            /* `chunk` caps this whole call, so one read is one short transfer. */
            let limit = if (destination.size < chunk) { destination.size } else { chunk }
            var written: Int64 = 0
            while (written < limit) {
                if (current.isNone() && !advance()) {
                    if (written == 0) { takeDeferred() }
                    break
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

    /* Loads one bounded interval. Only callers know whether this read already
     * delivered bytes; a past call never determines when an error is reported. */
    private func advance(): Bool {
        while (!finished || failureBytesLeft != 0) {
            if (failureBytesLeft > 0) {
                let block = failureBlock.getOrThrow()
                let count = min(failureBytesLeft, block.size)
                failureBytesLeft -= count
                current = Some(if (count == block.size) { block } else { block.slice(0, count) })
                if (failureBytesLeft == 0) { failureBlock = None }
                offset = 0
                return true
            }
            if (next == steps.size) { finished = true; return false }
            let step = steps[next]
            next++
            match (step) {
                case Emit(bytes) =>
                    if (bytes.size != 0) { current = Some(bytes.clone()); offset = 0; return true }
                case Fail(kind, count) =>
                    let error = IOException(kind, count)
                    if (count > 0) {
                        failureBlock = Some(Array<Byte>(min(count, 4096), repeat: 0))
                        failureBytesLeft = count
                        deferred = Some(IOException(kind, 0, causes: [error]))
                    } else {
                        deferred = Some(error)
                    }
                    finished = true
                case Eof => finished = true
            }
        }
        false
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
    private let failKind: IOErrorKind
    private let log = ArrayList<Byte>()
    private var accepted: Int64 = 0

    public init(perCall!: Int64 = Int64.Max, failAt!: Int64 = Int64.Max, failKind!: IOErrorKind = IOErrorKind.Other) {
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
