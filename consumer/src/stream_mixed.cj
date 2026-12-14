/*
 * R2: a real file driver and a real stream driver on one host.
 *
 * Every case here goes through `LinuxCombined`, so the file request and the
 * stream request draw on the same ordinary credit, the same byte budget and the
 * same binding count. A single-lane engine or a managed stand-in would not
 * share any of those, so it cannot reproduce these outcomes.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros_linux.{LinuxCombined, LinuxProbe, LinuxStreamEngine, linuxCombinedWithProbe, armLinuxExitForQualification, waitCombinedFollowerForQualification,
    waitStreamDestroyForQualification, releaseStreamDestroyForQualification}
import oros_linux.{armFileStartupForQualification, armStreamStartupForQualification, fileStartupRolledBackForQualification}
import oros_linux.{armMixedFileWakeForQualification, disconnectMixedFileWakeForQualification,
    disconnectStreamCompletionForQualification, waitStreamNotifyForQualification, waitCombinedStopForQualification,
    waitStreamDestroyDoneForQualification}
import oros.time.Clock
import std.sync.Monitor
import std.time.MonoTime

foreign {
    func ol_stream_trace_set(level: Int32): Unit
    func ol_test_stream_fd_kind(fd: Int32): Int32
    func ol_stream_request_overhead(): Int64
    func ol_test_stream_status_flags(fd: Int32, makeBlocking: Int32): Int32
}

/* Waiting for a managed child to submit must not park a scheduler thread in C. */
func waitStreamProbe(check: () -> Int32): Int32 {
    let started = MonoTime.now()
    while (MonoTime.now() - started < Duration.second * 5) {
        let ready = check()
        if (ready != 0) { return ready }
        sleep(Duration.millisecond)
    }
    0
}

func waitStreamLiveRead(fd: Int32): Int32 { waitStreamProbe({ => unsafe { ol_test_stream_wait_live_read(fd, 0) } }) }
func waitStreamReadEagain(fd: Int32): Int32 { waitStreamProbe({ => unsafe { ol_test_stream_wait_read_eagain(fd, 0) } }) }
func waitStreamAckBarrier(): Int32 { waitStreamProbe({ => unsafe { ol_test_stream_ack_barrier_wait(0) } }) }
func waitStreamWriteBarrier(): Int32 { waitStreamProbe({ => unsafe { ol_test_write_barrier_wait(0) } }) }

private class MixedEndpoint {
    let fd: Int32
    let name: String
    let capabilities: CapabilitySet
    let peerWrite: (Array<Byte>) -> Int64
    private let closePeer: () -> Unit
    private var adopted = false

    init(tcp: Bool) {
        /* Both read directions reserve 4096; TCP splits an 8192-byte budget. */
        if (tcp) {
            let pair = TcpStreamPair()
            fd = pair.local
            name = "tcp"
            capabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, 2048, 8192)
            peerWrite = { bytes => pair.peerWrite(bytes) }
            closePeer = { => pair.closePeer() }
        } else {
            let pair = PipeStreamPair()
            fd = pair.local
            name = "pipe"
            capabilities = CapabilitySet(CapabilitySet.StreamReadOperations, 2048, 4096)
            peerWrite = { bytes => pair.peerWrite(bytes) }
            closePeer = { => pair.closePeer() }
        }
    }

    func checkKernelKind(): Int32 {
        let kind = unsafe { ol_test_stream_fd_kind(fd) }
        require(kind == (if (name == "tcp") { 2i32 } else { 1i32 }), "Mixed endpoint has the wrong kernel type")
        kind
    }

    func adopt(engine: LinuxCombined, profile!: Option<CapabilitySet> = None): StreamViews {
        let declared = if (let Some(chosen) <- profile) { chosen } else { capabilities }
        let stream = engine.adoptStream(fd, declared)
        adopted = true
        stream
    }

    func adoptStandalone(engine: LinuxStreamEngine): StreamViews {
        let stream = engine.adopt(fd, capabilities)
        adopted = true
        stream
    }

    func release(): Unit {
        if (!adopted) { unsafe { close(fd); () } }
        closePeer()
    }
}

private func mixedRefuse(tag: String, phase: String, held: (Int64, Int64), destination: Array<Byte>,
    call: () -> Int64): Unit {
    let (_, before) = hostCallsForQualification()
    qualificationLogLine("[stream] mixed-refusal begin ${tag} phase=${phase}")
    spawnScoped { expectIO(IOErrorKind.Busy, 0, { => call(); () }) }.await()
    let (_, after) = hostCallsForQualification()
    let (credits, bytes) = hostLedgerForQualification()
    let (heldCredit, heldBytes) = held
    require(destination[0] == 0x58 && after == before && credits == heldCredit && bytes == heldBytes,
        "Refused read reached the provider or changed the destination or ledger")
    qualificationLogLine("[stream] mixed-refusal end ${tag} phase=${phase} invoke-delta=${after - before} held=${credits},${bytes}")
}

private func mixedBudget(filePath: String, clock: Clock, endpoint: MixedEndpoint, fileFirst: Bool,
    mode: String): Unit {
    let allowsBoth = mode == "stream-mixed-slack"
    let byteLimit: Int64 = if (mode == "stream-mixed-bytes") { 8192 } else { 16384 }
    let creditLimit: Int64 = if (mode == "stream-mixed-credit") { 1 } else { 2 }
    let probe = LinuxProbe()
    probe.trace(3)
    let combined = linuxCombinedWithProbe(EngineLimits(byteLimit, creditLimit, 2), 4096, 8192, clock: clock, probe: Some(probe))
    let ownerMayExit = Latch()
    try {
        let file = combined.openFile(filePath)
        let kernel = endpoint.checkKernelKind()
        let stream = endpoint.adopt(combined)
        let fileBytes = Array<Byte>(1, repeat: 0x58)
        let streamBytes = Array<Byte>(1, repeat: 0x58)
        let streamRead = stream.direct.reader.getOrThrow()
        let contenderBytes = if (fileFirst) { streamBytes } else { fileBytes }
        let contend = { =>
            if (fileFirst) { streamRead.read(streamBytes, options: IOOptions()) }
            else { file.direct.readAt(0, fileBytes) }
        }
        let prefix: Array<Byte> = [0x61]
        let issued = Latch()
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let order = if (fileFirst) { "file" } else { "stream" }
        let tag = "${endpoint.name} first=${order}"
        if (allowsBoth) {
            if (fileFirst) { probe.arm(LinuxProbe.BeforeClaim) }
        } else if (fileFirst) {
            probe.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.AfterPublish])
        } else {
            probe.armManaged(LinuxProbe.AfterPublish)
        }
        let owner = spawnScoped {
            let op = if (fileFirst) { file.async.readAt(0, fileBytes) }
                else { stream.async.reader.getOrThrow().read(streamBytes, options: IOOptions()) }
            exposed[0] = Some(op)
            issued.open()
            try { op.await() } finally { ownerMayExit.wait() }
        }
        issued.wait()
        if (fileFirst) {
            probe.waitHit()
            /* If a regression admits the peer, it must return, not time out. */
            require(endpoint.peerWrite(prefix) == 1, "Could not seed the real peer")
        } else {
            require((waitStreamLiveRead(endpoint.fd) == 1), "Stream read not submitted")
        }
        require(!exposed[0].getOrThrow().isCompleted, "First read did not hold a live request")
        let (heldCredit, heldBytes) = hostLedgerForQualification()
        require(heldCredit == 1 && heldBytes == (if (fileFirst) { 8192 } else { 4096 }),
            "Wrong charged bytes or credit for the first direction")
        let peerCount = if (allowsBoth) {
            let n = spawnScoped { contend() }.await()
            require(n == 1 && !exposed[0].getOrThrow().isCompleted,
                "A second valid request did not complete with the first still pending")
            qualificationLogLine("[stream] mixed-slack ${tag} kernel=${kernel} bytes=${byteLimit} credits=${creditLimit} held=${heldCredit},${heldBytes} peer-before-retire=${n}")
            n
        } else {
            mixedRefuse(tag, "live", (heldCredit, heldBytes), contenderBytes, contend)
            0
        }
        if (fileFirst) { probe.releaseNative() }
        else { require(endpoint.peerWrite(prefix) == 1, "Could not release the held stream read") }
        if (!allowsBoth) {
            require(probe.waitHitAt(LinuxProbe.AfterPublish), "First native record did not reach its seal")
            let (sealedCredit, sealedBytes) = hostLedgerForQualification()
            require(!exposed[0].getOrThrow().isCompleted && sealedCredit == heldCredit && sealedBytes == heldBytes,
                "An attached authority did not retain its original charge at the seal")
            mixedRefuse(tag, "sealed", (sealedCredit, sealedBytes), contenderBytes, contend)
            probe.releaseStep(LinuxProbe.AfterPublish)
        }
        let count = spawnScoped { exposed[0].getOrThrow().await() }.await()
        let (releasedCredit, releasedBytes) = hostLedgerForQualification()
        require(count == 1 && releasedCredit == 0 && releasedBytes == 0, "Public result preceded ledger return")
        let reused = if (allowsBoth) { peerCount } else { spawnScoped { contend() }.await() }
        require(reused == 1 && streamBytes[0] == 0x61 && fileBytes[0] == 0x41,
            "The refused side did not reuse credit or receive its original byte")
        ownerMayExit.open()
        require(owner.await() == count, "The original owner did not see the same read result")
        qualificationLogLine("[stream] mixed-ledger ${tag} kernel=${kernel} byte-limit=${byteLimit} credit-limit=${creditLimit} held=${heldCredit},${heldBytes} public=${count} returned=${releasedCredit},${releasedBytes} peer-count=${reused}")
    } finally {
        probe.release()
        ownerMayExit.open()
        combined.shutdown()
    }
}

private func mixedBinding(filePath: String, clock: Clock, endpoint: MixedEndpoint): Unit {
    let kernel = endpoint.checkKernelKind()
    let probe = LinuxProbe()
    probe.trace(3)
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 1), 4096, 8192, clock: clock, probe: Some(probe))
    qualificationLogLine("[stream] mixed-bind-round begin ${endpoint.name}")
    try {
        let file = combined.openFile(filePath)
        let (heldCredit, heldBytes) = hostLedgerForQualification()
        require(heldCredit == 0 && heldBytes == 0, "Binding-only round must not hold ordinary quota")
        let (beforeAttach, beforeInvoke) = hostCallsForQualification()
        let tag = "${endpoint.name} fd=${endpoint.fd}"
        qualificationLogLine("[stream] mixed-bind-refusal begin ${tag}")
        expectIO(IOErrorKind.Busy, 0, { => combined.adoptStream(endpoint.fd, endpoint.capabilities); () })
        qualificationLogLine("[stream] mixed-bind-refusal end ${tag}")
        let (afterAttach, afterInvoke) = hostCallsForQualification()
        require(afterAttach == beforeAttach && afterInvoke == beforeInvoke, "Refused binding reached provider code")
        let prefix: Array<Byte> = [0x7a]
        require(endpoint.peerWrite(prefix) == 1, "Refusal consumed the caller's endpoint")
        let one = Array<Byte>(1, repeat: 0)
        let got = unsafe {
            let raw = acquireArrayRawData(one)
            let count = read(endpoint.fd, CPointer<UInt8>(raw.pointer), 1)
            releaseArrayRawData(raw)
            count
        }
        require(got == 1 && one[0] == 0x7a, "Caller could not receive on the uncommitted endpoint")
        spawnScoped { file.direct.close() }.await()
        let stream = endpoint.adopt(combined)
        let nextPrefix: Array<Byte> = [0x61]
        require(endpoint.peerWrite(nextPrefix) == 1, "Re-adopted endpoint no longer receives")
        let next = spawnScoped { stream.direct.reader.getOrThrow().read(one, options: IOOptions()) }.await()
        require(next == 1 && one[0] == 0x61, "Committed stream did not receive the next byte")
        spawnScoped { stream.direct.close() }.await()
        let open = unsafe { ol_test_fd_is_open(endpoint.fd) }
        require(open == 0, "Host did not release the re-adopted fd")
        qualificationLogLine("[stream] mixed-bind ${tag} kernel=${kernel} held=${heldCredit},${heldBytes} refused=Busy(0) attach-delta=${afterAttach - beforeAttach} invoke-delta=${afterInvoke - beforeInvoke} caller=z readopt=a fd-open=${open}")
    } finally { combined.shutdown() }
    qualificationLogLine("[stream] mixed-bind-round end ${endpoint.name}")
}

private func chargeAtSeal(probe: LinuxProbe, call: () -> Int64): (Int64, Int64) {
    probe.armManaged(LinuxProbe.AfterPublish)
    let pending = spawnScoped { call() }
    let bytes = try {
        require(probe.waitHitAt(LinuxProbe.AfterPublish), "Request did not reach its seal")
        let (credits, bytes) = hostLedgerForQualification()
        require(credits == 1, "Sealed request lost its credit")
        bytes
    } finally { probe.release() }
    (pending.await(), bytes)
}

private func directionalBudget(clock: Clock, endpoint: MixedEndpoint): Unit {
    let kernel = endpoint.checkKernelKind()
    let probe = LinuxProbe()
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
    let overhead = unsafe { ol_stream_request_overhead() }
    let perDirection = overhead + 2
    let short = if (kernel == 2) { 2 * perDirection - 1 } else { perDirection - 1 }
    let total = if (kernel == 2) { 2 * perDirection + 1 } else { perDirection }
    let ops = endpoint.capabilities.operations
    try {
        let (before, _) = hostCallsForQualification()
        expectIllegalArgument({ =>
            combined.adoptStream(endpoint.fd, CapabilitySet(ops, 2, short))
            ()
        }, "directional budget short by one")
        let (after, _) = hostCallsForQualification()
        require(before == after && unsafe { ol_test_fd_is_open(endpoint.fd) } == 1,
            "Invalid stream budget reached attach or took ownership of fd")
        let views = endpoint.adopt(combined, profile: Some(CapabilitySet(ops, 2, total)))
        let destination = Array<Byte>(3, repeat: 0x58)
        let payload: Array<Byte> = [0x61, 0x62, 0x63]
        require(endpoint.peerWrite(payload) == 3, "Could not seed capacity-boundary read")
        let (count, readCharge) = chargeAtSeal(probe, { =>
            views.direct.reader.getOrThrow().read(destination, options: IOOptions())
        })
        let writeCharge = if (kernel == 2) {
            let (written, charged) = chargeAtSeal(probe, { =>
                views.direct.writer.getOrThrow().write(ByteView("xy"), options: IOOptions())
            })
            require(written == 2 && charged == perDirection + 1, "Odd duplex remainder did not go to the write slot")
            charged
        } else { 0 }
        require(readCharge == perDirection, "Read charged more or less than its exact native footprint")
        require(count == 2 && destination[0] == 0x61 && destination[1] == 0x62 && destination[2] == 0x58,
            "Exact reservation did not clip to the maximum payload")
        spawnScoped { views.direct.close() }.await()
        qualificationLogLine("[stream] native-budget ${endpoint.name} kernel=${kernel} overhead=${overhead} one-byte-short=refused attach-delta=${after - before} total=${total} read-charge=${readCharge} write-charge=${writeCharge} exact-prefix=abX transferred=${count}")
    } finally { combined.shutdown() }
}

private func mixedResourceRounds(name: String, filePath: String, clock: Clock): Unit {
    unsafe { ol_stream_trace_set(3) }
    for (tcp in [true, false]) {
        if (name == "stream-mixed-bind") {
            let endpoint = MixedEndpoint(tcp)
            try { mixedBinding(filePath, clock, endpoint) } finally { endpoint.release() }
        } else {
            for (fileFirst in [true, false]) {
                let endpoint = MixedEndpoint(tcp)
                try { mixedBudget(filePath, clock, endpoint, fileFirst, name) }
                finally { endpoint.release() }
            }
        }
    }
}

private func mixedExit(filePath: String, clock: Clock, endpoint: MixedEndpoint): Unit {
    let probe = LinuxProbe()
    probe.trace(3)
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
    let resource = endpoint.name
    try {
        let file = combined.openFile(filePath)
        let kernel = endpoint.checkKernelKind()
        let stream = endpoint.adopt(combined)
        let fileBytes = Array<Byte>(1, repeat: 0x58)
        let streamBytes = Array<Byte>(1, repeat: 0x58)
        armLinuxExitForQualification()
        probe.armMixed(LinuxProbe.BeforeClaim,
            [LinuxProbe.BeforeStopNotification, LinuxProbe.BeforeNativeStop, LinuxProbe.BeforeNativeFree])
        let fileRead = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => file.direct.readAt(0, fileBytes); () })
        }
        probe.waitHit()
        let streamRead = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => stream.direct.reader.getOrThrow().read(streamBytes, options: IOOptions()); () })
        }
        require((waitStreamLiveRead(endpoint.fd) == 1), "Stream had no real in-flight read")
        let (heldCredit, heldBytes) = hostLedgerForQualification()
        require(!combined.isStopped && heldCredit == 2 && heldBytes == 12288, "Shutdown did not start with both drivers active")
        qualificationLogLine("[stream] mixed-exit ${resource} kernel=${kernel} live=${heldCredit},${heldBytes}")
        let firstReturned = Latch()
        let secondReturned = Latch()
        let returnTrace = Monitor()
        let first = spawn {
            combined.shutdown()
            synchronized(returnTrace) {
                qualificationLogLine("[stream] mixed-exit ${resource} returned=first")
                firstReturned.open()
            }
        }
        require(probe.waitHitAt(LinuxProbe.BeforeStopNotification), "Shutdown did not reach the file request")
        let second = spawn {
            combined.shutdown()
            synchronized(returnTrace) {
                qualificationLogLine("[stream] mixed-exit ${resource} returned=second")
                secondReturned.open()
            }
        }
        require(waitCombinedFollowerForQualification(), "Second shutdown did not enter the closing path")
        probe.releaseStep(LinuxProbe.BeforeStopNotification)
        probe.releaseNative()
        fileRead.await()
        streamRead.await()
        require(fileBytes[0] == 0x58 && streamBytes[0] == 0x58, "Closed(0) changed a read destination")

        require(probe.waitHitAt(LinuxProbe.BeforeNativeStop), "File driver did not reach native stop")
        let hostStopped = hostStoppedForQualification()
        require(hostStopped && file.direct.isClosed() && stream.direct.isClosed() &&
            !combined.isStopped && !firstReturned.isOpen() && !secondReturned.isOpen(),
            "Combined close was observable before file native stop")
        qualificationLogLine("[stream] mixed-exit ${resource} host-stopped=${hostStopped} entered=2 returned=0 reads=Closed(0),Closed(0)")
        probe.releaseStep(LinuxProbe.BeforeNativeStop)
        require(probe.waitHitAt(LinuxProbe.BeforeNativeFree), "File driver did not consume its join")
        require(!combined.isStopped && !firstReturned.isOpen() && !secondReturned.isOpen(),
            "Combined close was observable before file native free")
        qualificationLogLine("[stream] mixed-exit ${resource} file-joined=true returned=0")
        probe.releaseStep(LinuxProbe.BeforeNativeFree)

        let destroyStage = waitStreamDestroyForQualification()
        require(destroyStage == 3 && !combined.isStopped && !firstReturned.isOpen() && !secondReturned.isOpen(),
            "Combined close returned before stream control block was destroyable")
        qualificationLogLine("[stream] mixed-exit ${resource} stream-stage=${destroyStage} returned=0")
        releaseStreamDestroyForQualification()
        first.get()
        second.get()
        require(combined.isStopped && firstReturned.isOpen() && secondReturned.isOpen(),
            "Both callers did not observe the confirmed engine exit")
        qualificationLogLine("[stream] mixed-exit ${resource} combined-stopped=true returned=2")
    } finally {
        probe.release()
        releaseStreamDestroyForQualification()
        combined.shutdown()
    }
}


private func mixedExitFileFailure(filePath: String, clock: Clock, endpoint: MixedEndpoint): Unit {
    let probe = LinuxProbe()
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
    let failure = IllegalStateException("mixed file failure after native join")
    let shutdown = { =>
        try { combined.shutdown(); false }
        catch (caught: Exception) { refEq(caught, failure) }
    }
    try {
        let file = combined.openFile(filePath)
        let kernel = endpoint.checkKernelKind()
        let stream = endpoint.adopt(combined)
        let fileBytes = Array<Byte>(1, repeat: 0)
        let streamBytes = Array<Byte>(1, repeat: 0)
        let sent: Array<Byte> = [0x71]
        require(endpoint.peerWrite(sent) == 1, "Mixed exit fault setup could not seed its peer")
        spawnScoped {
            require(file.direct.readAt(0, fileBytes) == 1 && fileBytes[0] == 0x41 &&
                stream.direct.reader.getOrThrow().read(streamBytes, options: IOOptions()) == 1 && streamBytes[0] == 0x71,
                "Mixed exit fault setup did not use both real drivers")
        }.await()
        armLinuxExitForQualification()
        probe.armManaged(LinuxProbe.BeforeNativeFree)
        probe.failFileShutdown(failure, LinuxProbe.BeforeNativeFree)
        let firstReturned = Latch()
        let secondReturned = Latch()
        let first = spawn { try { shutdown() } finally { firstReturned.open() } }
        require(probe.waitHitAt(LinuxProbe.BeforeNativeFree) && !probe.wasFileNativeFreed(),
            "The file driver did not block before free")
        let second = spawn { try { shutdown() } finally { secondReturned.open() } }
        require(waitCombinedFollowerForQualification(), "The other mixed shutdown did not join the original")
        probe.releaseStep(LinuxProbe.BeforeNativeFree)
        require(waitStreamDestroyForQualification() == 3 && probe.wasFileNativeFreed() &&
            !firstReturned.isOpen() && !secondReturned.isOpen() && !combined.isStopped,
            "A file shutdown error skipped native stream retirement or escaped early")
        releaseStreamDestroyForQualification()
        require(first.get() && second.get() && shutdown(), "Combined callers did not observe the same original file error")
        require(waitStreamDestroyDoneForQualification(5000) && combined.isStopped && file.direct.isClosed() &&
            stream.direct.isClosed() && unsafe { ol_test_fd_is_open(endpoint.fd) } == 0,
            "The mixed file error left either native driver or the stream descriptor live")
        qualificationLogLine("[stream] mixed-exit-error ${endpoint.name} kernel=${kernel} returned=2 original=same file-freed=1 stream-destroyed=1")
    } finally {
        probe.release()
        releaseStreamDestroyForQualification()
        shutdown()
        ()
    }
}

private func mixedIsolation(filePath: String, clock: Clock, endpoint: MixedEndpoint, closeFile: Bool): Unit {
    let combined = LinuxCombined(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock)
    try {
        let file = combined.openFile(filePath)
        let kernel = endpoint.checkKernelKind()
        let stream = endpoint.adopt(combined)
        let result = Array<Byte>(1, repeat: 0x58)
        let (closed, n, byte) = if (closeFile) {
            spawnScoped { file.direct.close() }.await()
            require(file.direct.isClosed() && !stream.direct.isClosed(), "File close retired the stream too")
            let sent: Array<Byte> = [0x61]
            require(endpoint.peerWrite(sent) == 1, "Surviving peer was closed")
            let count = spawnScoped { stream.direct.reader.getOrThrow().read(result, options: IOOptions()) }.await()
            ("file", count, 0x61u8)
        } else {
            spawnScoped { stream.direct.close() }.await()
            require(stream.direct.isClosed() && !file.direct.isClosed(), "Stream close retired the file too")
            let count = spawnScoped { file.direct.readAt(0, result) }.await()
            ("stream", count, 0x41u8)
        }
        let settled = hostStoppedForQualification()
        require(n == 1 && result[0] == byte && !settled && !combined.isStopped,
            "Closing a binding stopped the survivor or the shared engine")
        let recovered = if (closeFile) {
            let replacement = combined.openFile(filePath)
            try {
                let count = spawnScoped { replacement.direct.readAt(0, result) }.await()
                require(result[0] == 0x41, "Replacement file did not deliver its byte")
                count
            } finally { spawnScoped { replacement.direct.close() }.await() }
        } else {
            let replacement = MixedEndpoint(kernel == 2)
            try {
                let views = replacement.adopt(combined)
                try {
                    let prefix: Array<Byte> = [0x72]
                    require(replacement.peerWrite(prefix) == 1, "Replacement peer could not write")
                    let count = spawnScoped { views.direct.reader.getOrThrow().read(result, options: IOOptions()) }.await()
                    require(result[0] == 0x72, "Replacement stream did not deliver its byte")
                    count
                } finally { spawnScoped { views.direct.close() }.await() }
            } finally { replacement.release() }
        }
        require(recovered == 1, "Closed binding stopped its own driver")
        qualificationLogLine("[stream] mixed-isolation ${endpoint.name} kernel=${kernel} closed=${closed} survivor=${n} replacement=${recovered} host-stopped=${settled}")
    } finally { combined.shutdown() }
}

private func mixedStartupRollback(clock: Clock): Unit {
    let probe = LinuxProbe()
    probe.trace(3)
    unsafe { ol_stream_trace_set(3) }
    let failure = IllegalStateException("Dispatcher startup failed after native stream init")
    armStreamStartupForQualification(failure)
    qualificationLogLine("[stream] mixed-init rollback begin")
    let preserved = try {
        let unexpected = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
        unexpected.shutdown()
        false
    } catch (error: Exception) {
        refEq(error, failure)
    }
    require(preserved, "Combined construction did not preserve the second driver startup exception")
    qualificationLogLine("[stream] mixed-init rollback end original=${preserved}")
    let usable = LinuxCombined(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock)
    usable.shutdown()
    require(usable.isStopped, "Fresh engine did not recover after rollback")
    qualificationLogLine("[stream] mixed-init restart confirmed")

    let fileFailure = streamRegistrationOutOfMemory()
    armFileStartupForQualification(fileFailure)
    qualificationLogLine("[stream] mixed-init file rollback begin")
    let preservedFile = try {
        let unexpected = LinuxCombined(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock)
        unexpected.shutdown()
        false
    } catch (error: Error) {
        refEq(error, fileFailure)
    }
    require(preservedFile && fileStartupRolledBackForQualification(),
        "First driver startup did not retire its native engine and preserve the original error")
    qualificationLogLine("[stream] mixed-init file rollback end original=${preservedFile}")
}

private func mixedWakeFault(filePath: String, clock: Clock, endpoint: MixedEndpoint, lane: String): Unit {
    let probe = LinuxProbe()
    probe.trace(3)
    armMixedFileWakeForQualification()
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
    try {
        let file = combined.openFile(filePath)
        let kernel = endpoint.checkKernelKind()
        let stream = endpoint.adopt(combined)
        let fileDst = Array<Byte>(1, repeat: 0x58)
        let streamDst = Array<Byte>(1, repeat: 0x58)
        probe.armMixed(LinuxProbe.BeforeClaim, [LinuxProbe.BeforeStopNotification])
        let a = spawnScoped { expectIO(IOErrorKind.Closed, 0, { => file.direct.readAt(0, fileDst); () }) }
        probe.waitHit()
        let b = spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { =>
                stream.direct.reader.getOrThrow().read(streamDst, options: IOOptions())
                ()
            })
        }
        require((waitStreamLiveRead(endpoint.fd) == 1),
            "Mixed file wake fault did not have a live stream")
        qualificationLogLine("[stream] mixed-${lane}-wake ${endpoint.name} kernel=${kernel} pending=file,stream")
        if (lane == "file") {
            disconnectMixedFileWakeForQualification()
        } else {
            require(disconnectStreamCompletionForQualification() == 0, "Could not disconnect stream completion socket")
            require(waitStreamNotifyForQualification(), "Stream completion EOF did not stop admission")
        }
        require(probe.waitHitAt(LinuxProbe.BeforeStopNotification) && !combined.isStopped,
            "Wake fault did not start combined teardown before settling work")
        spawnScoped {
            expectIO(IOErrorKind.Closed, 0, { => file.direct.readAt(0, Array<Byte>()); () })
        }.await()
        probe.releaseStep(LinuxProbe.BeforeStopNotification)
        probe.releaseNative()
        a.await()
        b.await()
        require(waitCombinedStopForQualification() && combined.isStopped && file.direct.isClosed() &&
            stream.direct.isClosed() && unsafe { ol_test_fd_is_open(endpoint.fd) } == 0 &&
            fileDst[0] == 0x58 && streamDst[0] == 0x58, "Wake loss did not retire both drivers and requests")
        qualificationLogLine("[stream] mixed-${lane}-wake ${endpoint.name} no-public-shutdown=1 stopped=1 reads=Closed(0),Closed(0)")
    } finally {
        probe.release()
        combined.shutdown()
    }
}

private func mixedStreamBindRollback(clock: Clock, endpoint: MixedEndpoint): Unit {
    let probe = LinuxProbe()
    let combined = linuxCombinedWithProbe(EngineLimits(16384, 2, 2), 4096, 8192, clock: clock, probe: Some(probe))
    try {
        let original = unsafe { ol_test_stream_status_flags(endpoint.fd, 1) }
        require(original >= 0, "Could not start with a caller-owned blocking descriptor")
        probe.armManaged(LinuxProbe.BeforeBindCommit)
        armLinuxExitForQualification()
        let binding = spawn {
            expectIO(IOErrorKind.Closed, 0, { => endpoint.adopt(combined); () })
        }
        require(probe.waitHitAt(LinuxProbe.BeforeBindCommit), "Stream did not provisionally attach")
        let prepared = unsafe { ol_test_stream_status_flags(endpoint.fd, 0) }
        require(prepared >= 0 && prepared != original, "Native attach did not set nonblocking")
        let stopping = spawn { combined.shutdown() }
        let follower = spawn { combined.shutdown() }
        require(waitCombinedFollowerForQualification() && !combined.isStopped,
            "Combined shutdown did not wait for the attached but uncommitted stream")
        qualificationLogLine("[stream] rollback ${endpoint.name} fd=${endpoint.fd} prepared=1 shutdown=waiting")
        releaseStreamDestroyForQualification()
        probe.release()
        binding.get()
        stopping.get()
        follower.get()
        require(combined.isStopped && unsafe { ol_test_stream_status_flags(endpoint.fd, 0) } == original,
            "Stream rollback released the caller's descriptor or left its status flags changed")
        let sent: Array<Byte> = [0x72]
        let received = Array<Byte>(1, repeat: 0x58)
        require(endpoint.peerWrite(sent) == 1, "Caller peer lost its connection on rollback")
        let direct = LinuxStreamEngine(clock: clock)
        try {
            let restored = endpoint.adoptStandalone(direct)
            let count = spawnScoped {
                restored.direct.reader.getOrThrow().read(received, options: IOOptions())
            }.await()
            require(count == 1 && received[0] == 0x72, "Rolled-back descriptor lost the caller's unread byte")
        } finally { direct.shutdown() }
        qualificationLogLine("[stream] rollback ${endpoint.name} restored=1 bind=Closed(0) readopt=1 payload=r")
    } finally {
        releaseStreamDestroyForQualification()
        probe.release()
        combined.shutdown()
    }
}

private func rootedFileTcp(rootPath: String, clock: Clock, endpoint: MixedEndpoint): Unit {
    let combined = LinuxCombined(EngineLimits(16384, 1, 3), 64, 1100, clock: clock)
    try {
        let root = combined.openDirectory(rootPath)
        let kernel = endpoint.checkKernelKind()
        let tcp = endpoint.adopt(combined)
        let payload = Array<Byte>(1, repeat: b'x')
        let owner = spawnScoped { tcp.direct.reader.getOrThrow().read(payload, options: IOOptions()) }
        try {
            require(waitStreamLiveRead(endpoint.fd) == 1, "TCP must hold the combined host ordinary credit")
            spawnScoped { expectIO(IOErrorKind.Busy, 0, { => root.openRead("a", 7); () }) }.await()
        } finally {
            require(endpoint.peerWrite([b't']) == 1, "Could not release real TCP read")
            require(owner.await() == 1 && payload[0] == b't', "TCP lost its original credit or payload")
        }

        spawnScoped {
            let nonfittingName = String.fromUtf8(Array<Byte>(1024, repeat: b'a'))
            expectIO(IOErrorKind.LimitExceeded, 0, { => root.openRead(nonfittingName, 7); () })
            let (download, length) = root.openRead("a", 7)
            try {
                root.close()
                require(root.isClosed() && !tcp.direct.isClosed() && !download.isClosed(),
                    "Root close retired a different binding")
                let contents = Array<Byte>(8, repeat: b'x')
                require(length == 7 && download.read(contents) == 7 && contents == "AAAAAAAx".toArray(),
                    "Recovered file permit did not retain its exact payload")
                expectIO(IOErrorKind.Closed, 0, { => root.openRead("a", 7); () })
                require(endpoint.peerWrite([b's']) == 1 &&
                    tcp.direct.reader.getOrThrow().read(payload, options: IOOptions()) == 1 && payload[0] == b's',
                    "The live TCP binding did not survive root retirement")
            } finally { download.close() }
            tcp.direct.close()
        }.await()
        qualificationLogLine("[stream] rooted-mixed kernel=${kernel} root-refused=Busy(0) read=7 root-closed=1 tcp-survived=1")
    } finally { combined.shutdown() }
}

func runMixedScenarios(scenario: String, filePath: String, clock: Clock): Bool {
    match (scenario) {
        case "stream-rooted-file-tcp" =>
            let endpoint = MixedEndpoint(true)
            try { rootedFileTcp(filePath, clock, endpoint) } finally { endpoint.release() }
            true
        case "stream-mixed-bytes" | "stream-mixed-credit" | "stream-mixed-bind" | "stream-mixed-slack" =>
            mixedResourceRounds(scenario, filePath, clock)
            true
        case "stream-native-budget" =>
            unsafe { ol_stream_trace_set(3) }
            for (tcp in [true, false]) {
                let endpoint = MixedEndpoint(tcp)
                try { directionalBudget(clock, endpoint) } finally { endpoint.release() }
            }
            true
        case "stream-mixed-exit" =>
            unsafe { ol_stream_trace_set(3) }
            for (tcp in [true, false]) {
                let endpoint = MixedEndpoint(tcp)
                try { mixedExit(filePath, clock, endpoint) } finally { endpoint.release() }
                let faultEndpoint = MixedEndpoint(tcp)
                try { mixedExitFileFailure(filePath, clock, faultEndpoint) } finally { faultEndpoint.release() }
            }
            true
        case "stream-mixed-file-wake" | "stream-mixed-stream-wake" =>
            unsafe { ol_stream_trace_set(3) }
            for (tcp in [true, false]) {
                let endpoint = MixedEndpoint(tcp)
                let lane = if (scenario == "stream-mixed-file-wake") { "file" } else { "stream" }
                try { mixedWakeFault(filePath, clock, endpoint, lane) } finally { endpoint.release() }
            }
            true
        case "stream-mixed-bind-rollback" =>
            unsafe { ol_stream_trace_set(3) }
            for (tcp in [true, false]) {
                let endpoint = MixedEndpoint(tcp)
                try { mixedStreamBindRollback(clock, endpoint) } finally { endpoint.release() }
            }
            true
        case "stream-mixed-isolation" =>
            for (tcp in [true, false]) {
                for (closeFile in [true, false]) {
                    let endpoint = MixedEndpoint(tcp)
                    try { mixedIsolation(filePath, clock, endpoint, closeFile) } finally { endpoint.release() }
                }
            }
            true
        case "stream-mixed-init" =>
            mixedStartupRollback(clock)
            true
        case _ => false
    }
}
