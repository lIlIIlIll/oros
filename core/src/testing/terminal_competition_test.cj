/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/lifecycle_test.cj. Race actual terminal callers and
 * scripted transfer failures; do not expose a manually driven lifecycle. */
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.io.{IOErrorKind, IOException}
import std.sync.{AtomicInt64, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

private func attemptReset(stream: MemoryDuplex, failure: IOException): Bool {
    try {
        let _ = stream.write(ByteView("x"))
        throw IllegalStateException("Write bypassed terminal reset")
    } catch (error: IOException) {
        if (refEq(error, failure)) { return true }
        if (error.transferred != 0 || (error.kind != IOErrorKind.Closed && error.kind != IOErrorKind.Busy)) {
            throw error
        }
        false
    }
}

private func raceTerminalOwners(stream: MemoryDuplex, failure: IOException): Int64 {
    let ready = SyncCounter(24)
    let release = SyncCounter(1)
    let tasks = Array<ScopeTask<Bool>>(24, { i => spawnScoped {
        ready.dec()
        release.waitUntilZero(timeout: 5 * Duration.second)
        match (i % 3) {
            case 0 =>
                // A graceful leader or early joiner observes cancellation if
                // an abort upgrades the same terminal before it settles.
                try { stream.close() } catch (error: IOException) {
                    if (error.kind != IOErrorKind.Cancelled || error.transferred != 0 || !stream.isClosed()) {
                        throw error
                    }
                }
                false
            case 1 => stream.abort(); false
            case _ => attemptReset(stream, failure)
        }
    } })
    try { ready.waitUntilZero(timeout: 5 * Duration.second) } finally { release.dec() }
    var resets = 0
    for (task in tasks) { if (task.await()) { resets++ } }
    resets
}

@Test
func simultaneousCloseAbortAndTransferResetHaveOneCleanupOwner(): Unit {
    spawnScoped {
        for (_ in 0..100) {
            let blocked = TransferGate()
            let failure = IOException(IOErrorKind.Faulted, 0, nativeStatus: 104)
            let (stream, peer) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(blocked)],
                writeSteps: [TransferStep.Reset(failure)])
            let cleanups = AtomicInt64(0)
            stream.beforeDelayRegistration = Some({ registry =>
                let _ = registry.registerCleanup { =>
                    if (registry.activeCleanupCount != 0 || registry.tryComplete()) {
                        throw IllegalStateException("Cleanup registry not sealed")
                    }
                    cleanups.fetchAdd(1)
                    ()
                }
            })
            try {
                let reading = spawnScoped { stream.read([0u8]) }
                blocked.awaitPending(1, stream.clock)
                let resets = raceTerminalOwners(stream, failure)
                @Expect(resets <= 1)
                @Expect(@AssertThrows[IOException](reading.await()).kind, IOErrorKind.Closed)
                @Expect(stream.isClosed() && blocked.pendingCount == 0 && cleanups.load() == 1)
                stream.abort()
                stream.close()
                @Expect(!attemptReset(stream, failure) && cleanups.load() == 1)
            } finally { try { stream.abort() } finally { peer.abort() } }
        }
    }.await()
}
