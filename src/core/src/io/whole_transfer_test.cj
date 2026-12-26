package oros.io

import oros.bytes.{ByteView, ByteBuffer}
import oros.concurrent.spawnScoped
import oros.time.{Clock, SystemClock}
import std.unittest.*
import std.unittest.testmacro.*

private class PartialThenFailed <: AsyncReader & AsyncWriter {
    let failure: IOException
    let written = ByteBuffer()
    var lastSize = 0
    var calls = 0
    let time = SystemClock()
    init(reported: Int64) { failure = IOException(IOErrorKind.BrokenPipe, reported) }
    public prop clock: Clock { get() { time } }
    private func result(): Operation<Int64> {
        calls++
        if (calls == 1) { return Operation<Int64>.completed(1) }
        let op = Operation<Int64>.reserveCarried(None, None, None, None)
        op.finishFailure(failure)
        op
    }
    public func read(target: Array<Byte>, options!: IOOptions): Operation<Int64> {
        lastSize = target.size
        for (i in 0..(if (calls == 0) { 1 } else { min(lastSize, failure.transferred) })) { target[i] = 0x41 }
        result()
    }
    public func write(source: ByteView, options!: IOOptions): Operation<Int64> {
        lastSize = source.size
        written.append(source.slice(0, if (calls == 0) { 1 } else { min(lastSize, failure.transferred) }))
        result()
    }
}

@Test
func asyncWholeTransferChecksTheFailedOperationsActualRange(): Unit {
    spawnScoped {
        for (report in 0..=3) {
            for (mode in 0..3) {
                let ep = PartialThenFailed(report)
                let bytes = [0x78u8, 0x79u8, 0x7au8]
                let run = { => match (mode) {
                    case 0 => readExactAsync(ep, bytes).await()
                    case 1 => writeAllAsync(ep, ByteView(bytes)).await()
                    case _ => let _ = readToEndAsync(ep, 2).await()
                } }
                if (report <= 2) {
                    let error = @AssertThrows[IOException](run())
                    @Expect(error.kind, IOErrorKind.BrokenPipe); @Expect(error.transferred, 1 + report)
                    @Expect(refEq(error.causes[0], ep.failure))
                    if (mode == 0) {
                        for (i in 0..bytes.size) { @Expect(bytes[i], if (i <= report) { 0x41u8 } else { UInt8(0x78 + i) }) }
                    }
                } else { let _ = @AssertThrows[IllegalStateException](run()) }
                if (mode == 1) { @Expect(ep.written.toArray(), bytes[..1 + min(2, report)]) }
                @Expect(ep.calls, 2); @Expect(ep.lastSize, 2)
            }
        }
    }.await()
}
