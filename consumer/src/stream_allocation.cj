package oros_consumer

import oros.concurrent.spawnScoped
import oros.io.*
import oros.time.Clock
import oros_linux.{LinuxStreamEngine, armStreamAuthorityForQualification, takeStreamAllocationFailureForQualification}

foreign {
    func ol_test_stream_fail_next_allocation(): Int32
}

func streamAllocation(clock: Clock): Unit {
    let pair = TcpStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(4096, 1, 1), clock: clock)
    let originalError = streamRegistrationOutOfMemory()
    var adopted = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let views = engine.adopt(pair.local, streamCapabilities(true))
        adopted = true
        let asyncReader = views.async.reader.getOrThrow()
        let directReader = views.direct.reader.getOrThrow()
        spawnScoped {
            let destination = Array<Byte>(2, repeat: 0x58)
            require(unsafe { ol_test_stream_fail_next_allocation() } == 0, "Native refusal was not armed")
            let allocation = asyncReader.read(destination, options: IOOptions())
            require(allocation.isCompleted, "Failed preparation could not publish through reserved storage")
            let original = takeStreamAllocationFailureForQualification()
            var observed: Int64 = 0
            for (_ in 0..2) {
                try { allocation.await(); () }
                catch (error: Exception) { if (refEq(error, original)) { observed++ } }
            }
            require(observed == 2, "Native refusal did not preserve its original exception")
            eprintln("[stream] alloc native=1 original-observations=${observed}")

            armStreamAuthorityForQualification(originalError)
            let direct = try { directReader.read(destination, options: IOOptions()); false }
            catch (error: Error) { refEq(error, originalError) }
            require(direct, "Preparation error lost its original identity in Direct")
            let (credits, bytes) = hostLedgerForQualification()
            require(credits == 0 && bytes == 0 && destination[0] == 0x58 && destination[1] == 0x58,
                "Failed preparation modified its destination or left the only credit held")
            eprintln("[stream] alloc preparation=2 direct-original=${direct} ledger=${credits},${bytes}")

            let payload: Array<Byte> = [0x61]
            require(pair.peerWrite(payload) == 1, "Could not feed retry")
            let count = directReader.read(destination, options: IOOptions())
            require(count == 1 && destination[0] == 0x61 && destination[1] == 0x58,
                "Retry did not reuse the slot and deliver just its byte")
            eprintln("[stream] alloc retry=3 transferred=${count} result=aX")
            views.direct.close()
        }.await()
    } finally {
        engine.shutdown()
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
    }
}

func streamPipeReservedClose(clock: Clock): Unit {
    let pipe = PipeStreamPair()
    let engine = LinuxStreamEngine(limits: EngineLimits(8192, 1, 2), clock: clock)
    var readAdopted = false
    var writeAdopted = false
    var reused = false
    unsafe { ol_stream_trace_set(3) }
    try {
        let input = engine.adopt(pipe.local, streamCapabilities(false))
        readAdopted = true
        let output = engine.adopt(pipe.peer, CapabilitySet(CapabilitySet.StreamWriteOperations, 2048, 4096))
        writeAdopted = true
        let writer = output.async.writer.getOrThrow()
        let reader = input.direct.reader.getOrThrow()
        spawnScoped { writer.shutdownWrite(options: IOOptions()).await() }.await()
        require(!output.direct.isClosed() && unsafe { ol_test_fd_is_open(pipe.peer) } == 0,
            "Pipe half-close did not release only its write fd")
        reused = unsafe { dup2(pipe.local, pipe.peer) } == pipe.peer
        require(reused, "Could not reuse the released write fd")
        spawnScoped {
            require(unsafe { ol_test_stream_fail_next_allocation() } == 0, "Could not arm refusal")
            output.async.close().await()
            require(output.direct.isClosed() && unsafe { ol_test_fd_is_open(pipe.peer) } == 1,
                "Full close did not settle or released the reused write fd")
            output.direct.close()
            require(unsafe { ol_test_fd_is_open(pipe.peer) } == 1, "Repeated close released a caller fd")
            let data = Array<Byte>(1, repeat: 0x58)
            let failed = try {
                reader.read(data, options: IOOptions())
                false
            } catch (err: Exception) {
                refEq(err, takeStreamAllocationFailureForQualification())
            }
            require(failed && data[0] == 0x58,
                "Close consumed the allocation refusal intended to witness an ordinary allocation")
            let eof = reader.read(data, options: IOOptions())
            require(eof == 0 && data[0] == 0x58, "The other binding did not observe true EOF")
            eprintln("[stream] pipe-terminal fd=${pipe.peer} close=closed repeat=closed reused-fd=open refusal=original eof=${eof}")
            input.direct.close()
        }.await()
    } finally {
        engine.shutdown()
        if (!readAdopted) { unsafe { close(pipe.local); () } }
        if (!writeAdopted || reused) { unsafe { close(pipe.peer); () } }
    }
}
