/*
 * End-to-end stream obligations through the public host surface.
 *
 * The fixture creates a real connected socketpair with the native lane and
 * adopts one end; the other end stays a plain descriptor this file writes and
 * reads directly, standing in for the peer application.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros_linux.{LinuxCombined, LinuxProbe, LinuxStreamEngine, linuxCombinedWithProbe}
import oros_linux.{armStreamJoinForQualification, waitStreamJoinForQualification, releaseStreamJoinForQualification}
import oros.time.*

const AF_UNIX: Int32 = 1
const SOCK_STREAM: Int32 = 1

const LinuxEagain: Int64 = 11
const LinuxEpipe: Int32 = 32
const LinuxEconnreset: Int32 = 104
foreign {
    func socketpair(domain: Int32, kind: Int32, protocol: Int32, fds: CPointer<Int32>): Int32
    func write(fd: Int32, buffer: CPointer<UInt8>, count: Int64): Int64
    func read(fd: Int32, buffer: CPointer<UInt8>, count: Int64): Int64
    func close(fd: Int32): Int32
    func dup2(oldfd: Int32, newfd: Int32): Int32
    func ol_test_fd_is_open(fd: Int32): Int32
    func ol_test_tcp_pair(fds: CPointer<Int32>, send_buffer: Int32): Int32
    func ol_test_tcp_read_exact(fd: Int32, buffer: CPointer<UInt8>, count: Int64): Int32
    func ol_test_tcp_fill_send_buffer(fd: Int32): Int64
    func ol_test_tcp_abort_peer(fd: Int32): Int32
    func ol_test_tcp_wait_reset(fd: Int32, timeoutMs: Int32): Int32
    func ol_test_tcp_expect_eof(fd: Int32): Int32
    func ol_test_pipe(fds: CPointer<Int32>): Int32
    func ol_test_write_barrier_arm(): Int32
    func ol_test_write_barrier_wait(timeout_ms: Int32): Int32
    func ol_test_write_barrier_bytes(): Int64
    func ol_test_write_barrier_resume(): Int32
    func ol_test_write_zero_arm(): Int32
    func ol_test_stream_read_barrier_arm(): Int32
    func ol_test_stream_read_barrier_wait(timeout_ms: Int32): Int32
    func ol_test_stream_read_barrier_bytes(): Int64
    func ol_test_stream_read_barrier_resume(): Int32
    func ol_test_stream_ack_barrier_arm(): Int32
    func ol_test_stream_ack_barrier_wait(timeout_ms: Int32): Int32
    func ol_test_stream_ack_barrier_resume(): Int32
    func ol_test_stream_shutdown_write_calls(): Int32
    func ol_test_stream_inject_record(fd: Int32, mode: Int32): Int32
    func ol_test_stream_wait_live_read(fd: Int32, timeoutMs: Int32): Int32
    func ol_test_stream_wait_read_eagain(fd: Int32, timeoutMs: Int32): Int32
    func ol_test_stream_wait_injected_records(ackTarget: Int64, freeTarget: Int64,
        timeoutMs: Int32): Int32
    func ol_test_stream_injected_ack_count(): Int64
    func ol_test_stream_injected_free_count(): Int64
    func ol_test_stream_injected_buffer_get_count(): Int64
    func ol_test_stream_last_buffer_gets(fd: Int32): Int64
    func ol_test_stream_replay_next_read(fd: Int32): Int32
    func ol_test_stream_replayed_ack_count(): Int64
    func ol_test_stream_replayed_free_count(): Int64
    func ol_test_stream_wait_replayed_records(ackTarget: Int64, freeTarget: Int64,
        timeoutMs: Int32): Int32
    func ol_test_stream_replay_barrier_arm(): Int32
    func ol_test_stream_replay_barrier_wait(timeoutMs: Int32): Int32
    func ol_test_stream_replay_barrier_resume(): Int32
}

class StreamPair {
    let local: Int32
    let peer: Int32

    init() {
        let fds = Array<Int32>(2, repeat: -1)
        unsafe {
            let handle = acquireArrayRawData(fds)
            let result = socketpair(AF_UNIX, SOCK_STREAM, 0, CPointer<Int32>(handle.pointer))
            releaseArrayRawData(handle)
            if (result != 0) { throw IllegalStateException("socketpair failed") }
        }
        this.local = fds[0]
        this.peer = fds[1]
    }

    /* Writes from the peer side, i.e. delivers bytes to the adopted end. */
    func peerWrite(text: String): Int64 {
        let bytes = text.toArray()
        unsafe {
            let handle = acquireArrayRawData(bytes)
            let written = write(peer, CPointer<UInt8>(handle.pointer), bytes.size)
            releaseArrayRawData(handle)
            written
        }
    }

    /* Reads what the adopted end wrote. */
    func peerRead(count: Int64): String {
        let buffer = Array<Byte>(count, repeat: 0)
        let got = unsafe {
            let handle = acquireArrayRawData(buffer)
            let n = read(peer, CPointer<UInt8>(handle.pointer), count)
            releaseArrayRawData(handle)
            n
        }
        if (got <= 0) { return "" }
        String.fromUtf8(buffer[0..got])
    }

    func closePeer(): Unit { unsafe { close(peer); () } }
}

/* A real TCP connection; local is non-blocking, peer is blocking. */
class TcpStreamPair {
    let local: Int32
    let peer: Int32
    private var peerClosed = false

    init() {
        let fds = Array<Int32>(2, repeat: -1)
        unsafe {
            let handle = acquireArrayRawData(fds)
            let result = ol_test_tcp_pair(CPointer<Int32>(handle.pointer), 4096)
            releaseArrayRawData(handle)
            if (result != 0) { throw IllegalStateException("TCP pair fixture failed") }
        }
        this.local = fds[0]
        this.peer = fds[1]
    }

    func peerWrite(buffer: Array<Byte>): Int64 {
        unsafe {
            let handle = acquireArrayRawData(buffer)
            let result = write(peer, CPointer<UInt8>(handle.pointer), buffer.size)
            releaseArrayRawData(handle)
            result
        }
    }

    func peerReadExact(buffer: Array<Byte>): Int32 {
        unsafe {
            let handle = acquireArrayRawData(buffer)
            let result = ol_test_tcp_read_exact(peer, CPointer<UInt8>(handle.pointer), buffer.size)
            releaseArrayRawData(handle)
            result
        }
    }

    func peerExpectEof(): Int32 { unsafe { ol_test_tcp_expect_eof(peer) } }

    func closePeer(): Unit {
        if (!peerClosed) {
            unsafe { close(peer); () }
            peerClosed = true
        }
    }
    func abortPeer(): Int32 {
        let result = unsafe { ol_test_tcp_abort_peer(peer) }
        if (result == 0) { peerClosed = true }
        result
    }
}

class PipeStreamPair {
    let local: Int32
    let peer: Int32
    private var peerClosed = false

    init() {
        let fds = Array<Int32>(2, repeat: -1)
        unsafe {
            let handle = acquireArrayRawData(fds)
            let result = ol_test_pipe(CPointer<Int32>(handle.pointer))
            releaseArrayRawData(handle)
            if (result != 0) { throw IllegalStateException("pipe fixture failed") }
        }
        this.local = fds[0]
        this.peer = fds[1]
    }

    func peerWrite(buffer: Array<Byte>): Int64 {
        unsafe {
            let handle = acquireArrayRawData(buffer)
            let result = write(peer, CPointer<UInt8>(handle.pointer), buffer.size)
            releaseArrayRawData(handle)
            result
        }
    }

    func closePeer(): Unit {
        if (!peerClosed) {
            unsafe { close(peer); () }
            peerClosed = true
        }
    }
}

func streamCapabilities(duplex: Bool): CapabilitySet {
    if (duplex) { CapabilitySet(CapabilitySet.StreamDuplexOperations, 2048, 8192) }
    else { CapabilitySet(CapabilitySet.StreamReadOperations, 4096, 8192) }
}

/* SR-EOF: prove the first attempt really reached the kernel and returned EAGAIN. */
private func streamReadEof(clock: Clock, fd: Int32, kernelKind: Int32, capabilities: CapabilitySet,
    send: (Array<Byte>) -> Int64, finishPeer: () -> Unit): Unit {
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    unsafe { ol_stream_trace_set(3) }
    try {
        require(unsafe { ol_test_stream_fd_kind(fd) } == kernelKind, "SR-EOF: wrong kernel resource")
        let views = engine.adopt(fd, capabilities)
        adopted = true
        let reader = views.async.reader.getOrThrow()
        let destination = Array<Byte>(3, repeat: 0x58)
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let issued = Latch()
        let pending = spawnScoped {
            let op = reader.read(destination, options: IOOptions())
            exposed[0] = Some(op)
            issued.open()
            op.await()
        }
        issued.wait()
        require(unsafe { ol_test_stream_wait_read_eagain(fd, 5000) } == 1,
            "SR-EOF: the empty endpoint did not report a real EAGAIN")
        require(!exposed[0].getOrThrow().isCompleted &&
            destination[0] == 0x58 && destination[1] == 0x58 && destination[2] == 0x58,
            "SR-EOF: EAGAIN decided the read or modified its destination")
        eprintln("[stream] read-eof kernel=${kernelKind} fd=${fd} empty=pending destination=XXX")
        let payload: Array<Byte> = [0x61, 0x62]
        require(send(payload) == 2, "SR-EOF: peer write failed")
        let count = pending.await()
        require(count == 2 && destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58,
            "SR-EOF: did not deliver exactly the prefix")
        finishPeer()
        let eof = spawnScoped { reader.read(destination, options: IOOptions()).await() }.await()
        require(eof == 0 && destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58,
            "SR-EOF: a real EOF did not return zero with an untouched destination")
        eprintln("[stream] read-eof kernel=${kernelKind} fd=${fd} prefix=${count} result=abX eof=${eof}")
        spawnScoped { views.direct.close() }.await()
    } finally {
        if (!adopted) { unsafe { close(fd); () } }
        finishPeer()
        engine.shutdown()
    }
}

/*
 * SR-READ-RETIRE: after native consumption, stop wins before acknowledgement
 * returns to the dispatcher. The destination stays untouched through ack and
 * receives only the consumed prefix when authority retirement publishes.
 */
func streamReadStopTcp(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let reader = views.async.reader.getOrThrow()
    let writer = views.async.writer.getOrThrow()

    let emptyDestination = Array<Byte>(3, repeat: 0x58)
    let emptySource = CancellationSource()
    let emptyOperation = Array<Option<Operation<Int64>>>(1, repeat: None)
    let emptyIssued = Latch()
    let emptyTask = spawnScoped {
        let operation = reader.read(emptyDestination, options: IOOptions(token: emptySource.token))
        emptyOperation[0] = Some(operation)
        emptyIssued.open()
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }
    emptyIssued.wait()
    let emptyPending = !emptyOperation[0].getOrThrow().isCompleted
    emptySource.cancel()
    let emptyResult: Option<IOException> = emptyTask.await()
    let emptyCancelled = if (let Some(e) <- emptyResult) { e.kind == IOErrorKind.Cancelled } else { false }
    let emptyTransferred = if (let Some(e) <- emptyResult) { e.transferred } else { -1 }
    let emptyUntouched = emptyDestination[0] == 0x58 && emptyDestination[1] == 0x58 &&
        emptyDestination[2] == 0x58

    let peerPayload: Array<Byte> = [0x61, 0x62]
    let peerWritten = pair.peerWrite(peerPayload)
    let destination = Array<Byte>(3, repeat: 0x58)
    let source = CancellationSource()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let issued = Latch()
    let readArmed = unsafe { ol_test_stream_read_barrier_arm() }
    let positiveTask = spawnScoped {
        let operation = reader.read(destination, options: IOOptions(token: source.token))
        exposed[0] = Some(operation)
        issued.open()
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }
    issued.wait()
    let readReached = unsafe { ol_test_stream_read_barrier_wait(5000) }
    let consumed = unsafe { ol_test_stream_read_barrier_bytes() }
    let readPending = !exposed[0].getOrThrow().isCompleted
    let readHeld = destination[0] == 0x58 && destination[1] == 0x58 && destination[2] == 0x58
    let ackArmed = unsafe { ol_test_stream_ack_barrier_arm() }
    source.cancel()
    let readResumed = unsafe { ol_test_stream_read_barrier_resume() }
    let ackReached = unsafe { ol_test_stream_ack_barrier_wait(5000) }
    let ackPending = !exposed[0].getOrThrow().isCompleted
    let ackCopied = destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58
    let ackResumed = unsafe { ol_test_stream_ack_barrier_resume() }
    let positiveResult: Option<IOException> = positiveTask.await()
    let cancelled = if (let Some(e) <- positiveResult) { e.kind == IOErrorKind.Cancelled } else { false }
    let transferred = if (let Some(e) <- positiveResult) { e.transferred } else { -1 }
    let resultPrefix = destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58

    let tailPayload: Array<Byte> = [0x63]
    let tailWritten = pair.peerWrite(tailPayload)
    let tail = Array<Byte>(1, repeat: 0)
    let tailCount = spawnScoped { reader.read(tail, options: IOOptions()).await() }.await()
    let reply: Array<Byte> = [0x7a]
    let reverseWritten = spawnScoped { writer.write(ByteView(reply), options: IOOptions()).await() }.await()
    let reverse = Array<Byte>(1, repeat: 0)
    let reverseRead = pair.peerReadExact(reverse)
    let fdOpen = unsafe { ol_test_fd_is_open(pair.local) }

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    pair.closePeer()

    let tailMatches = tailCount == 1 && tail[0] == 0x63
    let reverseMatches = reverseWritten == 1 && reverseRead == 0 && reverse[0] == 0x7a
    require(emptyPending && emptyCancelled && emptyTransferred == 0 && emptyUntouched,
        "SR-READ-RETIRE: empty read did not cancel with zero consumption")
    require(peerWritten == 2 && tailWritten == 1 && readArmed == 0 && readReached == 1 && consumed == 2,
        "SR-READ-RETIRE: TCP read did not consume the expected positive prefix")
    require(readPending && readHeld && ackArmed == 0 && readResumed == 0 &&
        ackReached == 1 && ackPending && ackCopied && ackResumed == 0,
        "SR-READ-RETIRE: destination changed before retirement or barrier ordering failed")
    require(cancelled && transferred == 2 && resultPrefix,
        "SR-READ-RETIRE: TCP stop did not publish Cancelled(2) with destination abX")
    require(tailMatches && reverseMatches && fdOpen == 1,
        "SR-READ-RETIRE: TCP stream did not continue in both directions")
    println("[stream] read-stop tcp empty-cancelled=${emptyCancelled} empty-transferred=${emptyTransferred} consumed=${consumed} read-pending=${readPending} read-held=XXX ack-pending=${ackPending} ack-prefix=abX cancelled=${cancelled} transferred=${transferred} result=abX next=c reverse=z fd-open=${fdOpen}")
}

func streamReadStopPipe(clock: Clock): Unit {
    let pair = PipeStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(false))
    let reader = views.async.reader.getOrThrow()

    let emptyDestination = Array<Byte>(3, repeat: 0x58)
    let emptySource = CancellationSource()
    let emptyOperation = Array<Option<Operation<Int64>>>(1, repeat: None)
    let emptyIssued = Latch()
    let emptyTask = spawnScoped {
        let operation = reader.read(emptyDestination, options: IOOptions(token: emptySource.token))
        emptyOperation[0] = Some(operation)
        emptyIssued.open()
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }
    emptyIssued.wait()
    let emptyPending = !emptyOperation[0].getOrThrow().isCompleted
    emptySource.cancel()
    let emptyResult: Option<IOException> = emptyTask.await()
    let emptyCancelled = if (let Some(e) <- emptyResult) { e.kind == IOErrorKind.Cancelled } else { false }
    let emptyTransferred = if (let Some(e) <- emptyResult) { e.transferred } else { -1 }
    let emptyUntouched = emptyDestination[0] == 0x58 && emptyDestination[1] == 0x58 &&
        emptyDestination[2] == 0x58

    let peerPayload: Array<Byte> = [0x61, 0x62]
    let peerWritten = pair.peerWrite(peerPayload)
    let destination = Array<Byte>(3, repeat: 0x58)
    let source = CancellationSource()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let issued = Latch()
    let readArmed = unsafe { ol_test_stream_read_barrier_arm() }
    let positiveTask = spawnScoped {
        let operation = reader.read(destination, options: IOOptions(token: source.token))
        exposed[0] = Some(operation)
        issued.open()
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }
    issued.wait()
    let readReached = unsafe { ol_test_stream_read_barrier_wait(5000) }
    let consumed = unsafe { ol_test_stream_read_barrier_bytes() }
    let readPending = !exposed[0].getOrThrow().isCompleted
    let readHeld = destination[0] == 0x58 && destination[1] == 0x58 && destination[2] == 0x58
    let ackArmed = unsafe { ol_test_stream_ack_barrier_arm() }
    source.cancel()
    let readResumed = unsafe { ol_test_stream_read_barrier_resume() }
    let ackReached = unsafe { ol_test_stream_ack_barrier_wait(5000) }
    let ackPending = !exposed[0].getOrThrow().isCompleted
    let ackCopied = destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58
    let ackResumed = unsafe { ol_test_stream_ack_barrier_resume() }
    let positiveResult: Option<IOException> = positiveTask.await()
    let cancelled = if (let Some(e) <- positiveResult) { e.kind == IOErrorKind.Cancelled } else { false }
    let transferred = if (let Some(e) <- positiveResult) { e.transferred } else { -1 }
    let resultPrefix = destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58

    let tailPayload: Array<Byte> = [0x63]
    let tailWritten = pair.peerWrite(tailPayload)
    let marker: Array<Byte> = [0x64]
    let markerWritten = pair.peerWrite(marker)
    let tail = Array<Byte>(1, repeat: 0)
    let tailCount = spawnScoped { reader.read(tail, options: IOOptions()).await() }.await()
    let next = Array<Byte>(1, repeat: 0)
    let nextCount = spawnScoped { reader.read(next, options: IOOptions()).await() }.await()
    let readerOpen = unsafe { ol_test_fd_is_open(pair.local) }
    let writerOpen = unsafe { ol_test_fd_is_open(pair.peer) }

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    pair.closePeer()

    let tailMatches = tailCount == 1 && tail[0] == 0x63
    let markerMatches = markerWritten == 1 && nextCount == 1 && next[0] == 0x64
    require(emptyPending && emptyCancelled && emptyTransferred == 0 && emptyUntouched,
        "SR-READ-RETIRE: empty pipe read did not cancel with zero consumption")
    require(peerWritten == 2 && tailWritten == 1 && readArmed == 0 && readReached == 1 && consumed == 2,
        "SR-READ-RETIRE: pipe read did not consume the expected positive prefix")
    require(readPending && readHeld && ackArmed == 0 && readResumed == 0 &&
        ackReached == 1 && ackPending && ackCopied && ackResumed == 0,
        "SR-READ-RETIRE: pipe destination changed before retirement or barrier ordering failed")
    require(cancelled && transferred == 2 && resultPrefix,
        "SR-READ-RETIRE: pipe stop did not publish Cancelled(2) with destination abX")
    require(tailMatches && markerMatches && readerOpen == 1 && writerOpen == 1,
        "SR-READ-RETIRE: pipe endpoints did not survive cancellation and continue reading")
    println("[stream] read-stop pipe empty-cancelled=${emptyCancelled} empty-transferred=${emptyTransferred} consumed=${consumed} read-pending=${readPending} read-held=XXX ack-pending=${ackPending} ack-prefix=abX cancelled=${cancelled} transferred=${transferred} result=abX next=c marker=d endpoints-open=${readerOpen},${writerOpen}")
}

func streamReadStop(clock: Clock): Unit {
    streamReadStopTcp(clock)
    streamReadStopPipe(clock)
}

/*
 * SR-COPY: stale generations and same-key foreign records retire without
 * reading a payload, touching the destination or settling the live request.
 */
func streamCopyRecords(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let probe = LinuxProbe()
    let ordinaryBytes: Int64 = 16384
    let ordinaryCompletions: Int64 = 2
    let engine = linuxCombinedWithProbe(EngineLimits(ordinaryBytes, ordinaryCompletions, 2), 4096, 8192,
        clock: clock, probe: Some(probe))
    let views = engine.adoptStream(pair.local, streamCapabilities(true))
    let reader = views.async.reader.getOrThrow()
    let writer = views.async.writer.getOrThrow()

    let firstDestination = Array<Byte>(3, repeat: 0x58)
    let firstPayload: Array<Byte> = [0x61, 0x62]
    let firstPeerWritten = pair.peerWrite(firstPayload)
    probe.trace(1)
    probe.armManaged(LinuxProbe.AfterPublish)
    let firstExposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let firstReady = Latch()
    let firstTask = spawnScoped {
        let operation = reader.read(firstDestination, options: IOOptions())
        firstExposed[0] = Some(operation)
        firstReady.open()
        operation.await()
    }
    firstReady.wait()
    var sealReached = false
    var sealedPending = false
    var busyAtSeal = false
    var busyRejected = false
    let contenderResult = Array<Option<Bool>>(1, repeat: None)
    let contenderDone = Latch()
    try {
        sealReached = probe.waitHitAt(LinuxProbe.AfterPublish)
        if (sealReached) {
            let firstOperationAtSeal = firstExposed[0].getOrThrow()
            sealedPending = !firstOperationAtSeal.isCompleted
            let contenderCompleted = Array<Bool>(1, repeat: false)
            let contenderReady = Latch()
            spawnScoped {
                let contender = reader.read(Array<Byte>(1, repeat: 0x58), options: IOOptions())
                contenderCompleted[0] = contender.isCompleted
                if (!contenderCompleted[0]) { contender.requestCancel() }
                contenderReady.open()
                var refused = false
                try {
                    contender.await()
                } catch (e: IOException) {
                    refused = e.kind == IOErrorKind.Busy && e.transferred == 0
                }
                contenderResult[0] = Some(refused)
                contenderDone.open()
            }
            contenderReady.wait()
            busyAtSeal = contenderCompleted[0]
        }
    } finally {
        probe.releaseStep(LinuxProbe.AfterPublish)
    }
    let firstCount = firstTask.await()
    let firstAwait = "1:await:${firstCount}"
    if (sealReached) {
        contenderDone.wait()
        busyRejected = contenderResult[0].getOrThrow()
    }
    let firstOperationCompleted = firstExposed[0].getOrThrow().isCompleted
    let firstPrefix = firstDestination[0] == 0x61 && firstDestination[1] == 0x62 &&
        firstDestination[2] == 0x58
    let firstBufferGets = unsafe { ol_test_stream_last_buffer_gets(pair.local) }

    let destination = Array<Byte>(3, repeat: 0x58)
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let issued = Latch()
    let pendingTask = spawnScoped {
        let operation = reader.read(destination, options: IOOptions())
        exposed[0] = Some(operation)
        issued.open()
        operation.await()
    }
    issued.wait()
    let liveReadReached = unsafe { ol_test_stream_wait_live_read(pair.local, 5000) }
    let ackBaseline = unsafe { ol_test_stream_injected_ack_count() }
    let freeBaseline = unsafe { ol_test_stream_injected_free_count() }
    let bufferBaseline = unsafe { ol_test_stream_injected_buffer_get_count() }
    let staleOne = unsafe { ol_test_stream_inject_record(pair.local, 1) }
    let staleTwo = unsafe { ol_test_stream_inject_record(pair.local, 1) }
    let sameKeyForeign = unsafe { ol_test_stream_inject_record(pair.local, 2) }
    let recordsRetired = unsafe {
        ol_test_stream_wait_injected_records(ackBaseline + 3, freeBaseline + 3, 5000)
    }
    let pending = !exposed[0].getOrThrow().isCompleted
    let held = destination[0] == 0x58 && destination[1] == 0x58 && destination[2] == 0x58
    let fakeAcks = unsafe { ol_test_stream_injected_ack_count() } - ackBaseline
    let fakeFrees = unsafe { ol_test_stream_injected_free_count() } - freeBaseline
    let fakeBufferGets = unsafe { ol_test_stream_injected_buffer_get_count() } - bufferBaseline

    let replayAckBaseline = unsafe { ol_test_stream_replayed_ack_count() }
    let replayFreeBaseline = unsafe { ol_test_stream_replayed_free_count() }
    let replayBarrierArmed = unsafe { ol_test_stream_replay_barrier_arm() }
    let replayArmed = unsafe { ol_test_stream_replay_next_read(pair.local) }
    let nextPayload: Array<Byte> = [0x63, 0x64]
    let nextPeerWritten = pair.peerWrite(nextPayload)
    let nextCount = pendingTask.await()
    let secondAwait = "2:await:${nextCount}"
    let secondOperationCompleted = exposed[0].getOrThrow().isCompleted
    let nextPrefix = destination[0] == 0x63 && destination[1] == 0x64 && destination[2] == 0x58
    let secondReadBufferGets = unsafe { ol_test_stream_last_buffer_gets(pair.local) }
    let replayReached = unsafe { ol_test_stream_replay_barrier_wait(5000) }

    let thirdDestination = Array<Byte>(3, repeat: 0x58)
    let thirdExposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let thirdIssued = Latch()
    let thirdTask = spawnScoped {
        let operation = reader.read(thirdDestination, options: IOOptions())
        thirdExposed[0] = Some(operation)
        thirdIssued.open()
        operation.await()
    }
    thirdIssued.wait()
    let thirdLiveReadReached = unsafe { ol_test_stream_wait_live_read(pair.local, 5000) }
    let thirdPendingDuringReplay = !thirdExposed[0].getOrThrow().isCompleted
    let thirdHeldDuringReplay = thirdDestination[0] == 0x58 && thirdDestination[1] == 0x58 &&
        thirdDestination[2] == 0x58
    let bufferGetsDuringReplay = unsafe { ol_test_stream_last_buffer_gets(pair.local) }
    let replayBarrierResumed = unsafe { ol_test_stream_replay_barrier_resume() }
    let replayRetired = unsafe {
        ol_test_stream_wait_replayed_records(replayAckBaseline + 1, replayFreeBaseline + 1, 5000)
    }
    let replayAcks = unsafe { ol_test_stream_replayed_ack_count() } - replayAckBaseline
    let replayFrees = unsafe { ol_test_stream_replayed_free_count() } - replayFreeBaseline
    let thirdPendingAfterReplay = !thirdExposed[0].getOrThrow().isCompleted
    let thirdHeldAfterReplay = thirdDestination[0] == 0x58 && thirdDestination[1] == 0x58 &&
        thirdDestination[2] == 0x58
    let bufferGetsAfterReplay = unsafe { ol_test_stream_last_buffer_gets(pair.local) }

    let thirdPayload: Array<Byte> = [0x65, 0x66]
    let thirdPeerWritten = pair.peerWrite(thirdPayload)
    let thirdCount = thirdTask.await()
    let thirdAwait = "3:await:${thirdCount}"
    let thirdOperationCompleted = thirdExposed[0].getOrThrow().isCompleted
    let thirdPrefix = thirdDestination[0] == 0x65 && thirdDestination[1] == 0x66 &&
        thirdDestination[2] == 0x58
    let readBufferGets = unsafe { ol_test_stream_last_buffer_gets(pair.local) }

    let backing: Array<Byte> = [0x53, 0x78, 0x79, 0x7a, 0x45]
    let writeExposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let writeTask = spawnScoped {
        let operation = writer.write(ByteView(backing).slice(1, 3), options: IOOptions())
        writeExposed[0] = Some(operation)
        operation.await()
    }
    let written = writeTask.await()
    let writeAwait = "4:await:${written}"
    let writeOperationCompleted = writeExposed[0].getOrThrow().isCompleted
    let peerBytes = Array<Byte>(3, repeat: 0)
    let peerReadStatus = pair.peerReadExact(peerBytes)
    let writeBufferGets = unsafe { ol_test_stream_last_buffer_gets(pair.local) }
    let sentinelsIntact = backing[0] == 0x53 && backing[1] == 0x78 &&
        backing[2] == 0x79 && backing[3] == 0x7a && backing[4] == 0x45

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    pair.closePeer()

    let writePrefix = peerBytes[0] == 0x78 && peerBytes[1] == 0x79 && peerBytes[2] == 0x7a
    let reissued = nextCount == 2 && thirdCount == 2 && written == 3
    let awaitEvents = "${firstAwait},${secondAwait},${thirdAwait},${writeAwait}"
    let awaitExact = awaitEvents == "1:await:2,2:await:2,3:await:2,4:await:3"
    var publicCompletedCount: Int64 = 0
    if (firstOperationCompleted) { publicCompletedCount++ }
    if (secondOperationCompleted) { publicCompletedCount++ }
    if (thirdOperationCompleted) { publicCompletedCount++ }
    if (writeOperationCompleted) { publicCompletedCount++ }
    println("[stream] copy-events ordinary-completions=${ordinaryCompletions} ordinary-bytes=${ordinaryBytes} seal-reached=${sealReached} sealed-pending=${sealedPending} busy-at-seal=${busyAtSeal} busy-rejected=${busyRejected} first-completed=${firstOperationCompleted} reissued=${reissued} public-completed=${publicCompletedCount} await-exact=${awaitExact} await-events=${awaitEvents}")
    require(sealReached && sealedPending && busyAtSeal && busyRejected &&
        firstOperationCompleted && secondOperationCompleted && thirdOperationCompleted &&
        writeOperationCompleted && reissued && publicCompletedCount == 4 && awaitExact,
        "SR-COPY: per-generation completion lifecycle was incomplete")
    require(firstPeerWritten == 2 && firstCount == 2 && firstPrefix && firstBufferGets == 1,
        "SR-COPY: initial read did not publish the real two-byte prefix")
    require(liveReadReached == 1 && staleOne == 0 && staleTwo == 0 && sameKeyForeign == 0,
        "SR-COPY: did not inject two old records and one same-key foreign record")
    require(recordsRetired == 1 && fakeAcks == 3 && fakeFrees == 3 && fakeBufferGets == 0,
        "SR-COPY: foreign records were not retired without reading their buffers")
    require(pending && held && nextPeerWritten == 2 && nextCount == 2 && nextPrefix &&
        secondReadBufferGets == 1,
        "SR-COPY: foreign records changed the live request or destination")
    require(replayBarrierArmed == 0 && replayArmed == 0 && replayReached == 1 &&
        thirdLiveReadReached == 1 && thirdPendingDuringReplay && thirdHeldDuringReplay &&
        bufferGetsDuringReplay == 0,
        "SR-COPY: same-pointer replay did not pause before the later read was submitted")
    require(replayBarrierResumed == 0 && replayRetired == 1 && replayAcks == 1 && replayFrees == 1 &&
        thirdPendingAfterReplay && thirdHeldAfterReplay && bufferGetsAfterReplay == 0,
        "SR-COPY: same-pointer replay touched the later read or failed to retire")
    require(thirdPeerWritten == 2 && thirdCount == 2 && thirdPrefix && readBufferGets == 1,
        "SR-COPY: later read did not receive its own exact prefix")
    require(written == 3 && peerReadStatus == 0 && writePrefix && sentinelsIntact &&
        writeBufferGets == 1,
        "SR-COPY: TCP subview bounds or request buffer access count was wrong")
    println("[stream] copy-records first-count=${firstCount} first-prefix=${firstPrefix} old-key-inject=${staleOne},${staleTwo} same-key-inject=${sameKeyForeign} fake-pending=${pending} fake-held=${held} fake-retired=${recordsRetired} fake-acks=${fakeAcks} fake-frees=${fakeFrees} fake-buffer-gets=${fakeBufferGets} next-count=${nextCount} next-prefix=${nextPrefix} second-buffer-gets=${secondReadBufferGets} replay-arm=${replayArmed} barrier-arm=${replayBarrierArmed} replay-reached=${replayReached} third-submitted=${thirdLiveReadReached} replay-before-pending=${thirdPendingDuringReplay} replay-before-held=${thirdHeldDuringReplay} replay-before-buffer-gets=${bufferGetsDuringReplay} replay-acks=${replayAcks} replay-frees=${replayFrees} replay-after-pending=${thirdPendingAfterReplay} replay-after-held=${thirdHeldAfterReplay} replay-after-buffer-gets=${bufferGetsAfterReplay} third-count=${thirdCount} third-prefix=${thirdPrefix} read-buffer-gets=${readBufferGets} write-count=${written} write-prefix=${writePrefix} sentinels-intact=${sentinelsIntact} write-buffer-gets=${writeBufferGets}")
}

/* SR-WRITE: the byte count is the real accepted prefix and the peer sees it. */
func streamWriteProgress(clock: Clock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let writer = views.async.writer.getOrThrow()
    let body: Array<Byte> = [0x78, 0x79, 0x7a]
    let written = spawnScoped { writer.write(ByteView(body), options: IOOptions()).await() }.await()
    require(written == 3, "SR-WRITE: write returned the wrong count")
    require(pair.peerRead(3) == "xyz", "SR-WRITE: the peer did not receive the written bytes")

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[stream] write-progress accepted=3 peer-prefix=xyz")
}

/*
 * SR-WRITE: real TCP subview bounds plus a stop that wins after send accepted
 * a strict prefix. The native test barrier makes the arbitration window exact.
 */
const STREAM_STOP_PARTIAL_BYTES: Int64 = 1048576
func streamWriteStopPartial(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let requestBytes = STREAM_STOP_PARTIAL_BYTES
    let reservation = requestBytes + 1024
    let engine = LinuxStreamEngine(limits: EngineLimits(reservation, 8, 4), clock: clock)
    let capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, requestBytes, reservation * 2)
    let views = engine.adopt(pair.local, capabilities)
    let writer = views.async.writer.getOrThrow()

    let smallBacking: Array<Byte> = [0x53, 0x78, 0x79, 0x7a, 0x45]
    let smallWritten = spawnScoped {
        writer.write(ByteView(smallBacking).slice(1, 3), options: IOOptions()).await()
    }.await()
    let smallReceived = Array<Byte>(3, repeat: 0)
    let smallReadStatus = pair.peerReadExact(smallReceived)

    let backing = Array<Byte>(requestBytes + 2, repeat: 0x61)
    backing[0] = 0x53
    backing[backing.size - 1] = 0x45
    let payload = ByteView(backing).slice(1, requestBytes)
    let source = CancellationSource()
    let armed = unsafe { ol_test_write_barrier_arm() }
    let pendingTask = spawnScoped {
        let operation = writer.write(payload, options: IOOptions(token: source.token))
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }

    let reached = unsafe { ol_test_write_barrier_wait(5000) }
    let accepted = unsafe { ol_test_write_barrier_bytes() }
    source.cancel()
    let resumed = unsafe { ol_test_write_barrier_resume() }
    let pending: Option<IOException> = pendingTask.await()
    spawnScoped { views.direct.close() }.await()
    engine.shutdown()

    let readCount = if (accepted > 0 && accepted < requestBytes) { accepted } else { 0 }
    let received = Array<Byte>(readCount, repeat: 0)
    let readStatus = pair.peerReadExact(received)
    let eofStatus = pair.peerExpectEof()
    pair.closePeer()

    let cancelled = if (let Some(e) <- pending) { e.kind == IOErrorKind.Cancelled } else { false }
    let transferred = if (let Some(e) <- pending) { e.transferred } else { -1 }
    var prefixMatches = true
    var index: Int64 = 0
    while (index < readCount) {
        if (received[index] != 0x61) { prefixMatches = false }
        index++
    }

    require(smallWritten == 3 && smallReadStatus == 0, "SR-WRITE: TCP subview write failed")
    require(smallReceived[0] == 0x78 && smallReceived[1] == 0x79 && smallReceived[2] == 0x7a,
        "SR-WRITE: TCP subview included its leading sentinel")
    require(backing[0] == 0x53 && backing[backing.size - 1] == 0x45,
        "SR-WRITE: TCP subview sentinel backing changed")
    require(armed == 0 && reached == 1 && accepted > 0 && accepted < requestBytes,
        "SR-WRITE: TCP write did not expose a real partial-send arbitration window")
    require(resumed == 0, "SR-WRITE: TCP write barrier did not resume")
    require(cancelled && transferred == accepted,
        "SR-WRITE: stop did not win with the exact accepted TCP prefix")
    require(readStatus == 0 && prefixMatches && eofStatus == 1,
        "SR-WRITE: peer bytes differ from the accepted prefix or include extra data")
    println("[stream] write-stop-partial tcp=true accepted=${accepted} transferred=${transferred} cancelled=${cancelled} subview=xyz tail=none")
}

/*
 * A forced non-empty native zero result is WriteZero(0), not EOF or success;
 * a following write proves the stream remains usable.
 */
func streamWriteZero(clock: Clock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let writer = views.async.writer.getOrThrow()
    let rejected: Array<Byte> = [0x78]
    let arm = unsafe { ol_test_write_zero_arm() }
    let failure = spawnScoped {
        let operation = writer.write(ByteView(rejected), options: IOOptions())
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }.await()
    let next: Array<Byte> = [0x7a]
    let nextCount = spawnScoped {
        writer.write(ByteView(next), options: IOOptions()).await()
    }.await()
    let peer = pair.peerRead(1)

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    pair.closePeer()

    let kind = if (let Some(e) <- failure) { e.kind } else { Int32(0) }
    let transferred = if (let Some(e) <- failure) { e.transferred } else { -1 }
    let native = if (let Some(e) <- failure) { e.nativeStatus } else { Int32(-1) }
    require(arm == 0 && kind == IOErrorKind.WriteZero && transferred == 0 && native == 0 &&
        nextCount == 1 && peer == "z",
        "SR-WRITE: a non-empty native zero result was not WriteZero(0) or changed the next write")
    println("[stream] write-zero injected=true kind=write-zero transferred=${transferred} native=${native} recovered=true peer=${peer}")
}

/*
 * Fill a real TCP send queue, hold the write at its first EAGAIN, then reset the
 * peer. EAGAIN must leave the operation pending; the terminal errno carries no
 * invented byte progress.
 */
func streamWriteBackpressureError(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let buffered = unsafe { ol_test_tcp_fill_send_buffer(pair.local) }
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let writer = views.async.writer.getOrThrow()
    let payload: Array<Byte> = [0x74]
    let armed = unsafe { ol_test_write_barrier_arm() }
    let operationSlot = Array<Option<Operation<Int64>>>(1, repeat: None)
    /*
     * The barrier is reached by the poll thread, which can be before the
     * submitting caller resumed from `writer.write`. The handle is therefore
     * published under this latch: reading the slot before it opens would prove
     * nothing about either outcome.
     */
    let issued = Latch()
    let pendingTask = spawnScoped {
        let operation = writer.write(ByteView(payload), options: IOOptions())
        operationSlot[0] = Some(operation)
        issued.open()
        try {
            operation.await()
            Option<IOException>.None
        } catch (e: IOException) {
            Some(e)
        }
    }

    let reached = unsafe { ol_test_write_barrier_wait(5000) }
    let eagain = unsafe { ol_test_write_barrier_bytes() } == -LinuxEagain
    issued.wait()
    let published = operationSlot[0].isSome()
    let pending = match (operationSlot[0]) {
        case Some(operation) => !operation.isCompleted
        case None => false
    }
    let reset = pair.abortPeer()
    if (reset != 0) { pair.closePeer() }
    let resumed = unsafe { ol_test_write_barrier_resume() }
    let failure = pendingTask.await()

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    pair.closePeer()

    let transferred = if (let Some(e) <- failure) { e.transferred } else { -1 }
    let native = if (let Some(e) <- failure) { e.nativeStatus } else { Int32(0) }
    let terminalError = if (let Some(e) <- failure) {
        e.kind == IOErrorKind.Other && e.transferred == 0 &&
            (e.nativeStatus == LinuxEpipe || e.nativeStatus == LinuxEconnreset)
    } else {
        false
    }
    require(buffered > 0 && armed == 0 && reached == 1 && eagain && issued.isOpen() && published && pending &&
        reset == 0 && resumed == 0 && terminalError,
        "SR-WRITE: TCP backpressure did not remain pending through EAGAIN and report the reset without progress")
    println("[stream] write-backpressure buffered=${buffered} eagain=${eagain} published=${published} pending=${pending} reset=${reset == 0} error=${terminalError} transferred=${transferred} native=${native}")
}

/*
 * SR-HALF: ending the write direction leaves the read direction live, and the
 * peer observes EOF rather than a closed endpoint.
 */
func streamHalfClose(clock: Clock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let writer = views.async.writer.getOrThrow()
    let reader = views.async.reader.getOrThrow()
    let body: Array<Byte> = [0x61, 0x62]
    require(spawnScoped { writer.write(ByteView(body), options: IOOptions()).await() }.await() == 2, "SR-HALF: write failed")
    spawnScoped { writer.shutdownWrite(options: IOOptions()).await() }.await()
    require(pair.peerRead(2) == "ab", "SR-HALF: the peer lost the pre-close prefix")
    /* Peer sees EOF after draining what was accepted. */
    require(pair.peerRead(1) == "", "SR-HALF: the peer did not see EOF after the half-close")
    /* The read direction is still usable on the same resource. */
    require(!views.direct.isClosed(), "SR-HALF: a half-close closed the resource")
    let destination = Array<Byte>(2, repeat: 0)
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let issued = Latch()
    let pending = spawnScoped {
        let op = reader.read(destination, options: IOOptions())
        exposed[0] = Some(op)
        issued.open()
        op.await()
    }
    issued.wait()
    require(!exposed[0].getOrThrow().isCompleted, "SR-HALF: read completed before peer data")
    require(pair.peerWrite("cd") == 2, "SR-HALF: peer could not write to the live read direction")
    require(pending.await() == 2 && destination[0] == 0x63, "SR-HALF: the read direction did not survive")

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[stream] half-close write-finished read-live peer-eof")
}
/*
 * SR-HALF-STOP: pre-cancel and write-slot Busy must not perform SHUT_WR.
 * A real TCP send barrier fixes Busy against a positive, unsettled write.
 */
func streamHalfStop(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let requestBytes = STREAM_STOP_PARTIAL_BYTES
    let reservation = requestBytes + 1024
    let engine = LinuxStreamEngine(limits: EngineLimits(reservation, 8, 4), clock: clock)
    let capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, requestBytes, reservation * 2)
    let views = engine.adopt(pair.local, capabilities)
    let writer = views.async.writer.getOrThrow()
    let directWriter = views.direct.writer.getOrThrow()
    var barrierArmed = false
    var barrierReleased = false

    try {
        let cancelled = CancellationSource()
        cancelled.cancel()
        expectIO(IOErrorKind.Cancelled, 0, { =>
            spawnScoped {
                writer.shutdownWrite(options: IOOptions(token: cancelled.token)).await()
                ()
            }.await()
        })
        expectIO(IOErrorKind.Cancelled, 0, { =>
            spawnScoped {
                directWriter.shutdownWrite(options: IOOptions(token: cancelled.token))
                ()
            }.await()
        })
        require(unsafe { ol_test_stream_shutdown_write_calls() } == 0,
            "SR-HALF-STOP: pre-cancel issued native SHUT_WR")
        require(!views.direct.isClosed() && unsafe { ol_test_fd_is_open(pair.local) } == 1,
            "SR-HALF-STOP: pre-cancel released the TCP endpoint")

        let prePayload: Array<Byte> = [0x70]
        require(spawnScoped { writer.write(ByteView(prePayload), options: IOOptions()).await() }.await() == 1,
            "SR-HALF-STOP: pre-cancel changed the write direction")
        let preReceived = Array<Byte>(1, repeat: 0)
        require(pair.peerReadExact(preReceived) == 0 && preReceived[0] == 0x70,
            "SR-HALF-STOP: post-cancel write did not reach the peer")

        let backing = Array<Byte>(requestBytes, repeat: 0x61)
        let armed = unsafe { ol_test_write_barrier_arm() }
        barrierArmed = armed == 0
        require(barrierArmed, "SR-HALF-STOP: TCP write barrier did not arm")
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let issued = Latch()
        let pendingTask = spawnScoped {
            let operation = writer.write(ByteView(backing), options: IOOptions())
            exposed[0] = Some(operation)
            issued.open()
            operation.await()
        }
        issued.wait()
        let reached = unsafe { ol_test_write_barrier_wait(5000) }
        let accepted = unsafe { ol_test_write_barrier_bytes() }
        require(reached == 1 && accepted > 0 && accepted < requestBytes &&
            !exposed[0].getOrThrow().isCompleted,
            "SR-HALF-STOP: no positive unsettled TCP write was held")
        require(unsafe { ol_test_stream_shutdown_write_calls() } == 0,
            "SR-HALF-STOP: write barrier already observed SHUT_WR")

        expectIO(IOErrorKind.Busy, 0, { =>
            spawnScoped {
                writer.shutdownWrite(options: IOOptions()).await()
                ()
            }.await()
        })
        expectIO(IOErrorKind.Busy, 0, { =>
            spawnScoped {
                directWriter.shutdownWrite(options: IOOptions())
                ()
            }.await()
        })
        require(unsafe { ol_test_stream_shutdown_write_calls() } == 0,
            "SR-HALF-STOP: Busy refusal issued native SHUT_WR")

        let received = Array<Byte>(requestBytes, repeat: 0)
        let readStatus = Array<Int32>(1, repeat: -1)
        let readStarted = Latch()
        let peerReadTask = spawnScoped {
            readStarted.open()
            readStatus[0] = pair.peerReadExact(received)
        }
        readStarted.wait()

        let resumed = unsafe { ol_test_write_barrier_resume() }
        barrierReleased = resumed == 0
        require(barrierReleased, "SR-HALF-STOP: TCP write barrier did not resume")
        let firstWritten = pendingTask.await()
        require(firstWritten == accepted && firstWritten < requestBytes,
            "SR-HALF-STOP: released write did not return the observed prefix")
        let totalWritten = spawnScoped {
            var transferred = firstWritten
            while (transferred < requestBytes) {
                let offset = transferred
                let remaining = requestBytes - transferred
                let count = directWriter.write(ByteView(backing).slice(offset, remaining), options: IOOptions())
                require(count > 0 && count <= remaining, "SR-HALF-STOP: continuation write made invalid progress")
                transferred += count
            }
            transferred
        }.await()
        peerReadTask.await()
        var payloadMatches = true
        var index: Int64 = 0
        while (index < requestBytes) {
            if (received[index] != 0x61) { payloadMatches = false }
            index++
        }
        require(readStatus[0] == 0 && totalWritten == requestBytes && payloadMatches,
            "SR-HALF-STOP: Busy changed or truncated the accepted write")
        require(unsafe { ol_test_stream_shutdown_write_calls() } == 0,
            "SR-HALF-STOP: Busy queued a deferred native SHUT_WR")

        spawnScoped { writer.shutdownWrite(options: IOOptions()).await() }.await()
        let shutdownCalls = unsafe { ol_test_stream_shutdown_write_calls() }
        let fdOpen = unsafe { ol_test_fd_is_open(pair.local) }
        let peerEof = pair.peerExpectEof()
        require(shutdownCalls == 1 && fdOpen == 1 && !views.direct.isClosed() && peerEof == 1,
            "SR-HALF-STOP: later half-close did not preserve ownership and deliver EOF")
        println("[stream] half-stop pre-cancel=async,direct busy=async,direct shutdown-calls=${shutdownCalls} write=complete peer-eof=${peerEof} fd-open=${fdOpen}")
    } finally {
        if (barrierArmed && !barrierReleased) {
            unsafe { ol_test_write_barrier_resume(); () }
        }
        try {
            spawnScoped { views.direct.close() }.await()
        } finally {
            try {
                engine.shutdown()
            } finally {
                pair.closePeer()
            }
        }
    }
}


/* SR-CLOSE: repeating the close releases once and the resource stays Closed. */
func streamCloseJoin(clock: Clock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    spawnScoped { views.direct.close() }.await()
    require(views.direct.isClosed(), "SR-CLOSE: close did not take effect")
    let closedFd = unsafe { ol_test_fd_is_open(pair.local) }
    require(closedFd == 0, "SR-CLOSE: the first close did not release the descriptor")
    require(unsafe { dup2(pair.peer, pair.local) } == pair.local,
        "SR-CLOSE: could not reuse the released descriptor number")
    spawnScoped { views.direct.close() }.await()
    require(views.direct.isClosed(), "SR-CLOSE: a repeated close changed state")
    let fdStillOpen = unsafe { ol_test_fd_is_open(pair.local) }
    require(fdStillOpen == 1, "SR-CLOSE: repeated close released the reused descriptor")
    let releasedOnce = closedFd == 0 && fdStillOpen == 1
    let refused = spawnScoped {
        try {
            views.direct.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: IOOptions())
            false
        } catch (e: IOException) { e.kind == IOErrorKind.Closed }
    }.await()
    require(refused, "SR-CLOSE: a closed stream did not report Closed")

    unsafe { close(pair.local); () }
    pair.closePeer()
    engine.shutdown()
    println("[stream] close repeat=noop released-once=${releasedOnce} later=Closed")
}

/*
 * SR-CLOSE-RESERVE (P004/S002/T001): a future-deadline wake registration
 * fails after terminal admission. The original error remains visible only
 * after the owned stream descriptor has retired.
 */
func streamCloseReserve(clock: ManualClock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let expected = IllegalStateException("clock schedule failure sentinel")
    clock.failNextSchedule(expected)
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    var failurePreserved = false
    var isClosed = false
    var releasedOnce = false
    var repeatSafe = false
    try {
        failurePreserved = spawnScoped {
            try {
                views.async.close(options: options).await()
                false
            } catch (e: Exception) {
                refEq(e, expected)
            }
        }.await()
        require(failurePreserved, "SR-CLOSE-RESERVE: close lost the original schedule error")
        isClosed = views.direct.isClosed()
        require(isClosed, "SR-CLOSE-RESERVE: schedule failure prevented terminal close")
        let firstFdOpen = unsafe { ol_test_fd_is_open(pair.local) }
        require(firstFdOpen == 0, "SR-CLOSE-RESERVE: first close did not release the descriptor")
        require(unsafe { dup2(pair.peer, pair.local) } == pair.local,
            "SR-CLOSE-RESERVE: could not reuse the released descriptor number")
        spawnScoped { views.direct.close() }.await()
        let reusedFdOpen = unsafe { ol_test_fd_is_open(pair.local) }
        repeatSafe = reusedFdOpen == 1
        require(repeatSafe, "SR-CLOSE-RESERVE: repeated close released the reused descriptor")
        releasedOnce = firstFdOpen == 0 && reusedFdOpen == 1
        println("[stream] close-reserve wake-failure=original-identity closed=${isClosed} released-once=${releasedOnce} repeat-safe=${repeatSafe}")
    } finally {
        unsafe { close(pair.local); () }
        pair.closePeer()
        engine.shutdown()
    }
}


/*
 * SR-COMPLETE-ADMIT (R1): a request that just finished must not make the next
 * call see `Busy(0)`. The resources are returned in the same commit that makes
 * the result visible, so completion and re-admission cannot interleave.
 *
 * The window is exercised by issuing the successor immediately after `await`
 * returns, with credit for exactly one ordinary request: if the old one still
 * held its slot at that point the successor would be refused.
 */
func streamReAdmit(clock: Clock): Unit {
    let pair = StreamPair()
    /* Exactly one ordinary completion and one slot's worth of bytes. */
    let engine = LinuxStreamEngine(limits: EngineLimits(8192, 1, 4), clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let writer = views.async.writer.getOrThrow()
    let first: Array<Byte> = [0x61, 0x62]
    require(spawnScoped { writer.write(ByteView(first), options: IOOptions()).await() }.await() == 2,
        "SR-COMPLETE-ADMIT: the first write did not complete")
    /* The predecessor is observably complete; its slot must already be free. */
    let second: Array<Byte> = [0x63, 0x64]
    let again = spawnScoped {
        try {
            writer.write(ByteView(second), options: IOOptions()).await()
        } catch (e: IOException) { Int64(-e.kind) }
    }.await()
    require(again == 2, "SR-COMPLETE-ADMIT: the successor was refused by the finished request's slot")
    require(pair.peerRead(4) == "abcd", "SR-COMPLETE-ADMIT: the peer did not receive both writes in order")

    spawnScoped { views.direct.close() }.await()
    pair.closePeer()
    engine.shutdown()
    println("[stream] re-admit predecessor-released credit=1 next=accepted")
}

private func streamStandaloneExit(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    var adopted = false
    var paused = false
    var joinHeld = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let views = engine.adopt(pair.local, streamCapabilities(true))
        adopted = true
        let destination = Array<Byte>(1, repeat: 0x58)
        require(unsafe { ol_test_stream_read_barrier_arm_point(2) } == 0, "Could not gate empty TCP read")
        paused = true
        let reading = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { =>
                views.direct.reader.getOrThrow().read(destination, options: IOOptions())
                ()
            })
        }
        require(unsafe {
            ol_test_stream_read_barrier_wait(5000) == 1 && ol_test_stream_read_barrier_bytes() == -11
        }, "Standalone TCP read did not reach kernel EAGAIN")
        eprintln("[stream] standalone-exit tcp active-read=1")
        require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "Could not resume empty TCP read")
        paused = false
        require(armStreamJoinForQualification(), "Could not hold the native manager before join")
        joinHeld = true
        let returned = Latch()
        let retirement = spawn { engine.shutdown(); returned.open() }
        reading.await()
        require(waitStreamJoinForQualification() && !returned.isOpen() && views.direct.isClosed(),
            "Managed shutdown did not wait cooperatively for the independent native join confirmation")
        eprintln("[stream] standalone-exit native-quiescent=1 join=pending managed=responsive")
        releaseStreamJoinForQualification()
        joinHeld = false
        retirement.get()
        let local = unsafe { ol_test_fd_is_open(pair.local) }
        let peer = unsafe { ol_test_fd_is_open(pair.peer) }
        require(local == 0 && peer == 1 && views.direct.isClosed() && destination[0] == 0x58,
            "Standalone shutdown did not retire its live operation and release only the owned fd")
        eprintln("[stream] standalone-exit tcp result=Closed(0) local-open=${local} peer-open=${peer}")
    } finally {
        if (paused) { unsafe { ol_test_stream_read_barrier_resume(); () } }
        if (joinHeld) { releaseStreamJoinForQualification() }
        engine.shutdown()
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
    }
}

func runStreamScenarios(scenario: String, clock: ManualClock): Bool {
    match (scenario) {
        case "stream-allocation" =>
            streamAllocation(clock)
            true
        case "stream-pipe-reserved-close" =>
            streamPipeReservedClose(clock)
            true
        case "stream-unknown-progress" =>
            streamUnknownProgress(clock)
            true
        case "stream-notify-disconnect" =>
            streamNotifyDisconnect(clock)
            true
        case "stream-cause-partial" =>
            streamLateCause(clock, true)
            true
        case "stream-cause-stop-wake" =>
            streamLateCause(clock, true, breakAfterSubmit: true)
            true
        case "stream-cause-reset" =>
            streamLateCause(clock, false)
            true
        case "stream-permit-tcp" =>
            let pair = TcpStreamPair()
            streamPermitOrder(clock, pair.local, 2, streamCapabilities(true),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-permit-pipe" =>
            let pair = PipeStreamPair()
            streamPermitOrder(clock, pair.local, 1, streamCapabilities(false),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-read-interrupt" =>
            streamReadInterrupt(clock)
            true
        case "stream-write-retries" =>
            streamWriteRetries(clock)
            true
        case "stream-exhausted-shutdown" =>
            streamExhaustedShutdown(clock)
            true
        case "stream-exit-standalone" =>
            streamStandaloneExit(clock)
            true
        case "stream-clock-tcp" =>
            streamClockTcp(clock)
            true
        case "stream-clock-pipe" =>
            streamClockPipe(clock)
            true
        case "stream-re-admit" =>
            streamReAdmit(clock)
            true
        case "stream-successors" =>
            streamSuccessors(clock)
            true
        case "stream-dropped-tcp" =>
            let pair = TcpStreamPair()
            streamDroppedScope(clock, pair.local, "tcp", streamCapabilities(true),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-dropped-pipe" =>
            let pair = PipeStreamPair()
            streamDroppedScope(clock, pair.local, "pipe", streamCapabilities(false),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-independent-reads" =>
            streamIndependentReads(clock)
            true
        case "stream-observers" =>
            streamObservers(clock)
            true
        case "stream-read-eof" =>
            let pair = TcpStreamPair()
            streamReadEof(clock, pair.local, 2, streamCapabilities(true),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-read-eof-pipe" =>
            let pair = PipeStreamPair()
            streamReadEof(clock, pair.local, 1, streamCapabilities(false),
                { bytes => pair.peerWrite(bytes) }, { => pair.closePeer() })
            true
        case "stream-read-stop" =>
            streamReadStop(clock)
            true
        case "stream-copy-records" =>
            streamCopyRecords(clock)
            true
        case "stream-write-progress" =>
            streamWriteProgress(clock)
            true
        case "stream-write-stop-partial" =>
            streamWriteStopPartial(clock)
            true
        case "stream-write-zero" =>
            streamWriteZero(clock)
            true
        case "stream-write-backpressure-error" =>
            streamWriteBackpressureError(clock)
            true
        case "stream-half-close" =>
            streamHalfClose(clock)
            true
        case "stream-half-stop" =>
            streamHalfStop(clock)
            true
        case "stream-close-join" =>
            streamCloseJoin(clock)
            true
        case "stream-close-errors" =>
            streamCloseErrors(clock)
            true
        case "stream-half-compete" =>
            streamHalfCompete(clock)
            true
        case "stream-half-failure" =>
            streamHalfFailure(clock)
            true
        case "stream-close-reserve" =>
            streamCloseReserve(clock)
            true
        case _ => false
    }
}
