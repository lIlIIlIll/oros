// Ported from Wirestack src/internal/transport/memory_transport_test.cj, d496a242 (Apache-2.0).
// Two independent pipes supply the duplex directions; no parallel transport implementation.
package oros.io

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class MigratedMemoryTransportTest {
    @TestCase
    func pairTransfersPartialDataInBothDirections(): Unit {
        spawnScoped {
            let (right, leftOut) = pipeDirect(2)
            let (left, rightOut) = pipeDirect(2)
            try {
                @Expect(leftOut.write(ByteView([222u8, 1u8, 2u8, 3u8]).slice(1, 3)), 2)
                let fromLeft = Array<Byte>(4, repeat: 77u8)
                @Expect(right.read(fromLeft.slice(1, 2)), 2)
                @Expect(fromLeft, [77u8, 1u8, 2u8, 77u8])
                @Expect(rightOut.write(ByteView([9u8])), 1)
                @Expect(left.readByte(), Some(9u8))
            } finally { left.abort(); leftOut.abort(); right.abort(); rightOut.abort() }
        }.await()
    }

    @TestCase
    func emptyBuffersReturnZeroWithoutProducingEofOrPeerData(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(2)
            try {
                @Expect(reader.read(Array<Byte>()), 0)
                @Expect(writer.write(ByteView.empty), 0)
                writer.writeByte(0u8)
                @Expect(reader.readByte(), Some(0u8))
                writer.shutdownWrite()
                @Expect(reader.read(Array<Byte>()), 0)
                @Expect(reader.readByte(), None<Byte>)
            } finally { reader.abort(); writer.abort() }
        }.await()
    }

    @TestCase
    func writeShutdownProducesPeerEofAfterBufferedData(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(2)
            try {
                @Expect(writer.write(ByteView([7u8, 8u8])), 2)
                writer.shutdownWrite()
                let bytes = [0u8, 0u8]
                readExactDirect(reader, bytes)
                @Expect(bytes, [7u8, 8u8])
                @Expect(reader.readByte(), None<Byte>)
            } finally { reader.abort(); writer.abort() }
        }.await()
    }

    @TestCase
    func readShutdownMakesPeerWritesFailAsBrokenPipe(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(2)
            try {
                reader.close()
                let error = @AssertThrows[IOException](writer.write(ByteView([1u8])))
                @Expect(error.kind, IOErrorKind.BrokenPipe)
                @Expect(error.transferred, 0)
            } finally { reader.abort(); writer.abort() }
        }.await()
    }

    @TestCase
    func entryStopDoesNotPutAByteOnThePeer(): Unit {
        spawnScoped {
            for (cancel in [false, true]) {
                let (reader, writer) = pipeDirect(1)
                try {
                    let stop = CancellationSource()
                    stop.cancel()
                    let options = if (cancel) { IOOptions(token: stop.token) } else {
                        IOOptions(deadline: Some(writer.clock.now()))
                    }
                    let error = @AssertThrows[IOException](writer.write(ByteView([3u8]), options: options))
                    @Expect(error.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut })
                    @Expect(error.transferred, 0)
                    writer.shutdownWrite()
                    @Expect(reader.readByte(), None<Byte>)
                } finally { reader.abort(); writer.abort() }
            }
        }.await()
    }

    @TestCase
    func admittedReadIsWokenByCancellationOrDirectionalClose(): Unit {
        spawnScoped {
            for (cancel in [false, true]) {
                let (reader, writer) = pipeAsync(2)
                try {
                    let stop = CancellationSource()
                    let bytes = [77u8]
                    let op = reader.read(bytes, options: IOOptions(token: stop.token))
                    @Expect(!op.isCompleted)
                    if (cancel) { stop.cancel() } else { reader.close().await() }
                    let error = @AssertThrows[IOException](op.await())
                    @Expect(error.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Closed })
                    @Expect(error.transferred, 0)
                    @Expect(bytes[0], 77u8)
                    if (cancel) {
                        writer.writeByte(7u8).await()
                        @Expect(reader.readByte().await(), Some(7u8))
                    } else {
                        @Expect(@AssertThrows[IOException](writer.writeByte(7u8).await()).kind, IOErrorKind.BrokenPipe)
                    }
                } finally { reader.abort().await(); writer.abort().await() }
            }
        }.await()
    }

    @TestCase
    func boundedBackpressureResumesAfterPeerReads(): Unit {
        spawnScoped {
            let (reader, writer) = pipeAsync(2)
            try {
                @Expect(writer.write(ByteView([1u8, 2u8])).await(), 2)
                let waiting = writer.write(ByteView([3u8, 4u8]))
                @Expect(!waiting.isCompleted)
                let dest = Array<Byte>(4, repeat: 99u8)
                @Expect(reader.read(dest.slice(0, 2)).await(), 2)
                @Expect(waiting.await(), 2)
                @Expect(reader.read(dest.slice(2, 2)).await(), 2)
                @Expect(dest, [1u8, 2u8, 3u8, 4u8])
            } finally { reader.abort().await(); writer.abort().await() }
        }.await()
    }
    @TestCase
    func cancelledCloseStillSealsOneDirectionAndAbortIsIdempotent(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(1)
            try {
                let stop = CancellationSource()
                stop.cancel()
                let error = @AssertThrows[IOException](writer.close(options: IOOptions(token: stop.token)))
                @Expect(error.kind, IOErrorKind.Cancelled)
                @Expect(error.transferred, 0)
                @Expect(writer.isClosed())
                writer.close(); writer.abort()
                reader.abort(); reader.abort()
                @Expect(reader.isClosed())
            } finally { writer.abort(); reader.abort() }
        }.await()
    }

}
