package oros_consumer

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.Clock
import oros_linux.LinuxStreamEngine

foreign {
    func ol_test_stream_read_barrier_arm_point(point: Int32): Int32
    func ol_test_stream_interrupt_next(fd: Int32, op: Int32): Int32
}

private const BeforeClaim: Int32 = 1
private const NoProgress: Int32 = 2
private const RetryClaimed: Int32 = 3

private func stoppedReadAt(views: StreamViews, fd: Int32, point: Int32, held: Int64,
    byte: Byte, send: (Array<Byte>) -> Int64): Unit {
    let token = CancellationSource()
    let options = IOOptions(token: token.token)
    let asyncReader = views.async.reader.getOrThrow()
    let directReader = views.direct.reader.getOrThrow()
    let dst = Array<Byte>(2, repeat: 0x58)
    require(unsafe { ol_test_stream_read_barrier_arm_point(point) } == 0, "Could not arm read permit barrier")
    let source: Array<Byte> = [byte]
    let task = spawnScoped {
        try {
            if (point == NoProgress) { directReader.read(dst, options: options) }
            else { asyncReader.read(dst, options: options).await() }
            throw IllegalStateException("Cancellation did not win this read's result")
        } catch (e: IOException) {
            e
        }
    }
    try {
        if (point == RetryClaimed) {
            require(unsafe { ol_test_stream_wait_read_eagain(fd, 5000) } == 1 && send(source) == 1,
                "The first call did not defer until the endpoint became readable")
        }
        let reached = unsafe { ol_test_stream_read_barrier_wait(5000) }
        let observed = unsafe { ol_test_stream_read_barrier_bytes() }
        require(reached == 1 && observed == held,
            "The native read did not reach the expected permit boundary")
        require(dst[0] == 0x58 && dst[1] == 0x58, "The request copied before native completion")
        token.cancel()
        if (point != RetryClaimed) { require(send(source) == 1, "Could not put a real byte on the endpoint") }
        eprintln("[stream] permit phase=${point} native=${observed} host-cancel=sent")
    } finally {
        unsafe { ol_test_stream_read_barrier_resume(); () }
    }
    let failure = task.await()
    let transferred = failure.transferred
    let expected: Int64 = if (point == RetryClaimed) { 1 } else { 0 }
    require(failure.kind == IOErrorKind.Cancelled && transferred == expected && dst[1] == 0x58,
        "The verdict did not preserve the permitted syscall's actual progress")
    if (expected == 0) {
        require(dst[0] == 0x58, "The denied attempt modified its destination")
        let next = spawnScoped { directReader.read(dst, options: IOOptions()) }.await()
        require(next == 1, "The denied attempt consumed the peer's byte")
    }
    require(dst[0] == byte && dst[1] == 0x58, "Read prefix or trailing sentinel differs")
    eprintln("[stream] permit phase=${point} result=Cancelled(${transferred}) prefix=${dst[0]}")
}

private func lateSuccess(views: StreamViews, send: (Array<Byte>) -> Int64): Unit {
    let token = CancellationSource()
    let reader = views.direct.reader.getOrThrow()
    let data = Array<Byte>(2, repeat: 0x58)
    let marker: Array<Byte> = [0x6D]
    require(unsafe { ol_test_stream_ack_barrier_arm() } == 0, "Could not arm pre-publication barrier")
    let pending = spawnScoped { reader.read(data, options: IOOptions(token: token.token)) }
    try {
        require(send(marker) == 1, "Could not feed late success record")
        require(unsafe { ol_test_stream_ack_barrier_wait(5000) } == 1,
            "The settled read did not reach native ack")
        require(data[0] == 0x6D && data[1] == 0x58, "Native ack preceded validated copy")
        token.cancel()
        eprintln("[stream] permit late=after-ack host-cancel=sent")
    } finally {
        unsafe { ol_test_stream_ack_barrier_resume(); () }
    }
    let result = pending.await()
    require(result == 1 && data[0] == 0x6D && data[1] == 0x58,
        "Late cancellation changed a native success")
    eprintln("[stream] permit late=success transferred=${result} prefix=mX")
}

func streamPermitOrder(clock: Clock, fd: Int32, kernelKind: Int32, capabilities: CapabilitySet,
    send: (Array<Byte>) -> Int64, closePeer: () -> Unit): Unit {
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    unsafe { ol_stream_trace_set(3) }
    try {
        require(unsafe { ol_test_stream_fd_kind(fd) } == kernelKind, "Unexpected read endpoint kind")
        let views = engine.adopt(fd, capabilities)
        adopted = true
        eprintln("[stream] permit kernel=${kernelKind} fd=${fd}")
        stoppedReadAt(views, fd, BeforeClaim, 0, 0x78, send)
        stoppedReadAt(views, fd, NoProgress, -LinuxEagain, 0x79, send)
        stoppedReadAt(views, fd, RetryClaimed, 1, 0x7A, send)
        lateSuccess(views, send)
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (!adopted) { unsafe { close(fd); () } }
        closePeer()
        engine.shutdown()
    }
}

const StreamTestEintr: Int64 = 4

func streamReadInterrupt(clock: Clock): Unit {
    let tcp = TcpStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    var held = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let views = engine.adopt(tcp.local, streamCapabilities(true))
        adopted = true
        let reader = views.async.reader.getOrThrow()
        let cancel = CancellationSource()
        let payload: Array<Byte> = [0x61]
        let dst = Array<Byte>(2, repeat: 0x58)
        require(tcp.peerWrite(payload) == 1 && unsafe { ol_test_stream_interrupt_next(tcp.local, 1) } == 0,
            "Could not prepare EINTR with a real peer byte ready")
        require(unsafe { ol_test_stream_read_barrier_arm_point(NoProgress) } == 0, "Could not hold EINTR")
        held = true
        let first = spawnScoped {
            expectIO(IOErrorKind.Cancelled, 0, { =>
                reader.read(dst, options: IOOptions(token: cancel.token)).await()
                ()
            })
        }
        require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1 &&
            unsafe { ol_test_stream_read_barrier_bytes() } == -StreamTestEintr, "Did not reach the interrupted attempt")
        cancel.cancel()
        require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "Could not retire the interrupted attempt")
        held = false
        first.await()
        require(dst[0] == 0x58 && dst[1] == 0x58, "Stopped EINTR consumed the peer prefix")
        require(unsafe { ol_test_stream_interrupt_next(tcp.local, 1) } == 0, "Could not arm retry EINTR")
        let count = spawnScoped {
            views.direct.reader.getOrThrow().read(dst, options: IOOptions())
        }.await()
        require(count == 1 && dst[0] == 0x61 && dst[1] == 0x58, "Reclaimed EINTR did not deliver the untouched byte")
        spawnScoped { views.direct.close() }.await()
        eprintln("[stream] interrupted read first=Cancelled(0),XX second=1,aX")
    } finally {
        if (held) { unsafe { ol_test_stream_read_barrier_resume(); () } }
        engine.shutdown()
        if (!adopted) { unsafe { close(tcp.local); () } }
        tcp.closePeer()
    }
}
