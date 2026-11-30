/*
 * Stream assembly obligations that the host can decide without any native
 * backend.
 *
 * `SR-BIND`, `SR-OWNER` and `SR-SURFACE` are about declarations: which masks
 * are legal, which are refused before `attach`, and what a one-way profile
 * exposes. A fixture that never touches a socket proves all three, because a
 * legal declaration is refused *before* the adapter is reached and an illegal
 * one must not reach it either.
 */
package oros_consumer

import oros.io.*
import std.sync.Monitor
import oros.time.Clock

/* Counts what the host did to a binding, without owning any handle. */
class StreamProbeBinding <: ProviderBinding {
    private let gate = Monitor()
    private var attached: Int64 = 0
    private var shut: Int64 = 0
    private var closed: Int64 = 0

    public func attach(host: ProviderHost): AttachedProvider {
        synchronized(gate) { attached++ }
        StreamProbeAdapter(host, this)
    }

    func noteShutdown(): Unit { synchronized(gate) { shut++ } }

    func noteClose(): Unit { synchronized(gate) { closed++ } }

    prop attachCount: Int64 { get() { synchronized(gate) { attached } } }

    prop shutdownCount: Int64 { get() { synchronized(gate) { shut } } }

    prop closeCount: Int64 { get() { synchronized(gate) { closed } } }
}

class StreamProbeAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: StreamProbeBinding

    init(host: ProviderHost, owner: StreamProbeBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case ReadSeq(dst, capacity) => host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case WriteSeq(src) => host.publish(admitted.admission, Completion(0, transferred: src.size, value: src.size), true)
            case ShutdownWrite => host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case Close =>
                owner.noteClose()
                host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
            case _ => throw IllegalStateException("A stream received a non-stream operation")
        }
    }

    public func shutdown(): Unit { owner.noteShutdown() }
}

func streamCapabilities(operations: UInt64): CapabilitySet {
    CapabilitySet(operations, 8, 4096)
}

func expectIllegalArgument(body: () -> Unit, label: String): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("expected IllegalArgumentException: ${label}")
}

/*
 * SR-BIND: exact profile match, and nothing illegal ever reaches `attach`.
 */
func streamBinding(clock: Clock): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)

    /* Three legal profiles assemble once each. */
    let read = StreamProbeBinding()
    let readViews = engine.bindStream(read, streamCapabilities(CapabilitySet.StreamReadOperations))
    require(read.attachCount == 1, "SR-BIND: read profile did not attach once")

    let write = StreamProbeBinding()
    let writeViews = engine.bindStream(write, streamCapabilities(CapabilitySet.StreamWriteOperations))
    require(write.attachCount == 1, "SR-BIND: write profile did not attach once")

    let duplex = StreamProbeBinding()
    let duplexViews = engine.bindStream(duplex, streamCapabilities(CapabilitySet.StreamDuplexOperations))
    require(duplex.attachCount == 1, "SR-BIND: duplex profile did not attach once")

    /*
     * Illegal declarations: each must fail before `attach`, so the binding is
     * never touched and no control slot is consumed.
     */
    let rejects: Array<(String, CapabilitySet)> = [
        /* A file mask is not a stream mask. */
        ("file mask", streamCapabilities(CapabilitySet.FileOperations)),
        /* A stream with positioning is not one of the profiles. */
        ("extra seek bit", streamCapabilities(CapabilitySet.StreamReadOperations | 16)),
        /* A write end without half-close cannot release its direction. */
        ("write without half-close", streamCapabilities(4 | 256)),
        /* Close alone describes neither direction. */
        ("close only", streamCapabilities(256)),
        /* An unknown high bit is not ignored. */
        ("unknown bit", streamCapabilities(CapabilitySet.StreamReadOperations | (1 << 40))),
        /* Empty operations. */
        ("empty", streamCapabilities(0))
    ]
    for ((label, capabilities) in rejects) {
        let probe = StreamProbeBinding()
        expectIllegalArgument({ => engine.bindStream(probe, capabilities); () }, label)
        require(probe.attachCount == 0, "SR-BIND: ${label} reached attach")
        require(probe.shutdownCount == 0, "SR-BIND: ${label} needed cleanup, so it was past attach")
    }
    /* Capacity errors are argument errors too, not Busy. */
    let badCapacity = StreamProbeBinding()
    expectIllegalArgument({ => engine.bindStream(badCapacity, CapabilitySet(CapabilitySet.StreamReadOperations, 0, 0)); () },
        "zero payload capacity")
    require(badCapacity.attachCount == 0, "SR-BIND: zero capacity reached attach")

    /* After all refusals, a legal binding still succeeds. */
    let late = StreamProbeBinding()
    engine.bindStream(late, streamCapabilities(CapabilitySet.StreamReadOperations))
    require(late.attachCount == 1, "SR-BIND: refusals corrupted the engine")

    /*
     * SR-OWNER: one binding assembles one resource, across kinds as well. The
     * file entry point and the stream entry point share the guard.
     */
    let reused = try {
        engine.bindStream(read, streamCapabilities(CapabilitySet.StreamReadOperations))
        false
    } catch (_: IllegalStateException) { true }
    require(reused, "SR-OWNER: a reused binding was accepted")
    require(read.attachCount == 1, "SR-OWNER: a reused binding attached twice")

    /*
     * SR-SURFACE: the profile decides which directions exist, and neither
     * facade exposes positioning, sizing, at-access or flush.
     */
    require(readViews.async.reader.isSome(), "SR-SURFACE: a read end has no reader")
    require(readViews.async.writer.isNone(), "SR-SURFACE: a read end exposes a writer")
    require(writeViews.async.reader.isNone(), "SR-SURFACE: a write end exposes a reader")
    require(writeViews.async.writer.isSome(), "SR-SURFACE: a write end has no writer")
    require(duplexViews.async.reader.isSome() && duplexViews.async.writer.isSome(),
        "SR-SURFACE: a duplex stream lost a direction")
    require(readViews.direct.reader.isSome() && readViews.direct.writer.isNone(),
        "SR-SURFACE: the direct facade disagrees with the async one")

    engine.shutdown()
    println("[stream] bind profiles=3 refused=7 attach-on-refusal=0 one-binding-one-resource")
}

func runStreamMatrix(scenario: String, clock: Clock): Bool {
    match (scenario) {
        case "stream-bind" =>
            streamBinding(clock)
            true
        case _ => false
    }
}
