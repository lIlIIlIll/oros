/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport_stdnet/m1_023_transport_diagnostics_test.cj. Verify
 * the capabilities directly; a memory pair needs no runtime backend label. */
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOErrorKind, IOException}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func deterministicPairExposesHalfCloseAndAbortAsActualCapabilities(): Unit {
    spawnScoped {
        let clock = ManualClock()
        let (left, right) = MemoryDuplex.pair(capacity: 2, clock: clock)
        try {
            clock.advance(Duration.second)
            @Expect(left.clock.now() == clock.now() && right.clock.now() == clock.now())
            @Assert(left.write(ByteView("x")), 1)
            left.shutdownWrite()
            left.shutdownWrite()
            let byte = [0u8]
            @Assert(right.read(byte), 1)
            @Expect(byte[0], b'x')
            @Expect(right.read(byte), 0)
            @Assert(right.write(ByteView("r")), 1)
            @Assert(left.read(byte), 1)
            @Expect(byte[0], b'r')
            left.abort()
            @Expect(left.isClosed())
            let broken = @AssertThrows[IOException](right.write(ByteView("y")))
            @Expect(broken.kind == IOErrorKind.BrokenPipe && broken.transferred == 0)
        } finally { try { left.abort() } finally { right.abort() } }
    }.await()
}
