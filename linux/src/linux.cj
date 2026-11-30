package oros_linux

import oros.bytes.ByteView
import oros.time.{Clock, SystemClock}
import oros.io.{RegistrationToken, StopContext}
import oros.io.*
import std.collection.HashMap
import std.net.TcpSocket
import std.sync.Monitor

/*
 * Completion storage for an instrumented run: the probe may refuse a fresh
 * reservation, which surfaces as that operation's own failure.
 */
class ProbeStorage <: CompletionStorage {
    private let probe: LinuxProbe

    init(probe: LinuxProbe) { this.probe = probe }

    public func prepare(): Unit { probe.checkCompletionAllocation() }
}

foreign {
    func ol_engine_new(capacity: Int32): CPointer<Unit>
    func ol_engine_port(engine: CPointer<Unit>): Int32
    func ol_engine_token(engine: CPointer<Unit>, index: Int32): Int32
    func ol_engine_ready(engine: CPointer<Unit>): Int32
    func ol_engine_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_engine_pending_done(engine: CPointer<Unit>): Int32
    func ol_engine_stop(engine: CPointer<Unit>): Unit
    func ol_engine_joined(engine: CPointer<Unit>): Int32
    func ol_engine_free(engine: CPointer<Unit>): Int32
    func ol_file_open(path: CString, initialPosition: Int64): CPointer<Unit>
    func ol_file_dispose(file: CPointer<Unit>): Unit
    func ol_request_new(file: CPointer<Unit>, op: Int32, arg: Int64, size: Int64, key: Int64): CPointer<Unit>
    func ol_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_request_install(request: CPointer<Unit>, stop: Int32): Int32
    func ol_request_stop(request: CPointer<Unit>, stop: Int32): Int32
    func ol_request_decide(request: CPointer<Unit>, candidate: Int32): Int32
    func ol_request_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_request_key(request: CPointer<Unit>): Int64
    func ol_request_status(request: CPointer<Unit>): Int32
    func ol_request_count(request: CPointer<Unit>): Int64
    func ol_request_value(request: CPointer<Unit>): Int64
    func ol_request_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Unit
    func ol_request_free(request: CPointer<Unit>): Unit
    func ol_engine_metric(engine: CPointer<Unit>, metric: Int32): Int64
    func ol_engine_counter(engine: CPointer<Unit>, which: Int32): Int64
    func ol_engine_gate_arm(engine: CPointer<Unit>, point: Int32): Int32
    func ol_engine_gate_wait(engine: CPointer<Unit>): Int32
    func ol_engine_gate_release(engine: CPointer<Unit>): Unit
    func ol_engine_hold_wake(engine: CPointer<Unit>, times: Int32): Int32
    func ol_engine_break_notify(engine: CPointer<Unit>): Int32
    func ol_file_fail_next_request(file: CPointer<Unit>, times: Int32): Int32
    func ol_request_synthesise(engine: CPointer<Unit>, request: CPointer<Unit>, status: Int32, count: Int64): Int32
    func ol_pointer_equal(left: CPointer<Unit>, right: CPointer<Unit>): Int32
    func ol_engine_nudge_stop(engine: CPointer<Unit>): Unit
    func ol_engine_fail_command_wake(engine: CPointer<Unit>): Unit
    func ol_request_wake_error(request: CPointer<Unit>): Int32
}

// Must match OL_STATUS_SEEK_RANGE in ol_native.h, not a Linux errno.
private let nativeSeekRangeStatus: Int32 = -5

class NativeAuthority <: RequestAuthority {
    private let request: CPointer<Unit>

    init(request: CPointer<Unit>, probe: Option<LinuxProbe>) {
        this.request = request
        if (let Some(p) <- probe) {
            if (let Some(failure) <- p.takeAuthorityFailure()) { throw failure }
        }
    }

    public func install(initialStop: Int32): Unit { unsafe { ol_request_install(request, initialStop); () } }

    public func offerStop(kind: Int32): Bool { unsafe { ol_request_stop(request, kind) != 0 } }
}

struct Submission {
    let opcode: Int32
    let argument: Int64
    let size: Int64
    let destination: Option<Array<Byte>>
    let source: Option<ByteView>

    init(opcode: Int32, argument!: Int64 = 0, size!: Int64 = 0, destination!: Option<Array<Byte>> = None,
        source!: Option<ByteView> = None) {
        this.opcode = opcode
        this.argument = argument
        this.size = size
        this.destination = destination
        this.source = source
    }

    static func from(request: OperationRequest): Submission {
        match (request) {
            case ReadSeq(dst, capacity) => Submission(1, size: capacity, destination: Some(dst))
            case ReadAt(offset, dst, capacity) => Submission(2, argument: offset, size: capacity, destination: Some(dst))
            case WriteSeq(src) => Submission(3, size: src.size, source: Some(src))
            case WriteAt(offset, src) => Submission(4, argument: offset, size: src.size, source: Some(src))
            case Seek(SeekFrom.Begin(offset)) => Submission(5, argument: offset)
            case Seek(SeekFrom.Current(offset)) => Submission(6, argument: offset)
            case Seek(SeekFrom.End(offset)) => Submission(7, argument: offset)
            case Position => Submission(8)
            case Length => Submission(9)
            case Flush => Submission(10)
            /*
             * The file adapter must never receive a half-close: streams are a
             * different resource kind. Treating it as a file write would
             * release the descriptor; mapping it to any opcode would be a
             * silent contract change. Refuse it as a protocol violation.
             */
            case ShutdownWrite => throw IllegalStateException("A file resource has no write direction to shut down")
            case Close => Submission(11)
        }
    }
}

class Pending {
    private let engine: LinuxEngine
    let host: ProviderHost
    let admission: Admission
    let handle: CPointer<Unit>
    let file: CPointer<Unit>
    let submission: Submission
    /* Stop subscription and the context that must receive its retraction. */
    var stopContext: Option<StopContext> = None
    var stopToken: Option<RegistrationToken> = None

    init(engine: LinuxEngine, host: ProviderHost, admission: Admission, handle: CPointer<Unit>, file: CPointer<Unit>,
        submission: Submission) {
        this.engine = engine
        this.host = host
        this.admission = admission
        this.handle = handle
        this.file = file
        this.submission = submission
    }

    func publish(completion: Completion, probe: Option<LinuxProbe>): Unit {
        if (submission.opcode == 11) {
            unsafe { ol_request_free(handle) }
            engine.disposeFile(file)
            host.publish(admission, completion, true)
        } else {
            if (let Some(context) <- stopContext) {
                if (let Some(token) <- stopToken) {
                    stopToken = None
                    context.unregister(token)
                }
                if (probe.isSome()) { println("[adapter] stop-quiet key=${admission.sequence}") }
            }
            if (let Some(p) <- probe) {
                let damage = p.takeCorruption()
                if (damage != 0) {
                    let malformed = if (damage == 1) {
                        completion
                    } else { Completion(0, transferred: completion.transferred, value: completion.value + 1) }
                    var rejected = false
                    try { host.publish(admission, malformed, damage != 1) }
                    catch (_: IllegalStateException) { rejected = true }
                    if (!rejected) { throw IllegalStateException("Malformed completion accepted") }
                    println("[host] rejected-completion key=${admission.sequence} mode=${damage}")
                }
            }
            host.publish(admission, completion, true)
            if (let Some(p) <- probe) {
                println("[host] publish key=${admission.sequence}")
                p.pause(LinuxProbe.AfterPublish)
            }
            unsafe { ol_request_free(handle) }
            host.authorityRetired(admission)
            if (probe.isSome()) { println("[host] authority-retired key=${admission.sequence}") }
        }
    }
}

public class LinuxEngine {
    /* Enough slots for the maximum binding count this engine accepts. */
    private static let RegistrySlots: Int64 = 4

    private let gate = Monitor()
    private let pending = HashMap<Int64, Pending>()
    private let handle: CPointer<Unit>
    private let socket: TcpSocket
    private var end: Option<Future<Unit>> = None
    private let host: ProviderEngine
    private var closing = false
    private var nativeStopping = false
    private var closed = false
    private var disconnected = false
    private let bin: CapabilitySet
    private let probe: Option<LinuxProbe>
    /*
     * Probe-only registry of this engine's committed bindings. Slots are
     * preallocated at construction, so publishing entries never allocates and
     * can therefore never fail after a binding was committed.
     */
    private let openedViews: Array<Option<FileViews>>
    private let openedHandles: Array<Option<CPointer<Unit>>>
    private let openedReserved: Array<Bool>
    private let allocationFailure: Exception

    /*
     * `sharedHost` lets a combined entry point assemble this driver and the
     * stream driver against one host, so both draw on the same ordinary
     * credit, byte budget and binding count (R2). It is not a general
     * dependency-injection seam: only `LinuxCombined` builds one.
     */
    init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock: Clock,
        probe: Option<LinuxProbe>, host: ProviderEngine) {
        LinuxEngine.checkFileLimits(limits, maxPayloadBytes, nativeBytes)
        this.host = host
        this.bin = CapabilitySet(CapabilitySet.FileOperations, maxPayloadBytes, nativeBytes)
        this.probe = probe
        this.openedViews = Array<Option<FileViews>>(0, repeat: None)
        this.openedHandles = Array<Option<CPointer<Unit>>>(0, repeat: None)
        this.openedReserved = Array<Bool>(0, repeat: false)
        this.allocationFailure = IllegalStateException("Native request allocation failed")
        (this.handle, this.socket) = LinuxEngine.startNative(probe)
        this.end = Some(spawn { dispatchLoop() })
    }

    private static func checkFileLimits(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64): Unit {
        if (limits.maxBindings > 2 || limits.ordinaryCompletions > 8 || maxPayloadBytes <= 0 ||
            nativeBytes < maxPayloadBytes || nativeBytes - maxPayloadBytes < 1024) {
            throw IllegalArgumentException("Invalid Linux backend limits")
        }
    }

    public init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock!: Clock = SystemClock(),
        probe!: Option<LinuxProbe> = None) {
        LinuxEngine.checkFileLimits(limits, maxPayloadBytes, nativeBytes)
        /*
         * Completion storage belongs to this provider: the refusal policy is
         * expressed by implementing the host's `CompletionStorage` seam here,
         * so `oros.io` carries no test-only parameter.
         */
        this.host = if (let Some(p) <- probe) {
            ProviderEngine(limits, clock, storage: ProbeStorage(p))
        } else { ProviderEngine(limits, clock) }
        this.bin = CapabilitySet(CapabilitySet.FileOperations, maxPayloadBytes, nativeBytes)
        this.probe = probe
        let slots = if (probe.isSome()) { LinuxEngine.RegistrySlots } else { 0 }
        this.openedViews = Array<Option<FileViews>>(slots, repeat: None)
        this.openedHandles = Array<Option<CPointer<Unit>>>(slots, repeat: None)
        this.openedReserved = Array<Bool>(slots, repeat: false)
        /*
         * Reserved once per engine, at construction: a request that cannot get
         * native state reports that through this exception without allocating,
         * and every binding of this engine uses it, so no per-operation
         * allocation is needed on the failure path.
         */
        this.allocationFailure = IllegalStateException("Native request allocation failed")
        let workers = if (let Some(p) <- probe) { p.workers } else { 1i32 }
        let native = unsafe { ol_engine_new(workers) }
        if (unsafe { native.isNull() }) { throw IllegalStateException("Could not start native file engine") }
        this.handle = native
        let link = LinuxEngine.authenticate(native, probe)
        this.socket = link
        this.end = Some(spawn { dispatchLoop() })
    }

    /* Starts the native file engine and authenticates the wake bridge. */
    private static func startNative(probe: Option<LinuxProbe>): (CPointer<Unit>, TcpSocket) {
        let workers = if (let Some(p) <- probe) { p.workers } else { 1i32 }
        let native = unsafe { ol_engine_new(workers) }
        if (unsafe { native.isNull() }) { throw IllegalStateException("Could not start native file engine") }
        let link = try { LinuxEngine.authenticate(native, probe) }
        catch (e: Exception) {
            stopNative(native)
            throw e
        } catch (e: Error) {
            stopNative(native)
            throw e
        }
        return (native, link)
    }

    private static func authenticate(native: CPointer<Unit>, probe: Option<LinuxProbe>): TcpSocket {
        let link = TcpSocket("127.0.0.1", UInt16(unsafe { ol_engine_port(native) }))
        try {
            link.connect(timeout: Duration.second * 5)
            let secret = Array<Byte>(16, { i => UInt8(unsafe { ol_engine_token(native, Int32(i)) }) })
            if (let Some(p) <- probe) {
                if (p.invalidAuthentication) { secret[0] = secret[0] ^ 1 }
            }
            link.write(secret)
            let acknowledged = Array<Byte>(1, repeat: 0)
            if (link.read(acknowledged) != 1 || acknowledged[0] != 0x41) {
                throw IllegalStateException("Notification authentication failed")
            }
        } catch (e: Exception) {
            link.close()
            throw e
        } catch (e: Error) {
            link.close()
            throw e
        }
        link
    }

    private static func stopNative(native: CPointer<Unit>): Unit {
        unsafe { ol_engine_stop(native) }
        while (unsafe { ol_engine_joined(native) } == 0) { sleep(Duration.millisecond) }
        if (unsafe { ol_engine_free(native) } != 0) { throw IllegalStateException("Native engine still owns requests") }
    }

    private static func openNative(path: String, initialPosition: Int64): CPointer<Unit> {
        let c = unsafe { LibC.mallocCString(path) }
        try { return unsafe { ol_file_open(c, initialPosition) } }
        finally { unsafe { LibC.free(c.getChars()) } }
    }

    public func openExisting(path: String): FileViews {
        /* Positional argument is the test fixture's import position, not policy. */
        let initial = if (let Some(p) <- probe) { p.initialPosition } else { 0 }
        let native = openNative(path, initial)
        if (unsafe { native.isNull() }) { throw IOException(IOErrorKind.Other, 0) }
        var reservation: Int64 = -1
        var committed = false
        try {
            if (probe.isSome()) { reservation = reserveOpened(native) }
            let binding = LinuxBinding(this, native, probe, allocationFailure)
            let views = host.bindFile(binding, bin)
            /*
             * Committing the reservation is the last step: after the bind there
             * is no fallible operation left, so a committed binding can never be
             * followed by the rollback that disposes its descriptor.
             */
            committed = true
            if (reservation >= 0) { commitOpened(reservation, views) }
            views
        } catch (e: Exception) {
            if (!committed) {
                if (reservation >= 0) { abandonOpened(reservation) }
                unsafe { ol_file_dispose(native) }
            }
            throw e
        } catch (e: Error) {
            if (!committed) {
                if (reservation >= 0) { abandonOpened(reservation) }
                unsafe { ol_file_dispose(native) }
            }
            throw e
        }
    }

    /* Reserves the registry slot for a binding that is about to be committed. */
    private func reserveOpened(file: CPointer<Unit>): Int64 {
        synchronized(gate) {
            for (index in 0..openedViews.size) {
                if (!openedReserved[index] && openedViews[index].isNone()) {
                    openedReserved[index] = true
                    openedHandles[index] = Some(file)
                    return index
                }
            }
        }
        throw IllegalStateException("Too many bindings for the probe registry")
    }

    /* Publishes the committed binding. Allocates nothing, so it cannot fail. */
    private func commitOpened(index: Int64, views: FileViews): Unit {
        synchronized(gate) {
            if (openedReserved[index]) {
                openedViews[index] = Some(views)
                openedReserved[index] = false
            }
        }
    }

    /* Drops a reservation that was never committed. */
    private func abandonOpened(index: Int64): Unit {
        synchronized(gate) {
            openedHandles[index] = None
            openedReserved[index] = false
        }
    }

    /* The native handle of a committed binding of this engine. */
    private func fileFor(views: FileViews): CPointer<Unit> {
        for (index in 0..openedViews.size) {
            if (let Some(live) <- openedViews[index]) {
                if (refEq(live.direct, views.direct)) { return openedHandles[index].getOrThrow() }
            }
        }
        throw IllegalStateException("File binding does not belong to this engine")
    }

    func disposeFile(file: CPointer<Unit>): Unit {
        if (probe.isSome()) {
            synchronized(gate) {
                for (index in 0..openedHandles.size) {
                    if (let Some(opened) <- openedHandles[index]) {
                        if (unsafe { ol_pointer_equal(opened, file) } == 1) {
                            openedViews[index] = None
                            openedHandles[index] = None
                            openedReserved[index] = false
                            break
                        }
                    }
                }
            }
        }
        unsafe { ol_file_dispose(file) }
    }

    func submit(port: ProviderHost, admitted: AdmittedRequest, file: CPointer<Unit>,
        allocationFailure: Exception): Unit {
        let submission = Submission.from(admitted.request)
        let key = admitted.admission.sequence
        let req = unsafe { ol_request_new(file, submission.opcode, submission.argument, submission.size, key) }
        if (unsafe { req.isNull() }) {
            if (let Some(p) <- probe) { p.nativeAllocationFailed() }
            /*
             * The Operation already has completion storage, and the engine
             * already owns this exception. No native state is needed to
             * publish or retire the admission.
             */
            let candidate = Completion(0, raised: Some(allocationFailure))
            let result = if (submission.opcode == 11) { candidate } else { port.decideBeforeDelegation(admitted.admission, candidate) }
            if (submission.opcode == 11) { disposeFile(file) }
            port.publish(admitted.admission, result, true)
            if (probe.isSome()) { println("[host] pre-delegation publish key=${key}") }
            return
        }
        var registration: Option<StopContext> = None
        var stopToken: Option<RegistrationToken> = None
        let job: Pending
        let authority: Option<NativeAuthority>
        try {
            authority = if (submission.opcode == 11) { None } else { Some(NativeAuthority(req, probe)) }
            job = Pending(this, port, admitted.admission, req, file, submission)
            if (let Some(bytes) <- submission.source) {
                unsafe {
                    let ptr = ol_request_buffer(req)
                    for (i in 0..bytes.size) { ptr.write(i, bytes[i]) }
                }
                if (probe.isSome()) { println("[adapter] write-copy key=${key} bytes=${bytes.size}") }
            }
            if (submission.opcode != 11) {
                let stops = admitted.context.stop
                registration = Some(stops)
                stopToken = Some(stops.register({ =>
                    if (let Some(p) <- probe) { p.pause(LinuxProbe.BeforeStopNotification) }
                    unsafe { ol_engine_nudge_stop(handle) }
                }))
                job.stopContext = registration
                job.stopToken = stopToken
            }
            synchronized(gate) { pending.add(key, job) }
            if (let Some(p) <- probe) { p.stage(req) }
        } catch (e: Exception) {
            if (let Some(stop) <- registration) {
                if (let Some(token) <- stopToken) { stop.unregister(token) }
            }
            failPreparation(port, admitted.admission, submission, file, req, Completion(0, raised: Some(e)))
            return
        } catch (e: Error) {
            if (let Some(stop) <- registration) {
                if (let Some(token) <- stopToken) { stop.unregister(token) }
            }
            failPreparation(port, admitted.admission, submission, file, req, Completion(0, raisedError: Some(e)))
            return
        }
        if (let Some(prepared) <- authority) { port.delegate(admitted.admission, prepared) }
        let status = unsafe { ol_request_submit(handle, req) }
        if (status != 0) {
            synchronized(gate) { pending.remove(key) }
            let fixed = if (submission.opcode == 11) { status } else { unsafe { ol_request_decide(req, status) } }
            job.publish(Completion(fixed), probe)
            return
        }
        if (submission.opcode <= 4) {
            if (let Some(p) <- probe) {
                if (p.escapeInvoke) { throw IllegalStateException("Injected escape after native handoff") }
            }
        }
    }

    private func failPreparation(port: ProviderHost, admission: Admission, submission: Submission, file: CPointer<Unit>,
        req: CPointer<Unit>, candidate: Completion): Unit {
        synchronized(gate) { pending.remove(admission.sequence) }
        unsafe { ol_request_free(req) }
        if (submission.opcode == 11) { disposeFile(file) }
        let result = if (submission.opcode == 11) { candidate } else { port.decideBeforeDelegation(admission, candidate) }
        port.publish(admission, result, true)
    }

    /*
     * Claims the record's identity before touching any data. The native record
     * pointer is the identity the adapter registered at admission, and the key
     * maps to the request it belongs to: a record whose key is no longer live,
     * whose key was already consumed, or whose pointer is not the one
     * registered for that key is retired without reading its count, its payload
     * or any destination buffer.
     */
    private func claim(req: CPointer<Unit>, key: Int64): Option<Pending> {
        synchronized(gate) {
            if (let Some(job) <- pending.get(key)) {
                if (unsafe { ol_pointer_equal(req, job.handle) } == 1) {
                    pending.remove(key)
                    return Some(job)
                }
            }
            None
        }
    }

    private func drain(): Unit {
        if (let Some(p) <- probe) {
            if (unsafe { ol_engine_pending_done(handle) } > 0) { p.pause(LinuxProbe.BeforeTake) }
        }
        while (true) {
            let req = unsafe { ol_engine_take(handle) }
            if (unsafe { req.isNull() }) { return }
            if (let Some(p) <- probe) { p.pause(LinuxProbe.BeforeDrain) }
            let key = unsafe { ol_request_key(req) }
            let claimed = claim(req, key)
            if (claimed.isNone()) {
                /*
                 * Identity mismatch: nothing in this adapter owns that record, so
                 * no count is read, no destination is written and no live buffer
                 * is released. The record is still acknowledged, which retires its
                 * own native lifetime without touching any other request.
                 */
                println("[host] rejected-record key=${key} reason=identity-mismatch")
                /*
                 * Acknowledge only. A record whose completion path already owns
                 * its lifetime is destroyed by this ack, so freeing it here as
                 * well would be a second owner and a use after free.
                 */
                unsafe { ol_request_ack(handle, req) }
                if (let Some(p) <- probe) { p.pause(LinuxProbe.AfterAck) }
                continue
            }
            returnRecord(claimed.getOrThrow(), req)
        }
    }

    /* Consumes one claimed record: bounds check, single prefix copy, publish. */
    private func returnRecord(job: Pending, req: CPointer<Unit>): Unit {
        let key = job.admission.sequence
        let count = unsafe { ol_request_count(req) }
        if (count < 0 || count > job.submission.size) { throw IllegalStateException("Invalid native completion count") }
        if (let Some(dst) <- job.submission.destination) {
            unsafe {
                let ptr = ol_request_buffer(req)
                for (i in 0..count) { dst[i] = ptr.read(i) }
            }
            if (count > 0 && probe.isSome()) { println("[adapter] read-copy key=${key} bytes=${count}") }
        }
        let status = unsafe { ol_request_status(req) }
        let wake = unsafe { ol_request_wake_error(req) }
        let result = if (status == nativeSeekRangeStatus) {
            Completion.seekOutOfRange()
        } else if (status != 0 && wake != 0) {
            /*
             * The command wake failed after the request was queued, and the
             * request itself then failed. §5.1 keeps both: the first cause is
             * the request's own status, the wake error is a later cause with its
             * own (zero) progress. Reporting only the first would drop a fault
             * the operator needs; folding it into `wakeError` would hide it from
             * `causes`.
             */
            Completion.forIOFailure(status, count,
                later1: Option<(Int32, Int32, Int64)>.Some((IOErrorKind.Other, wake, 0)))
        } else {
            Completion(status, transferred: count,
                value: if (job.submission.opcode <= 4) { count } else { unsafe { ol_request_value(req) } },
                wakeError: wake)
        }
        unsafe { ol_request_ack(handle, req) }
        if (let Some(p) <- probe) { p.pause(LinuxProbe.AfterAck) }
        job.publish(result, probe)
    }

    private func dispatchLoop(): Unit {
        let wake = Array<Byte>(1, repeat: 0)
        while (true) {
            drain()
            if (synchronized(gate) { nativeStopping && pending.size == 0 }) { return }
            if (!disconnected) {
                try { disconnected = socket.read(wake) == 0 }
                catch (_: Exception) { disconnected = true }
                if (disconnected && !synchronized(gate) { closing }) {
                    host.stopAdmission()
                    spawn { host.shutdown() }
                }
            } else {
                sleep(Duration.millisecond * 5)
            }
        }
    }

    public func waitQueuedForProbe(count: Int32): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        for (_ in 0..5000) {
            if (unsafe { ol_engine_pending_done(handle) } >= count) { return }
            sleep(Duration.millisecond)
        }
        throw IllegalStateException("Completed records did not reach the notification queue")
    }

    public func disconnectForProbe(): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        socket.close()
    }

    /*
     * Breaks the notification channel at its next wake attempt. Queued
     * completion records are untouched, so the engine must take its documented
     * hard-error path instead of dropping work.
     */
    public func breakNotificationForProbe(): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        if (unsafe { ol_engine_break_notify(handle) } != 0) { throw IllegalStateException("Could not break wake channel") }
    }

    /* Makes the next `times` wake rounds behave as if the channel were not writable. */
    public func deferWakeForProbe(times: Int32): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        if (unsafe { ol_engine_hold_wake(handle, times) } != 0) { throw IllegalStateException("Could not defer wake") }
    }

    public func failCommandWakeForProbe(): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        unsafe { ol_engine_fail_command_wake(handle) }
    }

    /* Refuses the next `times` native request allocations on this engine's file binding. */
    public func failRequestAllocationForProbe(views: FileViews, times: Int32): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        let status = synchronized(gate) { unsafe { ol_file_fail_next_request(fileFor(views), times) } }
        if (status != 0) {
            throw IllegalStateException("Could not arm request allocation failure")
        }
    }

    /* Reads one retained-byte or queue metric of this engine. */
    public func metric(which: Int32): Int64 { unsafe { ol_engine_metric(handle, which) } }

    /* Reads one bounded event counter of this engine. */
    public func counter(which: Int32): Int64 { unsafe { ol_engine_counter(handle, which) } }

    /*
     * Enqueues one synthetic completion record for `views` under an arbitrary
     * key. The record is a real native request with a real lifetime but no
     * system call, so the dispatcher must reject it by identity before it reads
     * any count, payload or destination buffer.
     */
    public func synthesiseRecordForProbe(views: FileViews, key: Int64, status: Int32, count: Int64): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        let size: Int64 = if (count > 0) { count } else { 1 }
        let req = synchronized(gate) { unsafe { ol_request_new(fileFor(views), 1, 0, size, key) } }
        if (unsafe { req.isNull() }) { throw IllegalStateException("Could not create synthetic request") }
        /*
         * On success the completion path owns the record: its ack destroys it.
         * Freeing here as well would create a second owner for the same object.
         */
        if (unsafe { ol_request_synthesise(handle, req, status, count) } != 0) {
            unsafe { ol_request_free(req) }
            throw IllegalStateException("Could not synthesise record")
        }
    }

    /*
     * Fixes an engine-level interleaving: the dispatcher's empty-check window
     * or the wake write. The gated native thread does not hold the engine lock,
     * so producers keep running while the scenario drives its own state.
     */
    public func armEngineGate(point: Int32): Unit {
        if (probe.isNone()) { throw IllegalStateException("No Linux probe attached") }
        if (unsafe { ol_engine_gate_arm(handle, point) } != 0) { throw IllegalStateException("Engine gate already armed") }
    }

    /* Waits until the armed engine gate is hit; false when the bound expired. */
    public func awaitEngineGate(): Bool {
        for (_ in 0..5000) {
            if (unsafe { ol_engine_gate_wait(handle) } == 1) { return true }
            sleep(Duration.millisecond)
        }
        false
    }

    public func releaseEngineGate(): Unit { unsafe { ol_engine_gate_release(handle) } }

    /*
     * `owner=false` leaves the host alone: a combined entry owns it and shuts
     * it down once for both drivers.
     */
    public func shutdown(owner!: Bool = true): Unit {
        synchronized(gate) {
            if (closing) {
                while (!closed) { gate.wait() }
                return
            }
            closing = true
        }
        if (owner) { host.shutdown() }
        if (let Some(p) <- probe) { p.pause(LinuxProbe.BeforeNativeStop) }
        synchronized(gate) { nativeStopping = true }
        unsafe { ol_engine_stop(handle) }
        end.getOrThrow().get()
        socket.close()
        while (unsafe { ol_engine_joined(handle) } == 0) { sleep(Duration.millisecond) }
        if (let Some(p) <- probe) { p.pause(LinuxProbe.BeforeNativeFree) }
        if (unsafe { ol_engine_free(handle) } != 0) { throw IllegalStateException("Native engine still owns requests") }
        synchronized(gate) { closed = true; gate.notifyAll() }
    }
}

class LinuxBinding <: ProviderBinding {
    private let native: LinuxEngine
    private let file: CPointer<Unit>
    private let probe: Option<LinuxProbe>
    private let allocationFailure: Exception
    private var attached = false

    init(native: LinuxEngine, file: CPointer<Unit>, probe: Option<LinuxProbe>, allocationFailure: Exception) {
        this.native = native
        this.file = file
        this.probe = probe
        this.allocationFailure = allocationFailure
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (attached) { throw IllegalStateException("File binding already used") }
        attached = true
        let adapter = LinuxFile(native, file, host, allocationFailure)
        if (let Some(p) <- probe) { p.pause(LinuxProbe.BeforeBindCommit) }
        adapter
    }
}

class LinuxFile <: AttachedProvider {
    private let native: LinuxEngine
    private let file: CPointer<Unit>
    private let host: ProviderHost
    private let allocationFailure: Exception

    init(native: LinuxEngine, file: CPointer<Unit>, host: ProviderHost, allocationFailure: Exception) {
        this.native = native
        this.file = file
        this.host = host
        this.allocationFailure = allocationFailure
    }

    private let gate = Monitor()
    private var invoking = 0
    private var detached = false

    public func invoke(admitted: AdmittedRequest): Unit {
        synchronized(gate) {
            if (detached) { throw IllegalStateException("File binding retired") }
            invoking++
        }
        try { native.submit(host, admitted, file, allocationFailure) }
        finally { synchronized(gate) { invoking--; gate.notifyAll() } }
    }

    public func shutdown(): Unit {
        synchronized(gate) {
            while (invoking > 0) { gate.wait() }
            detached = true
        }
    }
}

/*
 * Retained-byte and queue metrics of a Linux engine. The byte metrics count
 * only what the engine holds for admitted requests: each request's byte buffer
 * and its native arbitration block, from submission until the ack retires it.
 * Engine fixed facilities (engine state, worker array, thread stacks, token,
 * sockets, pipes) and per-file objects are not included.
 */
public class LinuxEngineMetric {
    public static let Submitted: Int32 = 1
    public static let Completed: Int32 = 2
    public static let Acknowledged: Int32 = 3
    public static let Wakes: Int32 = 4
    public static let EmptyDrains: Int32 = 5
    public static let NotifyErrors: Int32 = 6
    public static let PendingDone: Int32 = 7
    public static let Outstanding: Int32 = 8
    public static let OutstandingControl: Int32 = 9
    public static let Fatal: Int32 = 10
    public static let Joined: Int32 = 11
    public static let Stopping: Int32 = 12
    public static let BufferBytes: Int32 = 13
    public static let BufferBytesPeak: Int32 = 14
    public static let RequestBytes: Int32 = 15
    public static let RequestBytesPeak: Int32 = 16
    public static let DataLive: Int32 = 17
    public static let DataPeak: Int32 = 18
    public static let ControlLive: Int32 = 19
    public static let RetainedBytes: Int32 = 20
    public static let RetainedBytesPeak: Int32 = 21
    public static let Capacity: Int32 = 22
    public static let Quota: Int32 = 23
    public static let BlockBytes: Int32 = 24
}

/* Bounded per-engine event counters. */
public class LinuxEngineEvent {
    public static let Syscalls: Int32 = 1
    public static let StopBeforeClaim: Int32 = 2
    public static let WakeDeferred: Int32 = 3
    public static let GateHits: Int32 = 4
    public static let SubmittedData: Int32 = 5
    public static let SubmittedSeek: Int32 = 6
    public static let SubmittedPosition: Int32 = 7
    public static let SubmittedFlush: Int32 = 8
    public static let SubmittedClose: Int32 = 9
    public static let RejectedTestRecords: Int32 = 10
}

/* Engine-level gate points: interleavings no single request owns. */
public class LinuxGate {
    public static let BeforeTake: Int32 = 1
    public static let AfterTake: Int32 = 2
    public static let BeforeWake: Int32 = 4
}
