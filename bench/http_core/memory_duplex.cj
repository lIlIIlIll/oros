/*
 * Bounded in-memory duplex shared by the opt-in Oros HTTP benchmark workloads
 * (M5-030 streaming H1 and M6-020 multiplexed H2).
 *
 * Shape: two real Oros pipes, one per direction, each with an exact capacity,
 * plus one write cap per direction applied before a byte enters the pipe. That
 * is the interface and workload of Wirestack's `MemoryTransport`
 * (`src/internal/transport/memory_transport.cj` at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea: two byte pipes, `maxChunk` per
 * write), not its byte-list FIFO implementation. Both directions run on one
 * real `SystemClock`.
 *
 * Ownership stays with the fixture: HTTP receives a `Borrowed` duplex, and
 * `HttpMemoryDuplexTerminal` owns each side's two endpoints, so a workload
 * retires them in its own scope, outside any timed section.
 *
 * Staging: this file is only compiled as an opt-in `oros.http` test. Copy it to
 * `src/core/src/http/memory_duplex_test.cj` in the frozen build copy; it is not
 * part of the ordinary Daily test inputs. Nothing here widens the public API:
 * the workload-facing declarations are package-internal and only exist in the
 * staged test build.
 */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, DirectWriteShutdown, DirectWriter, IOOptions,
    pipeDirectOnClock}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/*
 * One direction's bounded write side. A call accepts at most `maximumWrite`
 * bytes and reports the accepted prefix, exactly as the upstream memory
 * transport's `maxChunk` does; the HTTP head and body writers loop until every
 * byte is accepted, so this cap, not the pipe capacity, bounds one transport
 * call. Writes to one duplex direction are serialized by the protocol (one
 * message at a time on HTTP/1, one scheduler on HTTP/2), so `largest` needs no
 * lock and is read only after the peer task is joined.
 */
@When[test]
class HttpMemoryBoundedWriter <: DirectWriter & DirectWriteShutdown {
    private let inner: DirectPipeWriter
    private let maximumWrite: Int64
    private var largest: Int64 = 0

    init(inner: DirectPipeWriter, maximumWrite: Int64) {
        if (maximumWrite <= 0) {
            throw IllegalArgumentException("A bounded memory write cap must be positive")
        }
        this.inner = inner
        this.maximumWrite = maximumWrite
    }

    public prop clock: Clock {
        get() { inner.clock }
    }

    /* The largest count one call accepted; a workload uses it to prove the cap
     * was applied rather than merely configured. */
    prop largestAcceptedWrite: Int64 {
        get() { largest }
    }

    /* Ends this direction only; the peer drains what was published, then sees EOF. */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        inner.shutdownWrite(options: options)
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        let bounded = if (source.size <= maximumWrite) { source } else { source.slice(0, maximumWrite) }
        let accepted = inner.write(bounded, options: options)
        if (accepted > largest) { largest = accepted }
        accepted
    }
}

/*
 * Scoped shutdown for one side of the pair: its own read direction and its own
 * write direction. HTTP is given the duplex as `Borrowed`, so this is the only
 * owner that can retire these endpoints.
 */
@When[test]
class HttpMemoryDuplexTerminal <: DirectResource {
    private let reader: DirectPipeReader
    private let writer: DirectPipeWriter
    private var retired = false

    init(reader: DirectPipeReader, writer: DirectPipeWriter) {
        this.reader = reader
        this.writer = writer
    }

    public prop clock: Clock {
        get() { reader.clock }
    }

    /* True once this side performed its own retirement, whatever its fate. */
    prop isRetired: Bool {
        get() { retired }
    }

    /* Normal retirement: end the write direction so the peer can drain what was
     * published and then observe EOF, then release the read direction. */
    public func close(options!: IOOptions = IOOptions()): Unit { retire(options, false) }

    public func abort(): Unit { retire(IOOptions(), true) }

    /* Both endpoints are always attempted; the first failure is rethrown. */
    private func retire(options: IOOptions, aborting: Bool): Unit {
        if (retired) { return }
        var failure: ?Exception = None
        var fatal: ?Error = None
        try {
            if (aborting) { writer.abort() } else { writer.close(options: options) }
        } catch (error: Exception) { failure = Some(error) }
          catch (error: Error) { fatal = Some(error) }
        try {
            if (aborting) { reader.abort() } else { reader.close(options: options) }
        } catch (error: Exception) {
            if (failure.isNone()) { failure = Some(error) }
        } catch (error: Error) {
            if (fatal.isNone()) { fatal = Some(error) }
        }
        retired = true
        match (fatal) {
            case Some(error) => throw error
            case None => ()
        }
        match (failure) {
            case Some(error) => throw error
            case None => ()
        }
    }

    public func isClosed(): Bool {
        reader.isClosed() && writer.isClosed()
    }
}

/* The terminal this side owns, for a workload that must retire its endpoints. */
@When[test]
func memoryTerminalOf(duplex: HttpDuplex): HttpMemoryDuplexTerminal {
    match (duplex.resource as HttpMemoryDuplexTerminal) {
        case Some(value) => value
        case None => throw IllegalStateException("The duplex terminal is not the bounded memory fixture's")
    }
}

/* The bounded writer this side was handed, for the cap witness. */
@When[test]
func memoryWriterOf(duplex: HttpDuplex): HttpMemoryBoundedWriter {
    match (duplex.writer as HttpMemoryBoundedWriter) {
        case Some(value) => value
        case None => throw IllegalStateException("The duplex writer is not the bounded memory fixture's")
    }
}

/*
 * The shared fixture. Two pipes, one per direction, both on one real clock;
 * each returned duplex reads its own side and writes through its own bounded
 * cap. The first duplex is the left/client side and the second the
 * right/server side: what the left writes is what the right reads, and the
 * reverse.
 *
 * The caller owns the returned terminals and must retire both sides inside a
 * task scope; nothing here outlives that owner.
 */
@When[test]
func benchmarkMemoryDuplex(capacity: Int64, maximumWrite: Int64): (HttpDuplex, HttpDuplex) {
    if (capacity <= 0) { throw IllegalArgumentException("A memory duplex capacity must be positive") }
    if (maximumWrite <= 0) { throw IllegalArgumentException("A memory duplex write cap must be positive") }
    let clock = SystemClock()
    let (leftRead, rightWrite) = pipeDirectOnClock(capacity, clock)
    let (rightRead, leftWrite) = pipeDirectOnClock(capacity, clock)
    let left = HttpDuplex(leftRead, HttpMemoryBoundedWriter(leftWrite, maximumWrite),
        HttpMemoryDuplexTerminal(leftRead, leftWrite))
    let right = HttpDuplex(rightRead, HttpMemoryBoundedWriter(rightWrite, maximumWrite),
        HttpMemoryDuplexTerminal(rightRead, rightWrite))
    (left, right)
}

/* Package-internal (staged test build only): shared by both workloads.
 * Fills `destination` from the peer or fails: a short read is not a result. */
@When[test]
func readExactly(duplex: HttpDuplex, count: Int64): Array<Byte> {
    let destination = Array<Byte>(count, repeat: 0)
    var received: Int64 = 0
    while (received < count) {
        let target = if (received == 0) { destination } else { destination.slice(received, count - received) }
        let count0 = duplex.reader.read(target, options: IOOptions())
        if (count0 <= 0) {
            throw IllegalStateException("The peer ended after ${received} of ${count} bytes")
        }
        received += count0
    }
    destination
}

/* Byte-exact comparison against an expected span; a wrong byte names itself. */
@When[test]
func expectBytes(what: String, actual: Array<Byte>, expected: ByteView): Unit {
    if (actual.size != expected.size) { throw IllegalStateException("${what} length ${actual.size} != ${expected.size}") }
    for (index in 0..actual.size) {
        if (actual[index] != expected[index]) {
            throw IllegalStateException("${what} byte ${index} is ${actual[index]}, not ${expected[index]}")
        }
    }
}

/* Writes a whole span through the bounded writer; the cap decides each piece. */
@When[test]
func writeAllBounded(duplex: HttpDuplex, source: ByteView): Int64 {
    var done: Int64 = 0
    while (done < source.size) {
        let accepted = duplex.writer.write(source.slice(done, source.size - done), options: IOOptions())
        if (accepted <= 0) { throw IllegalStateException("A bounded write accepted ${accepted}") }
        done += accepted
    }
    done
}

/* ---- opt-in test: the fixture contract, not a workload ---- */

@When[test]
@Test
@Tag[Performance]
class HttpMemoryDuplexTest {
    /* Both directions share one clock and their own state: a pattern written in
     * cap-sized pieces is drained byte-exactly, each direction stays inside its
     * bounds, and normal retirement commits EOF to the peer. */
    @TestCase
    func eachDirectionCarriesItsPatternWithinBothBoundsAndRetiresToEof(): Unit {
        let capacity: Int64 = 64 * 1024
        let maximumWrite: Int64 = 16 * 1024
        let total: Int64 = 64 * 1024
        let (left, right) = benchmarkMemoryDuplex(capacity, maximumWrite)
        let leftTerminal = memoryTerminalOf(left)
        let rightTerminal = memoryTerminalOf(right)
        let leftWriter = memoryWriterOf(left)
        let rightWriter = memoryWriterOf(right)
        spawnScoped { =>
            try {
                let peer = spawnScoped { => drainPattern(right, capacity) }
                let sent = writePattern(left, maximumWrite, total)
                leftTerminal.close()
                let (received, peerSum) = peer.await()
                if (received != total || peerSum != sent) {
                    throw IllegalStateException("Peer saw ${received}/${peerSum}, not ${total}/${sent}")
                }
                if (leftWriter.largestAcceptedWrite != maximumWrite) {
                    throw IllegalStateException("The write cap was not applied")
                }
                if (!leftTerminal.isRetired || !leftTerminal.isClosed()) {
                    throw IllegalStateException("Normal retirement did not close both owned endpoints")
                }
                if (rightWriter.largestAcceptedWrite != 0) {
                    throw IllegalStateException("The unused direction moved bytes")
                }
            } finally {
                try { rightTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
                try { leftTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
            }
        }.await()
    }

    @TestCase
    func aViewLongerThanTheCapPublishesOnlyItsPrefixAndPreservesTheSuffix(): Unit {
        let capacity: Int64 = 64 * 1024
        let maximumWrite: Int64 = 16 * 1024
        let (left, right) = benchmarkMemoryDuplex(capacity, maximumWrite)
        let leftTerminal = memoryTerminalOf(left)
        let rightTerminal = memoryTerminalOf(right)
        let writer = memoryWriterOf(left)
        let total = capacity + 7
        let view = Array<Byte>(total, repeat: 0)
        for (index in 0..total) { view[index] = UInt8((index * 7 + 3) & 255) }
        spawnScoped { =>
            try {
                let accepted = left.writer.write(ByteView(view), options: IOOptions())
                if (accepted != maximumWrite) {
                    throw IllegalStateException("One over-cap write accepted ${accepted}, not ${maximumWrite}")
                }
                /* Only the declared prefix may have entered the pipe. */
                expectBytes("published prefix", readExactly(right, accepted), ByteView(view).slice(0, accepted))
                /* The untouched suffix is still the caller's bytes and survives. */
                let suffix = ByteView(view).slice(accepted, total - accepted)
                if (writeAllBounded(left, suffix) != suffix.size) {
                    throw IllegalStateException("The suffix was not published completely")
                }
                expectBytes("preserved suffix", readExactly(right, suffix.size), suffix)
                if (writer.largestAcceptedWrite != maximumWrite) {
                    throw IllegalStateException("The write cap was not applied")
                }
                leftTerminal.close()
                /* Nothing beyond the two published spans entered the pipe. */
                if (right.reader.read(Array<Byte>(1, repeat: 0), options: IOOptions()) != 0) {
                    throw IllegalStateException("The pipe carried bytes beyond the published spans")
                }
            } finally {
                try { rightTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
                try { leftTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
            }
        }.await()
    }
}

/* Writes `total` pattern bytes in cap-sized pieces; returns their sum. */
@When[test]
private func writePattern(duplex: HttpDuplex, maximumWrite: Int64, total: Int64): Int64 {
    let piece = Array<Byte>(maximumWrite, repeat: 0)
    var sent: Int64 = 0
    var sum: Int64 = 0
    while (sent < total) {
        let count = min(maximumWrite, total - sent)
        for (index in 0..count) { piece[index] = UInt8((sent + index) & 255) }
        let accepted = duplex.writer.write(ByteView(piece).slice(0, count), options: IOOptions())
        if (accepted <= 0 || accepted > count) {
            throw IllegalStateException("A bounded write accepted ${accepted} of ${count}")
        }
        for (index in 0..accepted) { sum += Int64(piece[index]) }
        sent += accepted
    }
    sum
}

/* Drains the peer to the committed end and checks every byte's position. */
@When[test]
private func drainPattern(duplex: HttpDuplex, capacity: Int64): (Int64, Int64) {
    let inbound = Array<Byte>(capacity, repeat: 0)
    var received: Int64 = 0
    var checksum: Int64 = 0
    while (true) {
        let count = duplex.reader.read(inbound, options: IOOptions())
        if (count == 0) { break }
        for (index in 0..count) {
            if (inbound[index] != UInt8((received + index) & 255)) {
                throw IllegalStateException("Byte ${received + index} differs on the wire")
            }
            checksum += Int64(inbound[index])
        }
        received += count
    }
    (received, checksum)
}
