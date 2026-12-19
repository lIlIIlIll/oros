package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import std.io.{InputStream, OutputStream}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class StandardInputFixture <: InputStream {
    private let script: Array<Int64>
    private let bytes: Array<Byte>
    private let failure: ?IOException
    private var turn: Int64 = 0
    private var position: Int64 = 0
    var calls: Int64 = 0

    init(script: Array<Int64>, bytes: Array<Byte>, failure!: ?IOException = None) {
        this.script = script
        this.bytes = bytes
        this.failure = failure
    }

    public func read(destination: Array<Byte>): Int64 {
        calls++
        if (turn < script.size) {
            let scripted = script[turn]
            turn++
            if (scripted < 0) {
                if (let Some(error) <- failure) { throw error }
                return scripted
            }
            if (scripted > destination.size) { return scripted }
            return copy(destination, min(scripted, bytes.size - position))
        }
        let count = min(destination.size, bytes.size - position)
        copy(destination, count)
    }

    private func copy(destination: Array<Byte>, count: Int64): Int64 {
        for (i in 0..count) { destination[i] = bytes[position + i] }
        position += count
        count
    }
}

@When[test]
private class StandardOutputFixture <: Writer & Flusher {
    let accepted = MemoryStream()
    let failAfter: Int64
    let flushFailure: ?IOException
    var writes: Int64 = 0
    var flushes: Int64 = 0

    init(failAfter!: Int64 = Int64.Max, flushFailure!: ?IOException = None) {
        this.failAfter = failAfter
        this.flushFailure = flushFailure
    }

    public func write(source: ByteView): Int64 {
        writes++
        if (accepted.length >= failAfter) { return 0 }
        let count = min(source.size, 2)
        if (accepted.length + count > failAfter) {
            let taken = failAfter - accepted.length
            accepted.write(source.slice(0, taken))
            throw IOException(IOErrorKind.BrokenPipe, "partial", transferred: taken)
        }
        accepted.write(source.slice(0, count))
        count
    }

    public func flush(): Unit {
        flushes++
        if (let Some(error) <- flushFailure) { throw error }
    }
}

@When[test]
@Test
func standardInputBoundsAndPreservesFailureIdentity(): Unit {
    let exact = StandardInputFixture([], [0x61, 0x62, 0x63])
    @Expect(readStreamToEnd(exact, maxBytes: 3), [0x61u8, 0x62u8, 0x63u8])
    let source = StandardInputFixture([], [0x61, 0x62, 0x63, 0x64, 0x5a])
    let over = @AssertThrows[IOException](readStreamToEnd(source, maxBytes: 3))
    @Expect(over.kind, IOErrorKind.LimitExceeded)
    @Expect(over.transferred, 4)
    let tail = Array<Byte>(1, repeat: 0)
    @Expect(source.read(tail), 1)
    @Expect(tail[0], 0x5au8)
    let short = StandardInputFixture([1, 1, 0], [0x78, 0x79])
    @Expect(readStreamToEnd(short, maxBytes: 3), [0x78u8, 0x79u8])
    @Expect(readStreamToEnd(StandardInputFixture([], []), maxBytes: 0).size, 0)
    let zeroOver = @AssertThrows[IOException](readStreamToEnd(StandardInputFixture([], [0x61]), maxBytes: 0))
    @Expect(zeroOver.kind, IOErrorKind.LimitExceeded)
    @Expect(zeroOver.transferred, 1)

    let original = IOException(IOErrorKind.Other, "original")
    let failed = StandardInputFixture([-1], [], failure: original)
    let thrown = @AssertThrows[IOException](readStreamToEnd(failed, maxBytes: 5))
    @Expect(refEq(thrown, original))
    @Expect(thrown.transferred, 0)
    let negative = StandardInputFixture([], [], failure: original)
    @ExpectThrows[IllegalArgumentException](readStreamToEnd(negative, maxBytes: -1))
    @Expect(negative.calls, 0)
    for (count in [-1, 7]) {
        let illegal = StandardInputFixture([count], [0x78])
        @ExpectThrows[IllegalStateException](readStreamToEnd(illegal, maxBytes: 5))
    }
}

@When[test]
@Test
func standardOutputCompletesWholeWritesAndForwardsFlush(): Unit {
    let short = StandardOutputFixture()
    let output: OutputStream = asOutputStream(short)
    let source: Array<Byte> = [0x61, 0x62, 0x63, 0x64, 0x65]
    output.write(source)
    @Expect(short.accepted.toArray(), [0x61u8, 0x62u8, 0x63u8, 0x64u8, 0x65u8])
    @Expect(short.writes, 3)
    @Expect(short.flushes, 0)
    output.flush()
    @Expect(short.flushes, 1)

    let zero = StandardOutputFixture(failAfter: 2)
    let zeroError = @AssertThrows[IOException](asOutputStream(zero).write(source))
    @Expect(zeroError.kind, IOErrorKind.WriteZero)
    @Expect(zeroError.transferred, 2)
    @Expect(zero.accepted.toArray(), "ab".toArray())
    let failing = StandardOutputFixture(failAfter: 3)
    let partial = @AssertThrows[IOException](asOutputStream(failing).write(source))
    @Expect(partial.kind, IOErrorKind.BrokenPipe)
    @Expect(partial.transferred, 3)
    @Expect(failing.accepted.toArray(), "abc".toArray())

    let failedFlush = IOException(IOErrorKind.Other, "flush failed")
    let flushing = StandardOutputFixture(flushFailure: failedFlush)
    let flushed: OutputStream = asOutputStream(flushing)
    flushed.write([0x61, 0x62])
    let flushError = @AssertThrows[IOException](flushed.flush())
    @Expect(refEq(flushError, failedFlush))
    @Expect(flushing.accepted.toArray(), [0x61u8, 0x62u8])
    @Expect(flushing.flushes, 1)
}
