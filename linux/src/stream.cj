/*
 * Managed adapter for the native stream lane.
 *
 * Assembly is the caller's job: this type adopts a descriptor the caller
 * already owns and has already connected or created. It never listens,
 * connects or creates a socket, so it is not a network API.
 *
 * The lane's shape differs from the file lane in one way that matters: there
 * is no per-request worker. One poll thread owns every system call, and a
 * permit authorizes exactly one attempt. The adapter therefore has one
 * dispatcher waiting on completions and no per-request thread to park.
 */
package oros_linux

import oros.bytes.ByteView
import oros.io.*
import oros.time.{Clock, SystemClock}
import std.collection.HashMap
import std.net.TcpSocket
import std.sync.Monitor

foreign {
    func ol_stream_engine_new(dataCapacity: Int64): CPointer<Unit>
    func ol_stream_engine_port(engine: CPointer<Unit>): Int32
    func ol_stream_engine_token(engine: CPointer<Unit>, index: Int32): Int32
    func ol_stream_from_fd(engine: CPointer<Unit>, fd: Int32, error: CPointer<Int32>): CPointer<Unit>
    func ol_stream_from_fd_tcp(engine: CPointer<Unit>, fd: Int32, error: CPointer<Int32>): CPointer<Unit>
    func ol_stream_tcp_query_new(stream: CPointer<Unit>, option: Int32, key: Int64): CPointer<Unit>
    func ol_stream_tcp_apply_new(stream: CPointer<Unit>, tags: CPointer<Int32>, values: CPointer<Int64>,
        count: Int32, key: Int64): CPointer<Unit>
    func ol_stream_release(stream: CPointer<Unit>): Int32
    func ol_stream_engine_request_shutdown(engine: CPointer<Unit>): CPointer<Unit>
    func ol_stream_exit_outcome(control: CPointer<Unit>): Int32
    func ol_stream_ack_exit(engine: CPointer<Unit>): Int32
    func ol_stream_engine_release(engine: CPointer<Unit>): Int32
    func ol_stream_engine_ready_to_release(engine: CPointer<Unit>): Int32
    func ol_stream_exit_stage(engine: CPointer<Unit>): Int32
    func ol_stream_engine_destroy(engine: CPointer<Unit>): Int32
    func ol_stream_released_fd(stream: CPointer<Unit>): Int64
    func ol_stream_request_overhead(): Int64
    func ol_stream_request_new(stream: CPointer<Unit>, op: Int32, size: Int64, key: Int64): CPointer<Unit>
    func ol_stream_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_stream_request_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_stream_request_decide(request: CPointer<Unit>, status: Int32, count: Int64): Int32
    func ol_stream_request_status(request: CPointer<Unit>): Int32
    func ol_stream_request_key(request: CPointer<Unit>): Int64
    func ol_stream_request_first_native(request: CPointer<Unit>): Int32
    func ol_stream_request_failure_reason(request: CPointer<Unit>): Int32
    func ol_stream_request_later_count(request: CPointer<Unit>): Int32
    func ol_stream_request_later(request: CPointer<Unit>, index: Int32, kind: CPointer<Int32>,
        native: CPointer<Int32>, bytes: CPointer<Int64>): Int32
    func ol_stream_request_count(request: CPointer<Unit>): Int64
    func ol_stream_request_value(request: CPointer<Unit>): Int64
    func ol_stream_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_stream_take_dispatch(engine: CPointer<Unit>): CPointer<Unit>
    func ol_stream_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Unit
    func ol_stream_request_free(request: CPointer<Unit>): Unit
    func ol_stream_take_notify_fault(engine: CPointer<Unit>): Int32
    func ol_stream_notify_error(engine: CPointer<Unit>): Int32
    func ol_stream_end_dispatch(engine: CPointer<Unit>): Unit
}

/* Native opcodes, mirroring ol_stream.h. */
class StreamOp {
    static let Read: Int32 = 1
    static let Write: Int32 = 2
    static let ShutdownWrite: Int32 = 3
    static let Close: Int32 = 4
    static let TcpOptions: Int32 = 5
    /* A record the lane never decided; only a fault can expose it. */
    static let NotDecided: Int32 = -4
}

/* Closed TCP option tags from ol_stream.h; these are the whole native protocol. */
class StreamTcpTag {
    static let NoDelay: Int32 = 1
    static let KeepAlive: Int32 = 2
    static let ReceiveBuffer: Int32 = 3
    static let SendBuffer: Int32 = 4
}

/* Supplementary socket data failure tags from ol_stream.h. */
class StreamFailureReason {
    static let Unclassified: Int32 = 0
    static let SocketReset: Int32 = 1
    static let SocketBrokenPipe: Int32 = 2
}

/* One admitted stream request, from submission until its record is consumed. */
class StreamJob {
    let host: ProviderHost
    let admission: Admission
    let request: CPointer<Unit>
    let key: Int64
    let probe: Option<Instrumentation>
    let opcode: Int32
    let size: Int64
    let destination: Option<Array<Byte>>

    init(host: ProviderHost, admission: Admission, request: CPointer<Unit>, key: Int64, opcode: Int32,
        size: Int64, destination: Option<Array<Byte>>, probe: Option<Instrumentation>) {
        this.host = host
        this.admission = admission
        this.request = request
        this.key = key
        this.opcode = opcode
        this.size = size
        this.destination = destination
        this.probe = probe
    }

    /* Seal the host's stop route before freeing the delegated authority. */
    func publish(completion: Completion): Unit {
        host.publish(admission, completion, true)
        if (let Some(p) <- probe) {
            if (opcode == StreamOp.Read || opcode == StreamOp.Write) {
                p.recordStreamEvent(key, "sealed", completion.transferred, 0)
                p.pause(ProbePoint.AfterPublish)
            }
        }
        unsafe { ol_stream_request_free(request) }
        if (let Some(p) <- probe) {
            if (opcode == StreamOp.Read || opcode == StreamOp.Write) {
                p.recordStreamEvent(key, "authority-enter", completion.transferred, 0)
            }
        }
        host.authorityRetired(admission)
        if (let Some(p) <- probe) {
            if (opcode == StreamOp.Read || opcode == StreamOp.Write) {
                p.recordStreamEvent(key, "authority-return", completion.transferred, 0)
                p.recordStreamEvent(key, "public-complete", completion.transferred, 0)
            }
        }
    }
}

/* Reserved with the adapter; streams never insert close into the ordinary map. */
class StreamClose {
    let host: ProviderHost
    let stream: CPointer<Unit>
    var admission: Option<Admission> = None
    var request = unsafe { CPointer<Unit>() }
    var key: Int64 = 0
    var next: Option<StreamClose> = None

    init(host: ProviderHost, stream: CPointer<Unit>) {
        this.host = host
        this.stream = stream
    }

    func publish(completion: Completion): Unit {
        unsafe { ol_stream_request_free(request) }
        let closing = admission.getOrThrow()
        admission = None
        host.publish(closing, completion, true)
    }
}

/*
 * The authority a stream request presents to its provider: a stop offer is the
 * lane's own permit arbitration, so a stop that fails to win says so.
 */
class StreamAuthority <: RequestAuthority {
    private let request: CPointer<Unit>

    init(request: CPointer<Unit>) {
        this.request = request
    }

    public func install(initialStop: Option<IOErrorKind>): Unit {
        /* The admission-time stop is latched before submission, not on install. */
        if (let Some(kind) <- initialStop) { unsafe { ol_stream_request_stop(request, kind.statusCode); () } }
    }

    public func offerStop(kind: IOErrorKind): Bool { unsafe { ol_stream_request_stop(request, kind.statusCode) != 0 } }
}

/* One endpoint plus its binding, as the provider lane sees it. */
public class LinuxStreamEngine {
    /* Acquisition and every adopted direction use the same absolute deadlines. */
    public let clock: Clock
    private let gate = Monitor()
    private let pending = HashMap<Int64, StreamJob>()
    private var pendingClose: Option<StreamClose> = None
    /* Only the dispatcher reads completion causes. Reuse its out parameters. */
    private let causeKind = Array<Int32>(1, repeat: 0)
    private let causeNative = Array<Int32>(1, repeat: 0)
    private let causeBytes = Array<Int64>(1, repeat: 0)
    private let native: CPointer<Unit>
    private let bridge: TcpSocket
    private let host: ProviderEngine
    private let probe: Option<Instrumentation>
    private let teardown: Option<LinuxTeardown>
    private let externalFault: Option<(Int32) -> Unit>
    private let allocationFailure = IllegalStateException("Native stream request allocation failed")
    private var end: Option<Future<Unit>> = None
    private var stopping = false
    private var stopped = false
    private var faulted = false // dispatcher-owned
    /*
     * The private owner is told once that a fault has started (with 0, cause
     * not yet known) and once more with the real latched errno as soon as the
     * native side has it. The two are separate facts: the first fences, the
     * second names the cause. A value of 0 here means "already fenced".
     */
    private var faultCauseReported = false // dispatcher-owned

    public init(limits!: EngineLimits = EngineLimits(65536, 8, 4), clock!: Clock = SystemClock()) {
        this.clock = clock
        this.probe = None
        this.host = ProviderEngine(limits, clock)
        let owner = LinuxTeardown()
        this.teardown = Some(owner)
        this.externalFault = None
        (this.native, this.bridge) = startNative(limits, None)
        startDispatcher()
        try {
            owner.start({ =>
                host.shutdown()
                stopDriver()
            })
        } catch (failure: Exception) {
            stopDriver()
            throw failure
        } catch (failure: Error) {
            stopDriver()
            throw failure
        }
    }

    /*
     * Assembles onto a host the caller owns, so a file driver and a stream
     * driver can share one credit pool and one binding count (R2). This driver
     * still owns its native poll thread; nothing else is shared.
     */
    init(host: ProviderEngine, clock: Clock, limits: EngineLimits, probe: Option<Instrumentation>, teardown: Option<LinuxTeardown>,
        externalFault!: Option<(Int32) -> Unit> = None) {
        this.clock = clock
        this.host = host
        this.probe = probe
        this.teardown = teardown
        this.externalFault = externalFault
        (this.native, this.bridge) = startNative(limits, probe)
        startDispatcher()
    }

    private static func streamPollCapacity(limits: EngineLimits): Int64 {
        // Each binding has at most two ordinary data slots.
        let credits = limits.ordinaryCompletions
        if (limits.maxBindings <= credits / 2) { return limits.maxBindings * 2 }
        credits
    }

    private static func startNative(limits: EngineLimits, probe: Option<Instrumentation>): (CPointer<Unit>, TcpSocket) {
        let engine = unsafe { ol_stream_engine_new(streamPollCapacity(limits)) }
        if (unsafe { engine.isNull() }) { throw IllegalStateException("Could not start native stream engine") }
        var connected = false
        try {
            let bridge = connectLinuxWake(unsafe { ol_stream_engine_port(engine) },
                { i => UInt8(unsafe { ol_stream_engine_token(engine, i) }) }, probe)
            connected = true
            (engine, bridge)
        } finally {
            if (!connected) { retireNative(engine, false) }
        }
    }

    private func startDispatcher(): Unit {
        try {
            if (ObserveLinuxExit) { checkStreamDispatcherStart(native) }
            end = Some(spawn { dispatchLoop() })
        } catch (failure: Exception) {
            bridge.close()
            retireNative(native, false)
            throw failure
        } catch (failure: Error) {
            bridge.close()
            retireNative(native, false)
            throw failure
        }
    }

    /** Transfer an exclusively owned connected TCP socket or OS pipe end. Match capabilities to its direction.
     * No borrowing or live aliases: O_NONBLOCK is shared by aliases. TCP linger must be off or zero.
     * On failure the caller retains the fd; on success use the views and never close the raw fd. */
    public func adopt(fd: Int32, capabilities: CapabilitySet): StreamViews {
        bindFD(LinuxStreamBinding(this, fd, probe), capabilities)
    }

    func adoptTracked(fd: Int32, capabilities: CapabilitySet, release: StreamRelease): StreamViews {
        bindFD(LinuxStreamBinding(this, fd, probe, release: Some(release)), capabilities)
    }

    /** Transfer an exclusively owned, already connected Internet TCP socket and expose
     * the typed option facet. Same ownership and flag contract as `adopt`; the profile is
     * verified natively from the socket identity (IPv4/IPv6 stream, protocol TCP), never
     * from a consumed SO_ERROR. Options are refused on an ordinary `adopt`. */
    public func adoptTcp(fd: Int32, capabilities: CapabilitySet): StreamViews {
        let binding = LinuxStreamBinding(this, fd, probe, tcp: true)
        bindFD(binding, capabilities)
    }

    private func bindFD(binding: LinuxStreamBinding, capabilities: CapabilitySet): StreamViews {
        let reservation = if (capabilities.operations == CapabilitySet.StreamDuplexOperations) {
            capabilities.maxNativeBytes / 2
        } else { capabilities.maxNativeBytes }
        let overhead = unsafe { ol_stream_request_overhead() }
        if (reservation < overhead || capabilities.maxPayloadBytes > reservation - overhead) {
            throw IllegalArgumentException("Stream payload and authority do not fit the directional native-byte reservation")
        }
        /* Only the opted-in entry point may ask the host for the option facet. */
        if (binding.tcp) { host.bindTcpStream(binding, capabilities) } else { host.bindStream(binding, capabilities) }
    }

    /*
     * Adoption reports its own refusal, so neither the class nor the native
     * status is guessed: an invalid descriptor is an argument error and
     * everything else carries the exact code it failed with.
     */
    func prepareEndpoint(fd: Int32): CPointer<Unit> {
        prepareEndpoint(fd, false)
    }

    /* A TCP adoption re-verifies the socket profile before taking ownership. */
    func prepareTcpEndpoint(fd: Int32): CPointer<Unit> {
        prepareEndpoint(fd, true)
    }

    private func prepareEndpoint(fd: Int32, tcp: Bool): CPointer<Unit> {
        let error = Array<Int32>(1, repeat: 0)
        let stream = unsafe {
            let pin = acquireArrayRawData(error)
            try {
                if (tcp) { ol_stream_from_fd_tcp(native, fd, CPointer<Int32>(pin.pointer)) }
                else { ol_stream_from_fd(native, fd, CPointer<Int32>(pin.pointer)) }
            } finally { releaseArrayRawData(pin) }
        }
        if (unsafe { stream.isNull() }) {
            let code = -error[0]
            if (code == EINVAL) {
                throw IllegalArgumentException(
                    "Could not prepare the stream descriptor (native status ${code})")
            }
            throw IOException(IOErrorKind.Other, 0, nativeStatus: code)
        }
        stream
    }


    private func dispatchLoop(): Unit {
        let hint = Array<Byte>(1, repeat: 0)
        var disconnected = false
        while (true) {
            var drained = 0
            while (true) {
                if (unsafe { ol_stream_take_notify_fault(native) } == 1) {
                    disconnected = true
                    onNotificationFault()
                }
                let record = unsafe { ol_stream_take_dispatch(native) }
                if (unsafe { record.isNull() }) { break }
                settle(record)
                drained++
                if (drained == 32) { break }
            }
            if (synchronized(gate) { stopping && pending.size == 0 && pendingClose.isNone() }) { return }
            if (drained == 32) { continue }
            if (!disconnected) {
                try { disconnected = bridge.read(hint) == 0 }
                catch (_: Exception) { disconnected = true }
                if (disconnected) { onNotificationFault() }
            } else {
                /* Only the fault drain polls. The healthy path parks in std. */
                publishFaultCause()
                sleep(Duration.millisecond * 5)
            }
        }
    }

    private func onNotificationFault(): Unit {
        if (!synchronized(gate) { stopping } && beginFaultDrain() && ObserveLinuxExit) {
            noteStreamNotifyFault()
        }
    }

    /*
     * The record is the identity. A record whose key is not live, or whose
     * pointer is not the one registered for that key, is acknowledged and
     * dropped without reading its count or touching a destination.
     */
    private func settle(record: CPointer<Unit>): Unit {
        let key = unsafe { ol_stream_request_key(record) }
        let job: Option<StreamJob> = synchronized(gate) {
            if (let Some(found) <- pending.get(key)) {
                if (unsafe { ol_pointer_equal(record, found.request) } == 1) { Some(found) } else { None }
            } else { None }
        }
        if (let Some(found) <- job) {
            let settled = if (found.opcode == StreamOp.TcpOptions) { tcpCompletion(record) }
                else { completionFor(record, found.size) }
            if (let Some(result) <- settled) {
                synchronized(gate) { pending.remove(key) }
                consume(found, record, result)
            } else {
                faultRecord(key)
            }
        } else if (let Some(closing) <- takeClose(key, record, remove: false)) {
            if (let Some(result) <- closeCompletion(record)) {
                takeClose(key, record, remove: true)
                unsafe { ol_stream_ack(native, record) }
                closing.publish(result)
            } else {
                faultRecord(key)
            }
        } else {
            /* Unknown identity: retire the record without reading it. */
            unsafe { ol_stream_ack(native, record) }
            unsafe { ol_stream_request_free(record) }
        }
    }

    private func faultRecord(key: Int64): Unit {
        /* The untrusted admission remains pending, with its native record unacked. */
        if (beginFaultDrain() && ObserveLinuxExit) { noteStreamFault(key) }
    }

    /*
     * Fencing cannot wait for the native latch: a bridge EOF can be observed
     * before the poll thread has recorded its own error. So the owner is told
     * immediately (0 = "a fault started, cause pending") and again with the
     * real errno once that errno exists. Reporting 0 only would let the owner
     * record "unknown" as the cause and never correct it.
     */
    private func beginFaultDrain(): Bool {
        if (faulted) {
            publishFaultCause()
            return false
        }
        faulted = true
        if (let Some(notify) <- externalFault) { notify(0) }
        else {
            host.stopAdmission()
            teardown.getOrThrow().request()
        }
        publishFaultCause()
        true
    }

    /* Delivers the latched cause at most once, and only when it is known. */
    private func publishFaultCause(): Unit {
        if (faultCauseReported) { return }
        let code = unsafe { ol_stream_notify_error(native) }
        if (code == 0) { return }
        faultCauseReported = true
        if (let Some(notify) <- externalFault) { notify(code) }
    }

    private func takeClose(key: Int64, record: CPointer<Unit>, remove!: Bool): Option<StreamClose> {
        synchronized(gate) {
            var previous: Option<StreamClose> = None
            var current = pendingClose
            while (let Some(close) <- current) {
                if (close.key == key && unsafe { ol_pointer_equal(close.request, record) } == 1) {
                    if (!remove) { return current }
                    if (let Some(prior) <- previous) {
                        prior.next = close.next
                    } else {
                        pendingClose = close.next
                    }
                    close.next = None
                    return current
                }
                previous = current
                current = close.next
            }
            None
        }
    }

    func submitClose(close: StreamClose, admission: Admission): Unit {
        let key = admission.sequence
        let request = unsafe { ol_stream_request_new(close.stream, StreamOp.Close, 0, key) }
        if (unsafe { request.isNull() }) {
            throw IllegalStateException("Reserved native stream close is unavailable")
        }
        synchronized(gate) {
            close.key = key
            close.request = request
            close.admission = Some(admission)
            close.next = pendingClose
            pendingClose = Some(close)
        }
        let submitted = unsafe { ol_stream_submit(native, request) }
        if (submitted != 0) {
            takeClose(key, request, remove: true)
            close.publish(Completion(nmStatus(submitted)))
        }
    }

    private func closeCompletion(record: CPointer<Unit>): Option<Completion> {
        let status = unsafe { ol_stream_request_status(record) }
        if (status < 0 || unsafe {
            ol_stream_request_count(record) != 0 || ol_stream_request_later_count(record) != 0
        }) { return None }
        /* The host's reserved stop/release result is materialized on observation. */
        Some(Completion(status))
    }

    private func completionFor(record: CPointer<Unit>, size: Int64): Option<Completion> {
        let status = unsafe { ol_stream_request_status(record) }
        let count = unsafe { ol_stream_request_count(record) }
        if (count < 0 || count > size) { return None }
        let reason = if (status > 0) { unsafe { ol_stream_request_failure_reason(record) } }
            else { StreamFailureReason.Unclassified }
        let decoded: ?IOFailureReason = match (reason) {
            case _ where reason == StreamFailureReason.Unclassified => None
            case _ where reason == StreamFailureReason.SocketReset => Some(IOFailureReason.SocketReset)
            case _ where reason == StreamFailureReason.SocketBrokenPipe => Some(IOFailureReason.SocketBrokenPipe)
            case _ => return None
        }
        /*
         * Read this generation's sealed causes before the ack retires the
         * request, then validate them: child progress must be non-negative and
         * must not exceed the top-level amount, and a successful record may not
         * carry any (§5.1).
         */
        let laterCount = unsafe { ol_stream_request_later_count(record) }
        if (laterCount < 0 || laterCount > 2 || (status == 0 && laterCount != 0)) { return None }
        var result = if (laterCount == 0) {
            Completion(status, transferred: count, value: count)
        } else {
            let later1 = readCause(record, 0, count)
            if (later1.isNone()) { return None }
            let later2: Option<(Int32, Int32, Int64)> = if (laterCount == 2) {
                let cause = readCause(record, 1, count)
                if (cause.isNone()) { return None }
                cause
            } else { None }
            let firstNative = unsafe { ol_stream_request_first_native(record) }
            Completion.forIOFailure(status, count, nativeStatus: firstNative, later1: later1, later2: later2)
        }
        if (let Some(value) <- decoded) { result = result.withFailureReason(value) }
        Some(result)
    }

    /*
     * A control record carries no payload: zero progress, and for a query the
     * effective kernel value. Any positive amount or negative count is a
     * protocol fault, exactly as for data.
     */
    private func tcpCompletion(record: CPointer<Unit>): Option<Completion> {
        let status = unsafe { ol_stream_request_status(record) }
        let count = unsafe { ol_stream_request_count(record) }
        /* Negative statuses are the lane's own stop classes, not faults; only
         * an undecided record is a protocol error. */
        if (status == StreamOp.NotDecided || count != 0) { return None }
        if (status == 0) {
            /* A success carries neither causes nor a native errno. */
            if (unsafe { ol_stream_request_later_count(record) } != 0) { return None }
            return Some(Completion(0, transferred: 0, value: unsafe { ol_stream_request_value(record) }))
        }
        /*
         * A refusal keeps its exact native errno beside the class: a stop that
         * won after its syscall returned reports both, with the real errno in
         * its own cause and zero progress.
         */
        let laterCount = unsafe { ol_stream_request_later_count(record) }
        if (laterCount < 0 || laterCount > 2) { return None }
        let native = unsafe { ol_stream_request_first_native(record) }
        if (laterCount == 0) {
            return Some(if (native > 0) { Completion.forIOFailure(status, 0, nativeStatus: native) }
                else { Completion(status) })
        }
        let later1 = readCause(record, 0, 0)
        if (later1.isNone()) { return None }
        let later2: Option<(Int32, Int32, Int64)> = if (laterCount == 2) {
            let cause = readCause(record, 1, 0)
            if (cause.isNone()) { return None }
            cause
        } else { None }
        Some(Completion.forIOFailure(status, 0, nativeStatus: native, later1: later1, later2: later2))
    }

    private func readCause(record: CPointer<Unit>, index: Int32, count: Int64): Option<(Int32, Int32, Int64)> {
        let ok = unsafe {
            let kindHandle = acquireArrayRawData(causeKind)
            let nativeHandle = acquireArrayRawData(causeNative)
            let bytesHandle = acquireArrayRawData(causeBytes)
            let status = ol_stream_request_later(record, index,
                CPointer<Int32>(kindHandle.pointer), CPointer<Int32>(nativeHandle.pointer), CPointer<Int64>(bytesHandle.pointer))
            releaseArrayRawData(bytesHandle)
            releaseArrayRawData(nativeHandle)
            releaseArrayRawData(kindHandle)
            status
        }
        if (ok != 0 || causeBytes[0] < 0 || causeBytes[0] > count) { return None }
        let kind = causeKind[0]
        let code = causeNative[0]
        if (!((kind == IOErrorKind.Other.statusCode && code > 0) || (kind == IOErrorKind.WriteZero.statusCode && code == 0))) {
            return None
        }
        Some((kind, code, causeBytes[0]))
    }

    private func consume(job: StreamJob, record: CPointer<Unit>, completion: Completion): Unit {
        let count = completion.transferred
        if (job.opcode == StreamOp.Read || job.opcode == StreamOp.Write) {
            if (let Some(p) <- probe) { p.recordStreamEvent(job.key, "record", count, 0) }
        }
        if (let Some(destination) <- job.destination) {
            var copied: Int64 = 0
            if (count > 0) {
                unsafe {
                    let source = ol_stream_request_buffer(record)
                    while (copied < count) {
                        destination[copied] = source.read(copied)
                        copied++
                    }
                }
            }
            if (let Some(p) <- probe) { p.recordStreamEvent(job.key, "read-copy", count, copied) }
        }
        unsafe { ol_stream_ack(native, record) }
        if (job.opcode == StreamOp.Read || job.opcode == StreamOp.Write) {
            if (let Some(p) <- probe) { p.recordStreamEvent(job.key, "ack", count, 0) }
        }
        job.publish(completion)
    }

    func submit(host: ProviderHost, admitted: AdmittedRequest, stream: CPointer<Unit>): Unit {
        let (opcode, size) = match (admitted.request) {
            case ReadSeq(destination, capacity) => (StreamOp.Read, capacity)
            case WriteSeq(source) => (StreamOp.Write, source.size)
            case ShutdownWrite => (StreamOp.ShutdownWrite, 0)
            /* The host routes only stream operations to a stream binding. */
            case _ => throw IllegalStateException("A stream binding received a non-stream operation")
        }
        let key = admitted.admission.sequence
        let request = unsafe { ol_stream_request_new(stream, opcode, size, key) }
        if (unsafe { request.isNull() }) {
            if (ObserveLinuxExit) { recordStreamAllocationFailure(allocationFailure) }
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raised: Some(allocationFailure)))
            host.publish(admitted.admission, result, true)
            return
        }
        let job = try {
            let destination = match (admitted.request) {
                case ReadSeq(destination, _) => Some(destination)
                case _ => Option<Array<Byte>>.None
            }
            let prepared = StreamJob(host, admitted.admission, request, key, opcode, size, destination, probe)
            if (ObserveLinuxExit) { checkStreamAuthorityPreparation() }
            if (let WriteSeq(source) <- admitted.request) { prepareWrite(request, key, source) }
            synchronized(gate) { pending[key] = prepared }
            host.delegate(admitted.admission, StreamAuthority(request))
            prepared
        } catch (failure: Exception) {
            discardPreparation(request, key)
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raised: Some(failure)))
            host.publish(admitted.admission, result, true)
            return
        } catch (failure: Error) {
            discardPreparation(request, key)
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raisedError: Some(failure)))
            host.publish(admitted.admission, result, true)
            return
        }
        let submitted = if (opcode == StreamOp.Read || opcode == StreamOp.Write) {
            if (let Some(p) <- probe) {
                p.submitStream(key, size, native, request)
            } else {
                unsafe { ol_stream_submit(native, request) }
            }
        } else {
            unsafe { ol_stream_submit(native, request) }
        }
        if (submitted != 0) {
            synchronized(gate) { pending.remove(key) }
            let refusal = nmStatus(submitted)
            if (unsafe { ol_stream_request_decide(request, refusal, 0) } != 0) {
                throw IllegalStateException("Delegated stream request was already decided")
            }
            job.publish(Completion(refusal))
        }
    }

    /*
     * A TCP option query or batch is one control admission on this binding.
     * The native request stores its own bounded packet, so nothing is staged on
     * this side after the synchronous facet call returns.
     */
    func submitTcpOptions(host: ProviderHost, admitted: AdmittedRequest, stream: CPointer<Unit>,
        tags: Array<Int32>, values: Array<Int64>, query: Bool): Unit {
        let key = admitted.admission.sequence
        let request = unsafe {
            if (query) {
                ol_stream_tcp_query_new(stream, tags[0], key)
            } else {
                let tagPin = acquireArrayRawData(tags)
                try {
                    let valuePin = acquireArrayRawData(values)
                    try {
                        ol_stream_tcp_apply_new(stream, CPointer<Int32>(tagPin.pointer),
                            CPointer<Int64>(valuePin.pointer), Int32(tags.size), key)
                    } finally { releaseArrayRawData(valuePin) }
                } finally { releaseArrayRawData(tagPin) }
            }
        }
        if (unsafe { request.isNull() }) {
            if (ObserveLinuxExit) { recordStreamAllocationFailure(allocationFailure) }
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raised: Some(allocationFailure)))
            host.publish(admitted.admission, result, true)
            return
        }
        let job = try {
            let prepared = StreamJob(host, admitted.admission, request, key, StreamOp.TcpOptions, 0,
                Option<Array<Byte>>.None, probe)
            if (ObserveLinuxExit) { checkStreamAuthorityPreparation() }
            synchronized(gate) { pending[key] = prepared }
            host.delegate(admitted.admission, StreamAuthority(request))
            prepared
        } catch (failure: Exception) {
            discardPreparation(request, key)
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raised: Some(failure)))
            host.publish(admitted.admission, result, true)
            return
        } catch (failure: Error) {
            discardPreparation(request, key)
            let result = host.decideBeforeDelegation(admitted.admission, Completion(0, raisedError: Some(failure)))
            host.publish(admitted.admission, result, true)
            return
        }
        let submitted = unsafe { ol_stream_submit(native, request) }
        if (submitted != 0) {
            synchronized(gate) { pending.remove(key) }
            let refusal = nmStatus(submitted)
            if (unsafe { ol_stream_request_decide(request, refusal, 0) } != 0) {
                throw IllegalStateException("Delegated stream request was already decided")
            }
            job.publish(Completion(refusal))
        }
    }

    private func discardPreparation(request: CPointer<Unit>, key: Int64): Unit {
        synchronized(gate) { pending.remove(key) }
        unsafe { ol_stream_request_free(request) }
    }

    private func prepareWrite(request: CPointer<Unit>, key: Int64, source: ByteView): Unit {
        var copied: Int64 = 0
        unsafe {
            let buffer = ol_stream_request_buffer(request)
            while (copied < source.size) {
                buffer.write(copied, source[copied])
                copied++
            }
        }
        if (let Some(p) <- probe) { p.recordStreamEvent(key, "write-copy", source.size, copied) }
    }

    /* Negative errno from a rejected submission, as an Oros kind. */
    private func nmStatus(errno: Int32): Int32 {
        if (errno == -EBUSY) { IOErrorKind.Busy.statusCode }
        else if (errno == -ECANCELED) { IOErrorKind.Cancelled.statusCode }
        else { IOErrorKind.Other.statusCode }
    }

    static let EBUSY: Int32 = 16
    static let ECANCELED: Int32 = 125
    static let EINVAL: Int32 = 22

    /*
     * Retire bindings with their dispatcher still running. The combined
     * owner calls stopDriver only after its shared host has retired both lanes.
     */

    public func shutdown(): Unit {
        let owner = teardown.getOrThrow()
        host.stopAdmission()
        owner.request()
        if (ObserveLinuxExit) { noteStreamTeardownCaller() }
        owner.awaitExit()
    }

    func stopDriver(): Unit {
        synchronized(gate) {
            if (stopping) {
                while (!stopped) { gate.wait() }
                return
            }
            stopping = true
            gate.notifyAll()
        }
        unsafe { ol_stream_end_dispatch(native) }
        end.getOrThrow().get()
        bridge.close()
        retireNative(native, true, onFault: externalFault)
        synchronized(gate) { stopped = true; gate.notifyAll() }
        if (ObserveLinuxExit) { noteStreamDestroyDone() }
    }

    /*
     * `onFault` receives the terminal channel error, if any, at the last
     * moment the latch is still readable: the thread is really joined and the
     * engine block is still alive. The private owner accepts this late fact
     * until its own stopDrivers returns, so a fault latched during teardown is
     * still reported once and with its real code.
     */
    private static func retireNative(engine: CPointer<Unit>, observe: Bool,
        onFault!: Option<(Int32) -> Unit> = None): Unit {
        let confirmation = unsafe { ol_stream_engine_request_shutdown(engine) }
        var outcome = unsafe { ol_stream_exit_outcome(confirmation) }
        if (ObserveLinuxExit && observe && outcome == 0) { noteStreamJoinPending() }
        while (outcome == 0) {
            sleep(Duration.millisecond)
            outcome = unsafe { ol_stream_exit_outcome(confirmation) }
        }
        if (outcome != 1) { throw IllegalStateException("Native stream worker could not join") }
        // The reaper can free the exit record as soon as it receives the ack.
        let fault: Int32 = if (onFault.isSome()) { unsafe { ol_stream_notify_error(engine) } } else { 0 }
        if (unsafe { ol_stream_ack_exit(engine) } != 0) {
            throw IllegalStateException("Native stream exit confirmation is not ready for acknowledgement")
        }
        if (fault > 0) {
            if (let Some(report) <- onFault) { report(fault) }
        }
        while (unsafe { ol_stream_engine_ready_to_release(engine) } == 0) {
            sleep(Duration.millisecond)
        }
        if (unsafe { ol_stream_engine_release(engine) } != 0) {
            throw IllegalStateException("Native stream engine still owns requests")
        }
        if (ObserveLinuxExit && observe) { holdStreamDestroy(unsafe { ol_stream_exit_stage(engine) }) }
        if (unsafe { ol_stream_engine_destroy(engine) } != 0) {
            throw IllegalStateException("Native stream engine still has control references")
        }
    }
}

/* Optional proof for an assembler lending views of an endpoint it owns. */
class StreamRelease {
    private let gate = Monitor()
    private var released = false

    func confirm(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
    func awaitRelease(): Unit { synchronized(gate) { while (!released) { gate.wait() } } }
    func confirmed(): Bool { synchronized(gate) { released } }
}

class LinuxStreamBinding <: ProviderBinding {
    private let engine: LinuxStreamEngine
    private let fd: Int32
    private let probe: Option<Instrumentation>
    private let release: Option<StreamRelease>
    /* Set only by adoptTcp; the native side re-verifies the socket profile. */
    let tcp: Bool
    private var attached = false

    init(engine: LinuxStreamEngine, fd: Int32, probe: Option<Instrumentation>, release!: Option<StreamRelease> = None,
        tcp!: Bool = false) {
        this.engine = engine
        this.fd = fd
        this.probe = probe
        this.release = release
        this.tcp = tcp
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (attached) { throw IllegalStateException("Stream binding already used") }
        attached = true
        let stream = if (tcp) { engine.prepareTcpEndpoint(fd) } else { engine.prepareEndpoint(fd) }
        try {
            let adapter = if (tcp) {
                LinuxTcpStreamAdapter(engine, stream, host, release)
            } else {
                LinuxStreamAdapter(engine, stream, host, release)
            }
            if (let Some(p) <- probe) { p.pause(ProbePoint.BeforeBindCommit) }
            adapter
        } catch (failure: Exception) {
            unsafe { ol_stream_release(stream); () }
            throw failure
        } catch (failure: Error) {
            unsafe { ol_stream_release(stream); () }
            throw failure
        }
    }
}

open class LinuxStreamAdapter <: AttachedProvider {
    let engine: LinuxStreamEngine
    private let stream: CPointer<Unit>
    private let host: ProviderHost
    private let close: StreamClose
    private let release: Option<StreamRelease>
    private let gate = Monitor()
    private var invoking = 0
    private var detached = false

    init(engine: LinuxStreamEngine, stream: CPointer<Unit>, host: ProviderHost, release: Option<StreamRelease>) {
        this.engine = engine
        this.stream = stream
        this.host = host
        this.release = release
        this.close = StreamClose(host, stream)
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        enter()
        try {
            if (let Close <- admitted.request) {
                engine.submitClose(close, admitted.admission)
            } else {
                engine.submit(host, admitted, stream)
            }
        } finally { leave() }
    }

    func enter(): Unit {
        synchronized(gate) {
            if (detached) { throw IllegalStateException("Stream binding retired") }
            invoking++
        }
    }

    func leave(): Unit { synchronized(gate) { invoking--; gate.notifyAll() } }

    public func shutdown(): Unit {
        synchronized(gate) {
            while (invoking > 0) { gate.wait() }
            if (detached) { return }
            detached = true
        }
        /* A pre-commit detach frees the wrapper but leaves the fd with its
         * assembler. Only the native close path records a released descriptor. */
        let physicallyClosed = unsafe { ol_stream_released_fd(stream) } >= 0
        let status = unsafe { ol_stream_release(stream) }
        if (status != 0) { throw IllegalStateException("Stream endpoint still owns requests") }
        if (physicallyClosed) {
            if (let Some(receipt) <- (host as ProviderStreamRetirement)) { receipt.confirmStreamEndpointReleased() }
            if (let Some(witness) <- release) { witness.confirm() }
        }
    }
}

/*
 * The opted-in facet for one connected TCP binding. It adds no second data
 * path: each call is one control admission routed through the same native
 * worker, the same authority and the same retirement as data, and only the
 * private control request layout differs.
 */
class LinuxTcpStreamAdapter <: LinuxStreamAdapter & AttachedTcpStreamOptions {
    private let tcpStream: CPointer<Unit>
    private let tcpHost: ProviderHost

    init(engine: LinuxStreamEngine, stream: CPointer<Unit>, host: ProviderHost, release: Option<StreamRelease>) {
        super(engine, stream, host, release)
        this.tcpStream = stream
        this.tcpHost = host
    }

    public func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit {
        enter()
        try {
            let tag = match (option) {
                case NoDelay => StreamTcpTag.NoDelay
                case KeepAlive => StreamTcpTag.KeepAlive
                case ReceiveBuffer => StreamTcpTag.ReceiveBuffer
                case SendBuffer => StreamTcpTag.SendBuffer
            }
            engine.submitTcpOptions(tcpHost, admitted, tcpStream, [tag], [], true)
        } finally { leave() }
    }

    public func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit {
        enter()
        try {
            /* Encode before returning: the host owns the array only for this call. */
            let tags = Array<Int32>(settings.size, repeat: 0)
            let values = Array<Int64>(settings.size, repeat: 0)
            var index: Int64 = 0
            for (setting in settings) {
                let (tag, value) = match (setting) {
                    case NoDelay(on) => (StreamTcpTag.NoDelay, if (on) { 1 } else { 0 })
                    case KeepAlive(on) => (StreamTcpTag.KeepAlive, if (on) { 1 } else { 0 })
                    case ReceiveBuffer(bytes) => (StreamTcpTag.ReceiveBuffer, Int64(bytes))
                    case SendBuffer(bytes) => (StreamTcpTag.SendBuffer, Int64(bytes))
                }
                tags[index] = tag
                values[index] = value
                index++
            }
            engine.submitTcpOptions(tcpHost, admitted, tcpStream, tags, values, false)
        } finally { leave() }
    }
}
