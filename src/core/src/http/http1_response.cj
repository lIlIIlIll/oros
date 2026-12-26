package oros.http

import oros.io.{DirectReader, DirectResource, IOOptions}
import oros.time.Clock
import std.sync.Monitor

/* One H1 response can return only its own exclusive physical checkout. */
abstract class Http1PoolLease {
    let connection: HttpClientConnection

    init(connection: HttpClientConnection) { this.connection = connection }

    public func authorizeDelivery(options: IOOptions): Unit
    public func returnToPool(options: IOOptions): Bool
    public func leaveCheckout(): Unit
    public open func withResponseRelease<T>(body: () -> T): T { body() }
    public open func markDraining(): Unit { () }
    public open func revocationFence(): ?HttpConfigurationFence { None }

    func withRevocationWake<T>(options: IOOptions, body: (IOOptions) -> T): T {
        if (let Some(fence) <- revocationFence()) { return fence.withWake(options, body) }
        body(options)
    }
    /* Only an H1 checkout can transfer its physical connection out of the ledger. */
    public open func transferUpgraded(): ?Http1UpgradeTransfer { None<Http1UpgradeTransfer> }

    func returnAfterFailure(options: IOOptions): Unit {
        try { let _ = returnToPool(options) } catch (_: Exception) {} catch (_: Error) {}
    }
}

/*
 * One response whose body is still streaming.
 */
public class Http1Response <: DirectReader & DirectResource {
    public let head: Http1ResponseHead
    public let body: Http1BodyReader
    private let informational: ?Array<Http1ResponseHead>

    /** Ordered informational responses preceding the final head. */
    public prop interim: Array<Http1ResponseHead> {
        get() {
            if (let Some(prior) <- informational) { prior.clone() } else { Array<Http1ResponseHead>() }
        }
    }

    private let connection: HttpClientConnection
    private let keepAlive: Bool
    private let poolLease: ?Http1PoolLease
    /* D-037: set once, by the client, on the response the caller receives.
     * Nothing is settled until this response is released or abandoned. */
    private var requestLease: ?HttpRequestLease = None
    private var released = false

    init(head: Http1ResponseHead, interim: ?Array<Http1ResponseHead>, body: Http1BodyReader,
        connection: HttpClientConnection, keepAlive: Bool, poolLease: ?Http1PoolLease) {
        this.head = head
        informational = interim
        this.body = body
        this.connection = connection
        this.keepAlive = keepAlive
        this.poolLease = poolLease
    }

    private let gate = Monitor()
    private var releasing: ?Thread = None
    private var outcome = Http1Release.Discarded
    private var terminalFailure: ?() -> Unit = None
    private var releaseEpoch: Int64 = 0

    public prop clock: Clock { get() { body.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        body.read(destination, options: options)
    }
    public func isClosed(): Bool { synchronized(gate) { released && releasing.isNone() } }

    /* What a release would decide right now, without consuming anything. */
    public prop isReusable: Bool {
        get() { synchronized(gate) { !released && releasing.isNone() } && keepAlive && body.isReusable &&
            !connection.isUnusable && httpStopKind(IOOptions(), connection.clock) == 0 }
    }

    /* The redirect driver alone holds this unexposed response. The failure
     * that caused abandonment is authoritative over terminal cleanup. */
    func abandonRedirect(options: IOOptions): Unit {
        try { connection.abandon(options) } catch (_: Exception) {} catch (_: Error) {}
        if (let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
    }

    // Only the final, not-yet-published response inherits the request.
    func bindRequest(lease: HttpRequestLease): Unit { requestLease = Some(lease) }

    public func release(options!: IOOptions = IOOptions()): Http1Release {
        finish(options, false, false)
    }

    /* Codecs can own the message as a DirectResource, never the shared client. */
    public func close(options!: IOOptions = IOOptions()): Unit { let _ = finish(options, true, false) }
    public func abort(): Unit { let _ = finish(IOOptions(), true, true) }

    private func finish(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        if (let Some(lease) <- poolLease) {
            return lease.withResponseRelease({ => finishResponse(options, join, discard) })
        }
        finishResponse(options, join, discard)
    }

    private func finishResponse(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        connection.checkTerminalDomain(options)
        // An active reader must not join a concurrent closer waiting for that same read.
        body.checkReleaseAllowed()
        while (true) {
            let claimed = synchronized(gate) {
                if (let Some(owner) <- releasing) {
                    if (!join || owner.id == Thread.currentThread.id) {
                        throw IllegalStateException("HTTP/1 response release already in progress")
                    }
                    false
                } else if (released) {
                    if (!join) { throw IllegalStateException("HTTP/1 response was already released") }
                    if (let Some(raise) <- terminalFailure) { raise() }
                    return outcome
                } else {
                    releasing = Some(Thread.currentThread)
                    true
                }
            }
            if (claimed) { break }
            awaitRelease(options)
        }
        var bodyRetired = false
        var returned = false
        try {
            body.endLease()
            bodyRetired = true
            synchronized(gate) { released = true }
            try {
                let reusableNow = !discard && keepAlive && body.isReusable && !connection.isUnusable &&
                    httpStopKind(options, connection.clock) == 0
                if (!reusableNow && let Some(lease) <- poolLease) { lease.markDraining() }
                let revoked = poolLease.flatMap { lease => lease.revocationFence() }
                let kept = if (let Some(fence) <- revoked) {
                    fence.withWake(options, { active => connection.completeMessage(body.messageRemainder, reusableNow,
                        !discard && body.isComplete, active, revoked) })
                } else {
                    connection.completeMessage(body.messageRemainder, reusableNow, !discard && body.isComplete, options, None)
                }
                let reissued = if (let Some(lease) <- poolLease) { lease.returnToPool(options) } else { kept }
                returned = true
                synchronized(gate) {
                    outcome = if (kept && reissued) { Http1Release.Reusable } else { Http1Release.Discarded }
                    outcome
                }
            } catch (error: Exception) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            } catch (error: Error) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            }
        } finally {
            try {
                if (!returned && bodyRetired && let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
            } finally {
                try {
                    if (bodyRetired && let Some(lease) <- requestLease) {
                        requestLease = None
                        lease.finish(!discard && returned && body.isComplete)
                    }
                } finally { synchronized(gate) { releasing = None; signalReleaseLocked() } }
            }
        }
    }

    private func awaitRelease(options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { signalReleaseLocked() } }, { =>
            while (true) {
                let version = synchronized(gate) {
                    if (releasing.isNone()) { return }
                    releaseEpoch
                }
                options.checkActive(clock)
                synchronized(gate) { if (version == releaseEpoch) { gate.wait() } }
            }
        })
    }

    private func signalReleaseLocked(): Unit {
        releaseEpoch++
        gate.notifyAll()
    }
}
