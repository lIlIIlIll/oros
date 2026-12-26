// Ported from Wirestack src/internal/transport/transport_test.cj, d496a242 (Apache-2.0).
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectReader, DirectWriter, IOErrorKind, IOException, IOOptions, readExactDirect, readToEndDirect, writeAllDirect}
import oros.time.Clock
import std.unittest.*
import std.unittest.testmacro.*

private class TransferEndpoint <: DirectReader & DirectWriter {
    let time: Clock
    let input: (Array<Byte>) -> Int64
    let output: (ByteView) -> Int64
    var reads = 0
    var writes = 0
    init(time: Clock, input: (Array<Byte>) -> Int64, output: (ByteView) -> Int64) {
        this.time = time; this.input = input; this.output = output
    }
    public prop clock: Clock { get() { time } }
    public func read(target: Array<Byte>, options!: IOOptions): Int64 { reads++; input(target) }
    public func write(view: ByteView, options!: IOOptions): Int64 { writes++; output(view) }
}

@Test
func exactTransferHonoursOffsetShortCountsAndEmptyWithoutIo(): Unit {
    spawnScoped {
        let reader = ScriptedReader([Step.Emit([3, 1, 4, 1, 5]), Step.Eof], chunk: 2)
        let writer = ScriptedWriter(perCall: 2)
        let ep = TransferEndpoint(ManualClock(), { target => reader.read(target) }, { view => writer.write(view) })
        let buf = Array<Byte>(7, repeat: 0xa5)
        writeAllDirect(ep, ByteView.empty); readExactDirect(ep, buf[..0])
        @Expect(ep.reads, 0); @Expect(ep.writes, 0)
        readExactDirect(ep, buf[1..6]); writeAllDirect(ep, ByteView(buf).slice(1, 5))
        @Expect(buf, [0xa5u8, 3u8, 1u8, 4u8, 1u8, 5u8, 0xa5u8]); @Expect(ep.reads, 3); @Expect(ep.writes, 3)
        @Expect(writer.toArray(), buf[1..6])
    }.await()
}

// Adapted from Wirestack src/internal/transport/scripted_transport_test.cj
// at d496a242 (Apache-2.0). The Oros endpoints have independent scripts.
@Test
func shortReadAndWriteStepsAreConsumedInOrder(): Unit {
    let input = ScriptedReader([Step.Emit([4u8, 5u8]), Step.Eof], chunk: 1)
    let output = ScriptedWriter(perCall: 2)
    let bytes = [0u8, 0u8]
    @Expect(input.read(bytes), 1)
    @Expect(bytes, [4u8, 0u8])
    @Expect(input.read(bytes[1..]), 1)
    @Expect(bytes, [4u8, 5u8])
    @Expect(input.read(bytes), 0)
    @Expect(output.write(ByteView([1u8, 2u8, 3u8])), 2)
    @Expect(output.write(ByteView([3u8])), 1)
    @Expect(output.toArray(), [1u8, 2u8, 3u8])
}

@Test
func emptyIoDoesNotConsumeScriptAndEofIsExplicit(): Unit {
    let input = ScriptedReader([Step.Emit([7u8]), Step.Eof])
    let output = ScriptedWriter(perCall: 1, failAt: 1)
    @Expect(input.read(Array<Byte>()), 0)
    @Expect(output.write(ByteView.empty), 0)
    @Expect(input.bytesConsumed, 0)
    @Expect(output.bytesAccepted, 0)
    @Expect(input.readByte(), Some(7u8))
    @Expect(input.readByte(), None<Byte>)
    let failure = @AssertThrows[IOException](output.write(ByteView([9u8, 10u8])))
    @Expect(failure.transferred, 1)
    @Expect(output.toArray(), [9u8])
}

@Test
func invalidScriptBoundsFailBeforeAnyTransfer(): Unit {
    let _ = @AssertThrows[IllegalArgumentException](ScriptedReader([Step.Eof], chunk: 0))
    let _ = @AssertThrows[IllegalArgumentException](ScriptedReader([Step.Fail(IOErrorKind.Other, -1)]))
    let _ = @AssertThrows[IllegalArgumentException](ScriptedWriter(perCall: 0))
    let _ = @AssertThrows[IllegalArgumentException](ScriptedWriter(failAt: -1))
}

@Test
func zeroReadIsEofAndZeroWriteIsNotSuccess(): Unit {
    spawnScoped {
        let reader = ScriptedReader([Step.Emit([0x42]), Step.Eof])
        let ep = TransferEndpoint(ManualClock(), { target => reader.read(target) }, { _ => 0 })
        let bytes: Array<Byte> = [0xcc, 0xcc]
        let short = @AssertThrows[IOException](readExactDirect(ep, bytes))
        @Expect(short.kind, IOErrorKind.UnexpectedEof); @Expect(short.transferred, 1); @Expect(bytes, [0x42u8,0xccu8])
        @Expect(readToEndDirect(ep, 2), Array<Byte>())
        let zero = @AssertThrows[IOException](writeAllDirect(ep, ByteView(bytes)))
        @Expect(zero.kind, IOErrorKind.WriteZero); @Expect(zero.transferred, 0); @Expect(ep.writes, 1)
    }.await()
}

private class FailureOnSecondCall {
    private var calls = 0
    var lastSize = 0
    let error: IOException
    init(reported: Int64) { error = IOException(IOErrorKind.BrokenPipe, reported) }
    func actual(size: Int64): Int64 { if (calls == 0) { 1 } else { min(size, error.transferred) } }
    func next(): Int64 {
        calls++
        if (calls == 1) { return 1 }
        throw error
    }
}

@Test
func illegalSuccessAndFailureCountsNeverBecomeReportedTransfer(): Unit {
    spawnScoped {
        for (bad in [-1, 4]) {
            let ep = TransferEndpoint(ManualClock(), { _ => bad }, { _ => bad })
            let _ = @AssertThrows[IllegalStateException](readExactDirect(ep, Array<Byte>(3, repeat: 0)))
            let _ = @AssertThrows[IllegalStateException](writeAllDirect(ep, ByteView([1, 2, 3])))
            @Expect(ep.reads, 1); @Expect(ep.writes, 1)
        }
        for (reported in 0..=3) {
            for (mode in 0..3) {
                let step = FailureOnSecondCall(reported)
                let accepted = ScriptedWriter(perCall: 3)
                let ep = TransferEndpoint(ManualClock(), { buf =>
                    step.lastSize = buf.size
                    for (i in 0..step.actual(buf.size)) { buf[i] = 7 }
                    step.next()
                }, { view =>
                    step.lastSize = view.size
                    let _ = accepted.write(view.slice(0, step.actual(view.size)))
                    step.next()
                })
                let buf: Array<Byte> = [1, 2, 3]
                let run = { => match (mode) {
                    case 0 => readExactDirect(ep, buf)
                    case 1 => writeAllDirect(ep, ByteView(buf))
                    // max 2: after one successful byte the boundary probe asks for two.
                    case _ => let _ = readToEndDirect(ep, 2)
                } }
                if (reported <= 2) {
                    let error = @AssertThrows[IOException](run())
                    @Expect(error.kind, IOErrorKind.BrokenPipe); @Expect(error.transferred, 1 + reported)
                    @Expect(refEq(error.causes[0], step.error))
                    if (mode == 0) {
                        for (i in 0..buf.size) { @Expect(buf[i], if (i <= reported) { 7u8 } else { UInt8(i + 1) }) }
                    }
                } else { let _ = @AssertThrows[IllegalStateException](run()) }
                if (mode == 1) { @Expect(accepted.toArray(), buf[..1 + min(2, reported)]) }
                @Expect(ep.reads + ep.writes, 2)
                @Expect(step.lastSize, 2)
            }
        }
    }.await()
}

@Test
func stopAfterFirstBytePreservesBothPrefixesAndDoesNotCallAgain(): Unit {
    spawnScoped {
        for (deadline in [false, true]) {
            for (writing in [false, true]) {
                let source = CancellationSource(); let time = ManualClock()
                let options = IOOptions(token: source.token, deadline: Some(time.now() + Duration.second))
                let stop = { => if (deadline) { time.advance(Duration.second) } else { source.cancel(); () } }
                let sink = ScriptedWriter(perCall: 1)
                let ep = TransferEndpoint(time, { target => target[0] = 7; stop(); 1 }, { view => let n = sink.write(view); stop(); n })
                let bytes: Array<Byte> = [0xcc, 0xcc, 0xcc]
                let error = @AssertThrows[IOException](if (writing) {
                    writeAllDirect(ep, ByteView([8,9,10]), options: options)
                } else { readExactDirect(ep, bytes, options: options) })
                @Expect(error.kind, if (deadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }); @Expect(error.transferred, 1)
                if (writing) { @Expect(sink.toArray(), [8u8]); @Expect(ep.writes, 1) }
                else { @Expect(bytes, [7u8,0xccu8,0xccu8]); @Expect(ep.reads, 1) }
            }
        }
    }.await()
}
