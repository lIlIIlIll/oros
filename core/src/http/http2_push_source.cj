/* The caller-driven Push source follows Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_push.cj (Apache-2.0), using Oros's existing stream and stop owners. */
package oros.http

import oros.http.h2.{Http2StreamId, encodeHttp2Ping}
import oros.io.{DirectReader, DirectResource, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

/** Client opt-in. Validate same-origin GET promises before invoking this policy
 * on the task receiving the offer. The policy runs outside protocol locks. */
public struct Http2PushReception {
    public let allow: (Http2RequestHead, IOOptions) -> Bool
    public let maxPendingPerRequest: UInt32
    public let responseHeadTimeout: Duration

    public init(allow: (Http2RequestHead, IOOptions) -> Bool, maxPendingPerRequest!: UInt32 = 8u32,
        responseHeadTimeout!: Duration = 30 * Duration.second) {
        if (maxPendingPerRequest == 0u32 || responseHeadTimeout <= Duration.Zero) {
            throw IllegalArgumentException("HTTP/2 Push requires positive pending and header wait limits")
        }
        this.allow = allow
        this.maxPendingPerRequest = maxPendingPerRequest
        this.responseHeadTimeout = responseHeadTimeout
    }
}

/** One claimed pushed response. Reads retain the original parent request's
 * absolute deadline and cancellation, even after the parent completes. */
public class Http2ReceivedPush <: DirectResource & DirectReader {
    public let request: Http2RequestHead
    let stream: Http2Stream
    private let budget: IOOptions

    init(request: Http2RequestHead, stream: Http2Stream, budget: IOOptions) {
        this.request = request
        this.stream = stream
        this.budget = budget
    }

    public prop id: Http2StreamId { get() { stream.id } }
    public prop clock: Clock { get() { stream.clock } }
    public prop trailers: ?Http2HeaderList { get() { stream.trailers } }
    public prop response: Http2ResponseHead { get() { stream.response.getOrThrow() } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.withAdditionalBudget(budget, clock, { effective => stream.reader().read(destination, options: effective) })
    }
    public func close(options!: IOOptions = IOOptions()): Unit { stream.close(options: options) }
    public func abort(): Unit { stream.abort() }
    public func isClosed(): Bool { stream.isClosed() }
}

/** The caller owns a request's unclaimed Push mailbox. End of the original
 * response seals admission, not delivery; close rejects only unclaimed offers. */
public class Http2PushSource <: DirectResource {
    private let connection: Http2Connection
    private let gate: Monitor
    let parentId: Http2StreamId
    let origin: HttpOrigin
    let budget: IOOptions
    private let config: Http2PushReception
    // Owned by the connection gate, including while the consumer waits for HEADERS.
    let pending = ArrayList<Http2ReceivedPush>()
    var active = false
    var closed = false
    var admitted: UInt32 = 0u32

    init(connection: Http2Connection, gate: Monitor, parentId: Http2StreamId, origin: HttpOrigin, budget: IOOptions,
        config: Http2PushReception) {
        this.connection = connection
        this.gate = gate
        this.parentId = parentId
        this.origin = origin
        this.budget = budget
        this.config = config
    }

    public prop clock: Clock { get() { connection.clock } }

    /** At most one receiver. Invalid or declined offers do not affect the
     * original response. Returns None after all offers retire and no more can arrive. */
    public func receive(options!: IOOptions = IOOptions()): ?Http2ReceivedPush {
        synchronized(gate) {
            options.checkActive(clock)
            if (closed || active) { throw IllegalStateException("HTTP/2 Push source unavailable") }
            active = true
        }
        try {
            while (let Some(selected) <- waitForOffer(options)) {
                let accepted = try {
                    options.withAdditionalBudget(budget, clock, { effective =>
                        effective.checkActive(clock)
                        config.allow(selected.request, effective)
                    })
                }
                    catch (failure: Exception) { discardPreservingFailure(selected); throw failure }
                    catch (failure: Error) { discardPreservingFailure(selected); throw failure }
                if (!accepted) { discard(selected, options); continue }
                if (awaitPushHead(selected, options) && claim(selected, options)) {
                    return Some(selected)
                }
            }
            None<Http2ReceivedPush>
        } finally { synchronized(gate) { active = false } }
    }

    private func awaitPushHead(selected: Http2ReceivedPush, options: IOOptions): Bool {
        try {
            let headers = options.withTimeout(config.responseHeadTimeout, clock)
            headers.withAdditionalBudget(budget, clock, { effective =>
                let _ = selected.stream.awaitResponse(options: effective)
            })
            true
        } catch (failure: IOException) {
            if (synchronized(gate) { !closed && !pending.any({ offer => refEq(selected, offer) }) }) { return false }
            discardPreservingFailure(selected)
            throw failure
        }
    }

    private func discardPreservingFailure(selected: Http2ReceivedPush): Unit {
        try { discard(selected, IOOptions()) }
        catch (_: Exception) {} catch (_: Error) {}
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        let retiring = synchronized(gate) {
            if (closed) { return }
            let entries = pending.toArray()
            closed = true
            pending.clear()
            gate.notifyAll()
            entries
        }
        var first: ?() -> Nothing = None
        for (offer in retiring) {
            let fault = captureHttpRetirementFailure({ => offer.close(options: options) })
            if (first.isNone()) { first = fault }
        }
        if (let Some(raise) <- first) { raise() }
    }
    public func abort(): Unit { close() }
    public func isClosed(): Bool { synchronized(gate) { closed } }

    private func waitForOffer(options: IOOptions): ?Http2ReceivedPush {
        options.withAdditionalBudget(budget, clock, { effective =>
            effective.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    while (true) {
                        effective.checkActive(clock)
                        if (closed) { throw IllegalStateException("HTTP/2 Push source is closed") }
                        if (!pending.isEmpty()) { return Some(pending[0]) }
                        if (connection.incomingPushesEnded(parentId)) { return None<Http2ReceivedPush> }
                        gate.wait()
                    }
                    None<Http2ReceivedPush>
                }
            })
        })
    }

    private func claim(selected: Http2ReceivedPush, options: IOOptions): Bool {
        try {
            synchronized(gate) {
                options.checkActive(clock)
                budget.checkActive(clock)
                if (closed) { throw IllegalStateException("HTTP/2 Push source closed before transfer") }
                forget(selected)
            }
        } catch (failure: Exception) { discardPreservingFailure(selected); throw failure }
          catch (failure: Error) { discardPreservingFailure(selected); throw failure }
    }

    private func discard(selected: Http2ReceivedPush, options: IOOptions): Unit {
        if (synchronized(gate) { forget(selected) }) { selected.close(options: options) }
    }

    func hasCapacity(perRequest: UInt32): Bool {
        !closed && admitted < perRequest && pending.size < Int64(config.maxPendingPerRequest)
    }

    func forget(selected: Http2ReceivedPush): Bool {
        for (index in 0..pending.size) {
            if (refEq(pending[index], selected)) { let _ = pending.remove(at: index); return true }
        }
        false
    }
}

// The connection gate owns admissions. Detached or claimed bodies still own
// their slots: flushing a wire END is not permission to discard their bytes.
class Http2PeerPushes {
    let config: Http2PushReception
    private let pushes = ArrayList<(Http2PushSource, Http2ReceivedPush)>()
    let retiredParents = Http2PushParentFence()

    init(config: Http2PushReception) { this.config = config }

    func hasCapacity(maximum: UInt32): Bool {
        var index = pushes.size
        while (index > 0) {
            index--
            let (_, selected) = pushes[index]
            if (selected.isClosed()) { let _ = pushes.remove(at: index) }
        }
        pushes.size < Int64(maximum)
    }

    func stage(source: Http2PushSource, selected: Http2ReceivedPush): Unit {
        pushes.add((source, selected))
        try { source.pending.add(selected) }
        catch (failure: Error) { let _ = pushes.remove(at: pushes.size - 1); throw failure }
        source.admitted++
    }

    func reset(id: Http2StreamId): Unit {
        for (index in 0..pushes.size) {
            let (source, selected) = pushes[index]
            if (selected.id.value != id.value) { continue }
            if (source.forget(selected)) { let _ = pushes.remove(at: index) }
            return
        }
    }

    func hasOutstanding(): Bool {
        for ((_, selected) in pushes) {
            if (!selected.isClosed()) { return true }
        }
        false
    }
}

func http2ParentPushOrigin(request: Http2OutgoingRequest): ?HttpOrigin {
    var scheme = ""
    var authority = ""
    for (item in request.fields) {
        if (item.field.name == ":scheme") { scheme = item.field.value }
        else if (item.field.name == ":authority") { authority = item.field.value }
    }
    if (authority.isEmpty()) { return None<HttpOrigin> }
    try { Some(HttpOrigin.parse("${scheme}://${authority}/")) }
    catch (_: IllegalArgumentException) { None<HttpOrigin> }
}

func isAllowedPushOrigin(parent: HttpOrigin, request: Http2RequestHead): Bool {
    if (request.method != "GET") { return false }
    try { HttpOrigin.parse("${request.scheme}://${request.authority}${request.path}").sameOrigin(parent) }
    catch (_: IllegalArgumentException) { false }
}

// A matching PING ACK fences previous resets without keeping unbounded
// history or treating skipped local IDs as streams that were on the wire.
class Http2PushParentFence {
    private var pending = ArrayList<UInt32>()
    private var awaiting = ArrayList<UInt32>()
    private var fence: ?(Array<Byte>, Http2WriteTicket) = None
    private var generation: UInt64 = 0u64

    func contains(id: UInt32): Bool { pending.contains(id) || awaiting.contains(id) }
    func count(): Int64 { pending.size + awaiting.size }

    func retire(id: Http2StreamId, writer: Http2WriteScheduler): Unit {
        pending.add(id.value)
        flush(writer)
    }

    func acknowledge(bytes: Array<Byte>, writer: Http2WriteScheduler): Bool {
        if (let Some((expected, ticket)) <- fence && bytes == expected) {
            match (ticket.state) {
                case Http2WriteState.Writing | Http2WriteState.Written =>
                    awaiting.clear()
                    fence = None
                    flush(writer)
                    return true
                case _ => ()
            }
        }
        false
    }

    private func flush(writer: Http2WriteScheduler): Unit {
        if (pending.isEmpty() || fence.isSome()) { return }
        generation++
        let token = generation | 0x8000000000000000u64
        let bytes = Array<Byte>(8, { index => UInt8((token >> (56 - 8 * index)) & 0xffu64) })
        let write = writer.enqueuePushFence(encodeHttp2Ping(bytes))
        fence = Some((bytes, write))
        let spare = awaiting
        awaiting = pending
        pending = spare
    }
}
