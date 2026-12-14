package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions, readExactDirect}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress

private func requireFailure(action: () -> Int64, reason: IOFailureReason, native: Int32): Unit {
    try { let _ = action() }
    catch (error: IOException) {
        if (error.kind == IOErrorKind.Other && error.transferred == 0 && error.nativeStatus == native &&
            error.failureReason == Some(reason) && error.causes.isEmpty()) { return }
        throw error
    }
    throw IllegalStateException("A socket failure was reported as data or EOF")
}

func qualifyStreamError(endpoint: IPSocketAddress, mode: String): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let limits = IOOptions().withTimeout(7 * Duration.second, net.clock)
            let views = net.connect(endpoint, options: limits).views
            try {
                getStdOut().write("CONNECTED\n".toArray())
                let permit = Array<Byte>(1, repeat: 0)
                if (getStdIn().read(permit) != 1 || permit[0] != b'1') {
                    throw IllegalStateException("TCP peer did not release the read")
                }
                let direct = views.direct.reader.getOrThrow()
                let bytes = Array<Byte>(3, repeat: b'X')
                if (mode == "prefix") {
                    try {
                        readExactDirect(direct, bytes, options: limits)
                        throw IllegalStateException("Incomplete TCP prefix was declared complete")
                    } catch (error: IOException) {
                        if (error.kind != IOErrorKind.Other || error.transferred != 2 || error.nativeStatus != 104 ||
                            error.failureReason != Some(IOFailureReason.SocketReset)) { throw error }
                        let causes = error.causes
                        if (causes.size != 1) { throw error }
                        let tail = (causes[0] as IOException).getOrThrow()
                        if (tail.transferred != 0 || tail.failureReason != Some(IOFailureReason.SocketReset)) { throw error }
                    }
                } else if (mode == "fin") {
                    readExactDirect(direct, bytes.slice(0, 2), options: limits)
                }
                if (mode != "reset" && bytes != [b'a', b'b', b'X']) {
                    throw IllegalStateException("TCP prefix or suffix differs")
                }
                bytes[0] = b'X'; bytes[1] = b'X'
                if (mode == "fin") {
                    if (direct.read(bytes, options: limits) != 0 ||
                        views.async.reader.getOrThrow().read(bytes, options: limits).await() != 0) {
                        throw IllegalStateException("FIN was not delivered as EOF")
                    }
                } else {
                    requireFailure({ => direct.read(bytes, options: limits) }, IOFailureReason.SocketReset, 104)
                    let read = views.async.reader.getOrThrow().read(bytes, options: limits)
                    for (_ in 0..2) { requireFailure({ => read.await() }, IOFailureReason.SocketReset, 104) }
                    let stop = CancellationSource()
                    let write = views.async.writer.getOrThrow().write(ByteView("no"),
                        options: IOOptions(token: stop.token, deadline: limits.deadline))
                    requireFailure({ => write.await() }, IOFailureReason.SocketBrokenPipe, 32)
                    stop.cancel()
                    requireFailure({ => write.await() }, IOFailureReason.SocketBrokenPipe, 32)
                }
                if (bytes != [b'X', b'X', b'X']) { throw IllegalStateException("EOF or error wrote unverified bytes") }
            } finally { views.direct.close(options: limits) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS stream-error ${mode}")
}
