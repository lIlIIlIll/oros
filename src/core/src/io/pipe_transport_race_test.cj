/* Adapted from Wirestack src/internal/transport/m1_024_transport_race_test.cj,
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). A full or empty
 * one-byte pipe fixes the admission window without a scripted transport. */
package oros.io

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class PipeTransportRaceTest {
    @TestCase
    func readCloseReleasesBlockedOperationAndDrainsWaiter(): Unit {
        spawnScoped {
            let (reader, writer) = pipeAsync(1)
            try {
                let buffer = [77u8]
                let pending = reader.read(buffer)
                @Assert(!pending.isCompleted)
                reader.close().await()
                @Assert(pending.isCompleted && reader.isClosed())
                let failure = @AssertThrows[IOException](pending.await())
                @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
                @Expect(buffer[0], 77u8)
                @Expect(@AssertThrows[IOException](writer.writeByte(1u8).await()).kind, IOErrorKind.BrokenPipe)
            } finally { writer.abort().await(); reader.abort().await() }
        }.await()
    }

    @TestCase
    func writeAbortReleasesBlockedOperationAndDrainsWaiter(): Unit {
        spawnScoped {
            let (reader, writer) = pipeAsync(1)
            try {
                writer.writeByte(9u8).await()
                let pending = writer.write(ByteView([1u8]))
                @Assert(!pending.isCompleted)
                writer.abort().await()
                @Assert(pending.isCompleted && writer.isClosed())
                let failure = @AssertThrows[IOException](pending.await())
                @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
            } finally { writer.abort().await(); reader.abort().await() }
        }.await()
    }

    @TestCase
    func successAndCancelOrderingsCompleteOnceWithoutDataLeak(): Unit {
        spawnScoped {
            for (cancelFirst in [false, true]) {
                let (reader, writer) = pipeAsync(1)
                try {
                    writer.writeByte(9u8).await()
                    let stop = CancellationSource()
                    let pending = writer.write(ByteView([7u8]), options: IOOptions(token: stop.token))
                    @Assert(!pending.isCompleted)
                    if (cancelFirst) { stop.cancel() }
                    @Assert(reader.readByte().await(), Some(9u8))
                    if (cancelFirst) {
                        let failure = @AssertThrows[IOException](pending.await())
                        @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                    } else {
                        @Expect(pending.await(), 1)
                        stop.cancel()
                        @Expect(pending.await(), 1)
                        @Expect(reader.readByte().await(), Some(7u8))
                    }
                    writer.shutdownWrite().await()
                    @Expect(reader.readByte().await(), None<Byte>)
                } finally { writer.abort().await(); reader.abort().await() }
            }
        }.await()
    }
}
