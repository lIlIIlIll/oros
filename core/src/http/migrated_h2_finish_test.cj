/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http2/health_close_test.cj. Observe physical disposal separately from finish. */
package oros.http

import oros.concurrent.{ScopeTask, spawnScoped}
import oros.http.h2.Http2ConnectionPhase
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

@Test
func thirtyTwoFinishersJoinOneGracefulTransportClose(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        peer.inScope({ => peer.connection.shutdown() })
        let arrived = SyncCounter(32)
        let callers = Array<ScopeTask<Unit>>(32, { _ =>
            spawnScoped {
                peer.connection.finishForPool(IOOptions(), { =>
                    arrived.dec()
                    arrived.waitUntilZero(timeout: 5 * Duration.second)
                })
            }
        })
        for (caller in callers) { caller.await() }
        peer.inScope({ => peer.connection.finish() })
        @Expect(peer.nextFrame(7u8).header.streamId.isConnection())
        @Expect(match (peer.connection.phase) { case Http2ConnectionPhase.Closed => true; case _ => false })
        @Expect(peer.connection.hasTransportDisposalReceipt())
        @Expect(peer.transport.terminal.closeCalls == 1 && peer.transport.terminal.abortCalls.load() == 0)
    } finally { peer.close() }
}

@Test
func refusedGracefulFinishAbortsOnceAndReplaysTheOriginalFailure(): Unit {
    let peer = ConnectionFixture(true)
    try {
        peer.start()
        peer.handshake()
        let refusal = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        peer.transport.terminal.refuseNextClose(refusal)
        peer.inScope({ => peer.connection.shutdown() })
        for (_ in 0..2) {
            let failure = @AssertThrows[IOException](peer.inScope({ => peer.connection.finish() }))
            @Expect(refEq(failure, refusal))
            @Expect(peer.connection.hasTransportDisposalReceipt() && peer.transport.terminal.isClosed())
            @Expect(peer.transport.terminal.closeCalls == 1 && peer.transport.terminal.abortCalls.load() == 1)
        }
    } finally { peer.close() }
}
