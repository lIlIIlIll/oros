/*
 * End-to-end stream obligations through the public host surface.
 *
 * The fixture creates a real connected socketpair with the native lane and
 * adopts one end; the other end stays a plain descriptor this file writes and
 * reads directly, standing in for the peer application.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros_linux.{LinuxStreamEngine, LinuxProbe}
import oros.time.Clock

const AF_UNIX: Int32 = 1
const SOCK_STREAM: Int32 = 1

foreign {
    func socketpair(domain: Int32, kind: Int32, protocol: Int32, fds: CPointer<Int32>): Int32
    func write(fd: Int32, buffer: CPointer<UInt8>, count: Int64): Int64
    func read(fd: Int32, buffer: CPointer<UInt8>, count: Int64): Int64
    func close(fd: Int32): Int32
    func dup2(oldfd: Int32, newfd: Int32): Int32
    func ol_test_fd_is_open(fd: Int32): Int32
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

func streamCapabilities(duplex: Bool): CapabilitySet {
    if (duplex) { CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 8192) }
    else { CapabilitySet(CapabilitySet.StreamReadOperations, 4096, 8192) }
}

/*
 * SR-EOF through the host: an empty socket does not decide a read, a positive
 * prefix does, and a real peer close is a successful zero.
 */
func streamReadEof(clock: Clock): Unit {
    let pair = StreamPair()
    let engine = LinuxStreamEngine(clock: clock)
    let views = engine.adopt(pair.local, streamCapabilities(true))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(2, repeat: 0)

    /*
     * Peer writes only after the scoped read has been published through a
     * latch; the parent checks the operation is still undecided before writing.
     */
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let issued = Latch()
    let pending = spawnScoped {
        /* Issued inside the scope: admission requires a registered owner. */
        let op = reader.read(destination, options: IOOptions())
        exposed[0] = Some(op)
        issued.open()
        op.await()
    }
    issued.wait()
    require(!exposed[0].getOrThrow().isCompleted,
        "SR-EOF: an empty socket decided the read")
    require(pair.peerWrite("ab") == 2, "SR-EOF: peer write failed")
    require(pending.await() == 2, "SR-EOF: prefix read returned the wrong count")
    require(destination[0] == 0x61 && destination[1] == 0x62, "SR-EOF: prefix bytes are wrong")

    /* Real EOF: the peer closes, the next read succeeds with zero. */
    pair.closePeer()
    let eof = Array<Byte>(2, repeat: 0)
    require(spawnScoped { reader.read(eof, options: IOOptions()).await() }.await() == 0, "SR-EOF: real EOF was not a zero read")
    require(eof[0] == 0, "SR-EOF: EOF wrote into the destination")

    spawnScoped { views.direct.close() }.await()
    engine.shutdown()
    println("[stream] read-eof prefix=2 eof=0 empty-undecided")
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

func runStreamScenarios(scenario: String, clock: Clock): Bool {
    match (scenario) {
        case "stream-re-admit" =>
            streamReAdmit(clock)
            true
        case "stream-read-eof" =>
            streamReadEof(clock)
            true
        case "stream-write-progress" =>
            streamWriteProgress(clock)
            true
        case "stream-half-close" =>
            streamHalfClose(clock)
            true
        case "stream-close-join" =>
            streamCloseJoin(clock)
            true
        case _ => false
    }
}
