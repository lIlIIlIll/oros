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
import std.collection.{ArrayList, HashMap}
import std.sync.Monitor

foreign {
    func ol_stream_engine_new(): CPointer<Unit>
    func ol_stream_from_fd(engine: CPointer<Unit>, fd: Int32): CPointer<Unit>
    func ol_stream_release(stream: CPointer<Unit>): Int32
    func ol_stream_engine_joined(engine: CPointer<Unit>): Int32
    func ol_stream_engine_stop(engine: CPointer<Unit>): Int32
    func ol_stream_engine_release(engine: CPointer<Unit>): Int32
    func ol_stream_engine_ready_to_release(engine: CPointer<Unit>): Int32
    func ol_stream_exit_stage(engine: CPointer<Unit>): Int32
    func ol_stream_quiescent(engine: CPointer<Unit>): Int32
    func ol_stream_engine_free(engine: CPointer<Unit>): Int32
    func ol_stream_request_new(stream: CPointer<Unit>, op: Int32, size: Int64, key: Int64): CPointer<Unit>
    func ol_stream_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_stream_request_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_stream_request_decide(request: CPointer<Unit>, status: Int32, count: Int64): Int32
    func ol_stream_request_status(request: CPointer<Unit>): Int32
    func ol_stream_request_key(request: CPointer<Unit>): Int64
    func ol_stream_request_first_native(request: CPointer<Unit>): Int32
    func ol_stream_request_later_count(request: CPointer<Unit>): Int32
    func ol_stream_request_later(request: CPointer<Unit>, index: Int32, native: CPointer<Int32>,
        bytes: CPointer<Int64>): Int32
    func ol_stream_request_count(request: CPointer<Unit>): Int64
    func ol_stream_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_stream_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_stream_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Unit
    func ol_stream_request_free(request: CPointer<Unit>): Unit
    func ol_stream_wait(engine: CPointer<Unit>, timeoutMs: Int32): Int32
}

/* Native opcodes, mirroring ol_stream.h. */
class StreamOp {
    static let Read: Int32 = 1
    static let Write: Int32 = 2
    static let ShutdownWrite: Int32 = 3
    static let Close: Int32 = 4
}

/* One admitted stream request, from submission until its record is consumed. */
class StreamJob {
    let host: ProviderHost
    let admission: Admission
    let request: CPointer<Unit>
    let key: Int64
    let probe: Option<LinuxProbe>
    let opcode: Int32
    let size: Int64
    let destination: Option<Array<Byte>>
    var stopContext: Option<StopContext> = None
    var stopToken: Option<RegistrationToken> = None
    /* Set once the host accepted the authority; only then may it be returned. */
    var delegated = false

    init(host: ProviderHost, admission: Admission, request: CPointer<Unit>, key: Int64, opcode: Int32,
        size: Int64, destination: Option<Array<Byte>>, probe: Option<LinuxProbe>) {
        this.host = host
        this.admission = admission
        this.request = request
        this.key = key
        this.opcode = opcode
        this.size = size
        this.destination = destination
        this.probe = probe
    }

    /*
     * One record, one publish. In production the calls are adjacent: `publish`
     * seals a delegated result, and `authorityRetired` commits it publicly.
     * The dedicated Linux probe may pause between them to inspect that window.
     */
    func publish(completion: Completion, releaseAuthority!: Bool): Unit {
        if (let Some(context) <- stopContext) {
            if (let Some(token) <- stopToken) {
                stopToken = None
                context.unregister(token)
            }
        }
        unsafe { ol_stream_request_free(request) }
        host.publish(admission, completion, true)
        if (releaseAuthority) {
            if (let Some(p) <- probe) {
                if (opcode == StreamOp.Read || opcode == StreamOp.Write) {
                    p.recordStreamEvent(key, "sealed", completion.transferred, 0)
                    p.pause(LinuxProbe.StreamAfterPublish)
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

    public func install(initialStop: Int32): Unit {
        /* The admission-time stop is latched before submission, not on install. */
        if (initialStop != 0) { unsafe { ol_stream_request_stop(request, initialStop); () } }
    }

    public func offerStop(kind: Int32): Bool { unsafe { ol_stream_request_stop(request, kind) != 0 } }
}

/* One endpoint plus its binding, as the provider lane sees it. */
public class LinuxStreamEngine {
    private let gate = Monitor()
    private let pending = HashMap<Int64, StreamJob>()
    private var sequence: Int64 = 0
    private let native: CPointer<Unit>
    private let host: ProviderEngine
    private let probe: Option<LinuxProbe>
    private var end: Option<Future<Unit>> = None
    private var stopping = false
    private var stopped = false
    private var joined = false

    public init(limits!: EngineLimits = EngineLimits(65536, 8, 4), clock!: Clock = SystemClock()) {
        this.probe = None
        this.host = ProviderEngine(limits, clock)
        let engine = unsafe { ol_stream_engine_new() }
        if (unsafe { engine.isNull() }) { throw IllegalStateException("Could not start native stream engine") }
        this.native = engine
        this.end = Some(spawn { dispatchLoop() })
    }

    /*
     * Assembles onto a host the caller owns, so a file driver and a stream
     * driver can share one credit pool and one binding count (R2). This driver
     * still owns its native poll thread; nothing else is shared.
     */
    init(host: ProviderEngine, probe: Option<LinuxProbe>) {
        this.host = host
        this.probe = probe
        let engine = unsafe { ol_stream_engine_new() }
        if (unsafe { engine.isNull() }) { throw IllegalStateException("Could not start native stream engine") }
        this.native = engine
        this.end = Some(spawn { dispatchLoop() })
    }

    /*
     * Adopts a connected, non-blocking descriptor. Failures here release
     * nothing: the endpoint still belongs to the caller until it is adopted.
     */
    public func adopt(fd: Int32, capabilities: CapabilitySet): StreamViews {
        let stream = unsafe { ol_stream_from_fd(native, fd) }
        if (unsafe { stream.isNull() }) { throw IllegalStateException("Could not adopt the stream descriptor") }
        let binding = LinuxStreamBinding(this, stream, capabilities)
        /* The host validates the mask; a refusal leaves the endpoint adopted. */
        return host.bindStream(binding, capabilities)
    }


    private func newSequence(): Int64 {
        synchronized(gate) {
            if (sequence == Int64.Max) { throw IllegalStateException("Stream sequence exhausted") }
            sequence++
            sequence
        }
    }

    private func dispatchLoop(): Unit {
        while (true) {
            let ready = unsafe { ol_stream_wait(native, 100) }
            if (ready < 0) { break }
            while (true) {
                let record = unsafe { ol_stream_take(native) }
                if (unsafe { record.isNull() }) { break }
                settle(record)
            }
            if (synchronized(gate) { stopping && pending.size == 0 }) { break }
        }
        synchronized(gate) { joined = true; gate.notifyAll() }
    }

    /*
     * The record is the identity. A record whose key is not live, or whose
     * pointer is not the one registered for that key, is acknowledged and
     * dropped without reading its count or touching a destination.
     */
    private func settle(record: CPointer<Unit>): Unit {
        let key = unsafe { ol_stream_request_key(record) }
        var job: Option<StreamJob> = None
        var mismatched = false
        synchronized(gate) {
            if (let Some(found) <- pending.get(key)) {
                if (unsafe { ol_pointer_equal(record, found.request) } == 1) {
                    pending.remove(key)
                    job = Some(found)
                } else {
                    /*
                     * A record whose pointer is not the one registered for this
                     * key belongs to no live admission. Leave the live entry in
                     * place: removing it here would strand its request, whose own
                     * record may still arrive.
                     */
                    mismatched = true
                }
            }
        }
        if (mismatched) {
            /* Retire only the intruder; the live request keeps its slot. */
            unsafe { ol_stream_ack(native, record) }
            unsafe { ol_stream_request_free(record) }
            return
        }
        if (let Some(found) <- job) {
            consume(found, record)
        } else {
            /* Unknown identity: retire the record without reading it. */
            unsafe { ol_stream_ack(native, record) }
            unsafe { ol_stream_request_free(record) }
        }
    }

    private func consume(job: StreamJob, record: CPointer<Unit>): Unit {
        let status = unsafe { ol_stream_request_status(record) }
        let count = unsafe { ol_stream_request_count(record) }
        if (count < 0 || count > job.size) { throw IllegalStateException("Invalid stream completion count") }
        /*
         * Read this generation's sealed causes before the ack retires the
         * request, then validate them: child progress must be non-negative and
         * must not exceed the top-level amount, and a successful record may not
         * carry any (§5.1).
         */
        let laterCount = unsafe { ol_stream_request_later_count(record) }
        if (laterCount < 0 || laterCount > 2) {
            throw IllegalStateException("Invalid later-cause count")
        }
        if (status == 0 && laterCount != 0) {
            throw IllegalStateException("A successful stream record carried causes")
        }
        let nativeOut = Array<Int32>(1, repeat: 0)
        let bytesOut = Array<Int64>(1, repeat: 0)
        let childNative = ArrayList<Int32>()
        let childBytes = ArrayList<Int64>()
        var index: Int32 = 0
        while (index < laterCount) {
            let ok = unsafe {
                let nativeHandle = acquireArrayRawData(nativeOut)
                let bytesHandle = acquireArrayRawData(bytesOut)
                let status = ol_stream_request_later(record, index,
                    CPointer<Int32>(nativeHandle.pointer), CPointer<Int64>(bytesHandle.pointer))
                releaseArrayRawData(nativeHandle)
                releaseArrayRawData(bytesHandle)
                status
            }
            if (ok != 0) { throw IllegalStateException("Later cause is out of range") }
            if (bytesOut[0] < 0 || bytesOut[0] > count) {
                throw IllegalStateException("Later cause progress is out of range")
            }
            childNative.add(nativeOut[0])
            childBytes.add(bytesOut[0])
            index++
        }
        if (job.opcode == StreamOp.Read || job.opcode == StreamOp.Write) {
            if (let Some(p) <- probe) { p.recordStreamEvent(job.key, "record", count, 0) }
        }
        let firstNative = unsafe { ol_stream_request_first_native(record) }
        unsafe { ol_stream_ack(native, record) }
        if (job.opcode == StreamOp.Read || job.opcode == StreamOp.Write) {
            if (let Some(p) <- probe) { p.recordStreamEvent(job.key, "ack", count, 0) }
        }
        if (let Some(destination) <- job.destination) {
            if (let Some(p) <- probe) {
                var iterations: Int64 = 0
                unsafe {
                    let source = ol_stream_request_buffer(record)
                    for (i in 0..count) {
                        destination[i] = source.read(i)
                        iterations++
                    }
                }
                p.recordStreamEvent(job.key, "read-copy", count, iterations)
            } else {
                unsafe {
                    let source = ol_stream_request_buffer(record)
                    for (i in 0..count) { destination[i] = source.read(i) }
                }
            }
        }
        let completion = if (laterCount == 0) {
            Completion(status, transferred: count, value: count)
        } else if (laterCount == 1) {
            Completion.forIOFailure(status, count, nativeStatus: firstNative,
                later1: Option<(Int32, Int32, Int64)>.Some((IOErrorKind.Other, childNative[0], childBytes[0])))
        } else {
            Completion.forIOFailure(status, count, nativeStatus: firstNative,
                later1: Option<(Int32, Int32, Int64)>.Some((IOErrorKind.Other, childNative[0], childBytes[0])),
                later2: Option<(Int32, Int32, Int64)>.Some((IOErrorKind.Other, childNative[1], childBytes[1])))
        }
        job.publish(completion, releaseAuthority: job.delegated)
    }

    func submit(host: ProviderHost, admitted: AdmittedRequest, stream: CPointer<Unit>): Unit {
        let (opcode, size) = match (admitted.request) {
            case ReadSeq(destination, capacity) => (StreamOp.Read, capacity)
            case WriteSeq(source) => (StreamOp.Write, source.size)
            case ShutdownWrite => (StreamOp.ShutdownWrite, 0)
            case Close => (StreamOp.Close, 0)
            /* The host routes only stream operations to a stream binding. */
            case _ => throw IllegalStateException("A stream binding received a non-stream operation")
        }
        let key = newSequence()
        let request = unsafe { ol_stream_request_new(stream, opcode, size, key) }
        if (unsafe { request.isNull() }) {
            let candidate = Completion(0, raised: Some(IllegalStateException("Native stream request allocation failed")))
            let result = if (opcode == StreamOp.Close) { candidate } else {
                host.decideBeforeDelegation(admitted.admission, candidate)
            }
            host.publish(admitted.admission, result, true)
            return
        }
        let destination = match (admitted.request) {
            case ReadSeq(destination, _) => Some(destination)
            case _ => Option<Array<Byte>>.None
        }
        let job = StreamJob(host, admitted.admission, request, key, opcode, size, destination, probe)
        if (let Some(source) <- match (admitted.request) {
            case WriteSeq(bytes) => Some(bytes)
            case _ => Option<ByteView>.None
        }) {
            if (let Some(p) <- probe) {
                var iterations: Int64 = 0
                unsafe {
                    let buffer = ol_stream_request_buffer(request)
                    for (i in 0..source.size) {
                        buffer.write(i, source[i])
                        iterations++
                    }
                }
                p.recordStreamEvent(key, "write-copy", source.size, iterations)
            } else {
                unsafe {
                    let buffer = ol_stream_request_buffer(request)
                    for (i in 0..source.size) { buffer.write(i, source[i]) }
                }
            }
        }
        synchronized(gate) { pending[key] = job }
        /* The stop subscription is installed before the request can be decided. */
        if (opcode != StreamOp.Close) {
            let context = admitted.context.stop
            job.stopContext = Some(context)
            job.stopToken = Some(context.register({ =>
                unsafe { ol_stream_request_stop(request, IOErrorKind.Cancelled); () }
            }))
            host.delegate(admitted.admission, StreamAuthority(request))
            job.delegated = true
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
            let delegated = job.delegated
            if (!delegated) {
                /* Not delegated yet: the host still owns the verdict. */
                let result = host.decideBeforeDelegation(admitted.admission, Completion(refusal))
                unsafe { ol_stream_request_free(request) }
                host.publish(admitted.admission, result, true)
            } else {
                /*
                 * Already delegated: the authority must yield the one result.
                 * Asking the host to decide here would be rejected (`delegated`
                 * is true), leaving the request unsettled and its slot held.
                 * Deciding on the authority and settling through the normal
                 * publish path keeps one result per request.
                 */
                if (unsafe { ol_stream_request_decide(request, refusal, 0) } != 0) {
                    throw IllegalStateException("Delegated stream request was already decided")
                }
                host.publish(admitted.admission, Completion(refusal), true)
                host.authorityRetired(admitted.admission)
                /*
                 * The authority decided the request, so no completion record
                 * will ever carry it: this is the only owner left, and without
                 * this free the request and its endpoint reference leak.
                 */
                unsafe { ol_stream_request_free(request) }
            }
        }
    }

    /* Negative errno from a rejected submission, as an Oros kind. */
    private func nmStatus(errno: Int32): Int32 {
        if (errno == -EBUSY) { IOErrorKind.Busy }
        else if (errno == -ECANCELED) { IOErrorKind.Cancelled }
        else { IOErrorKind.Other }
    }

    static let EBUSY: Int32 = 16
    static let ECANCELED: Int32 = 125

    /*
     * Stops this driver's own side only. The host is shut down by whoever owns
     * it: this driver for a standalone engine, the combined entry when both
     * drivers share one.
     */

    public func shutdown(owner!: Bool = true): Unit {
        synchronized(gate) {
            if (stopping) {
                while (!stopped) { gate.wait() }
                return
            }
            stopping = true
            gate.notifyAll()
        }
        if (owner) { host.shutdown() }
        while (!synchronized(gate) { joined }) { sleep(Duration.millisecond) }
        /*
         * Stop and release are separate so the exit stage stays observable: the
         * stage is only meaningful while the engine object still exists.
         */
        if (unsafe { ol_stream_engine_stop(native) } != 0) {
            throw IllegalStateException("Native stream engine could not stop")
        }
        /*
         * Release requires the explicit destroyable confirmation; freeing on a
         * merely joined engine would skip the evidence the contract asks for.
         */
        if (unsafe { ol_stream_engine_ready_to_release(native) } != 1) {
            throw IllegalStateException("Native stream engine is not destroyable")
        }
        let freed = unsafe { ol_stream_engine_release(native) }
        if (freed != 0) { throw IllegalStateException("Native stream engine still owns requests") }
        synchronized(gate) { stopped = true; gate.notifyAll() }
    }
}

class LinuxStreamBinding <: ProviderBinding {
    private let engine: LinuxStreamEngine
    private let stream: CPointer<Unit>
    private let capabilities: CapabilitySet
    private var attached = false

    init(engine: LinuxStreamEngine, stream: CPointer<Unit>, capabilities: CapabilitySet) {
        this.engine = engine
        this.stream = stream
        this.capabilities = capabilities
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (attached) { throw IllegalStateException("Stream binding already used") }
        attached = true
        LinuxStreamAdapter(engine, stream, host)
    }
}

class LinuxStreamAdapter <: AttachedProvider {
    private let engine: LinuxStreamEngine
    private let stream: CPointer<Unit>
    private let host: ProviderHost
    private let gate = Monitor()
    private var invoking = 0
    private var detached = false

    init(engine: LinuxStreamEngine, stream: CPointer<Unit>, host: ProviderHost) {
        this.engine = engine
        this.stream = stream
        this.host = host
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        synchronized(gate) {
            if (detached) { throw IllegalStateException("Stream binding retired") }
            invoking++
        }
        try { engine.submit(host, admitted, stream) }
        finally { synchronized(gate) { invoking--; gate.notifyAll() } }
    }

    public func shutdown(): Unit {
        synchronized(gate) {
            while (invoking > 0) { gate.wait() }
            if (detached) { return }
            detached = true
        }
        /* Release the endpoint; the native side reports EBUSY while requests live. */
        let status = unsafe { ol_stream_release(stream) }
        if (status != 0) { throw IllegalStateException("Stream endpoint still owns requests") }
    }
}
