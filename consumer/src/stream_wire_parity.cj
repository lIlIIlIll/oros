/* Adapted from Wirestack d496a242 (Apache-2.0), src/internal/transport_stdnet/
 * stdnet_transport_test.cj and src/internal/transport/lifecycle_test.cj.
 * Oros stages per request. The probe counts actual copy iterations, not
 * submitted bytes, and the TCP peer checks exactly what escaped each slice. */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{CapabilitySet, DirectStream, EngineLimits, IOErrorKind, IOOptions, ProviderEngine}
import oros.time.Clock
import oros_linux.{LinuxCombined, LinuxProbe, linuxCombinedWithProbe}

func streamWireParity(clock: ManualClock): Unit {
    spawnScoped {
        verifyTerminalOwners(clock)
        withWirePair(clock, 3, exerciseCopyWindows)
        withWirePair(clock, 2048, verifyAbortThenClose)
        verifyHostsDial(clock)
    }.await()
}

// The provider sees the winning drain policy, even after a late opposite
// terminal. The two views share one close, one detach and one binding slot.
private func verifyTerminalOwners(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 2, 1), clock)
    try {
        for (abortFirst in [false, true]) {
            let binding = StreamProbeBinding()
            let views = engine.bindStream(binding, streamCapabilities(CapabilitySet.StreamDuplexOperations))
            if (abortFirst) { views.direct.abort() } else { views.direct.close() }
            require(views.async.isClosed() && binding.closeForbidsDrain == abortFirst, "wrong terminal owner")
            views.async.close().await()
            views.direct.abort()
            require(binding.closeCount == 1 && binding.shutdownCount == 1 &&
                binding.closeForbidsDrain == abortFirst, "late terminal changed the first decision")
            requireClosedData(views.direct)
        }
    } finally { engine.shutdown() }
    println("[wire] terminal=close,abort detached=1,1 read=Closed(0) write=Closed(0)")
}

private func requireClosedData(stream: DirectStream): Unit {
    let byte = [0x58u8]
    expectIO(IOErrorKind.Closed, 0, { => stream.reader.getOrThrow().read(byte, options: IOOptions()); () })
    expectIO(IOErrorKind.Closed, 0, { => stream.writer.getOrThrow().write(ByteView(byte), options: IOOptions()); () })
    require(byte == [0x58u8], "closed read changed its destination")
}

// Abort forbids local drain. It does not set SO_LINGER to force a TCP reset.
private func verifyAbortThenClose(stream: DirectStream, pair: TcpStreamPair, _: LinuxProbe): Unit {
    let one = [0u8]
    require(stream.writer.getOrThrow().write(ByteView([1u8]), options: IOOptions()) == 1 &&
        pair.peerReadExact(one) == 0 && one[0] == 1, "missing data before abort")
    stream.abort()
    stream.close()
    stream.abort()
    require(stream.isClosed() && pair.peerExpectEof() == 1, "unexpected peer result after local abort")
    requireClosedData(stream)
    println("[wire] abort-first=1 late-close=closed peer=EOF")
}

private func withWirePair(clock: Clock, maximum: Int64, action: (DirectStream, TcpStreamPair, LinuxProbe) -> Unit): Unit {
    let probe = LinuxProbe()
    let engine = linuxCombinedWithProbe(EngineLimits(16384, 2, 1), 4096, 8192, clock: clock, probe: Some(probe))
    try {
        let pair = TcpStreamPair()
        try {
            let stream = adoptWire(engine, pair, maximum)
            try { action(stream, pair, probe) } finally { stream.abort() }
        } finally { pair.closePeer() }
    } finally { engine.shutdown() }
}

private func adoptWire(engine: LinuxCombined, pair: TcpStreamPair, maximum: Int64): DirectStream {
    var adopted = false
    try {
        let caps = CapabilitySet(CapabilitySet.StreamDuplexOperations, maximum, 8192)
        let stream = engine.adoptStream(pair.local, caps).direct
        adopted = true
        stream
    } finally {
        // A failed adoption leaves the only local descriptor with this fixture.
        if (!adopted) { unsafe { close(pair.local); () } }
    }
}

private func exerciseCopyWindows(stream: DirectStream, pair: TcpStreamPair, probe: LinuxProbe): Unit {
    probe.trace(1)
    let output = stream.writer.getOrThrow()
    let tail = [0u8, 10u8, 11u8, 0u8]
    let inputs = [ByteView([1u8, 2u8, 3u8, 4u8, 5u8]), ByteView([6u8, 7u8, 8u8, 9u8]), ByteView(tail).slice(1, 2)]
    let expected: Array<Array<Byte>> = [[1, 2, 3], [6, 7, 8], [10, 11]]
    for (index in 0..inputs.size) {
        let peer = Array<Byte>(expected[index].size, repeat: 0)
        require(output.write(inputs[index], options: IOOptions()) == peer.size, "wrong admitted TCP prefix")
        probe.awaitStreamPublicCompletion(index + 1)
        require(pair.peerReadExact(peer) == 0 && peer == expected[index], "wrong staged TCP prefix")
    }
    let source = [91u8, 1u8, 2u8, 3u8, 92u8]
    let echo = Array<Byte>(3, repeat: 0)
    require(output.write(ByteView(source).slice(1, 3), options: IOOptions()) == 3, "short subrange")
    probe.awaitStreamPublicCompletion(4)
    require(pair.peerReadExact(echo) == 0 && echo == [1u8, 2u8, 3u8], "subrange crossed a guard")
    require(pair.peerWrite(echo) == 3, "short TCP echo")
    let received = [51u8, 0u8, 0u8, 0u8, 52u8]
    require(stream.reader.getOrThrow().read(received.slice(1, 3), options: IOOptions()) == 3, "missing TCP echo")
    probe.awaitStreamPublicCompletion(5)
    probe.trace(0)
    require(received == [51u8, 1u8, 2u8, 3u8, 52u8], "read overwrote a guard")
    stream.close()
    stream.abort()
    stream.close()
    require(stream.isClosed() && pair.peerExpectEof() == 1, "late abort lost graceful TCP EOF")
    requireClosedData(stream)
    println("[wire] payload=3,3,2 subrange=3,3 guards=both late-abort=EOF")
}
