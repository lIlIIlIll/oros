package oros.http

import oros.concurrent.{CancellationToken, TaskScope}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant}
import std.sync.AtomicBool

// Only the scheduled wake publishes expiry here. The locked HPACK commit
// reads that fact; observation after commit uses the same absolute deadline.
class Http2WriteCutoff {
    let deadline: MonotonicInstant
    private let options: IOOptions
    private let cancellation: Http2HeadCancellation
    private let expired = AtomicBool(false)

    init(options: IOOptions, caller!: CancellationToken = CancellationToken.none,
        authority!: ?HttpConfigurationFence = None) {
        this.options = options
        cancellation = Http2HeadCancellation(options.token, caller, authority: authority)
        deadline = options.deadline.getOrThrow()
    }

    // Sample after staging the frames and before taking the writer lock.
    // Clock expiry need not wait for its notification to become runnable.
    func sample(clock: Clock): Unit { options.checkActive(clock) }

    func expire(): Unit { expired.store(true) }

    func checkActive(): Unit {
        cancellation.check()
        if (expired.load()) { throw IOException(IOErrorKind.TimedOut, 0) }
    }
}

// No provider, clock, or user callback is invoked at wire commitment. The
// configuration authority is the original pool/DNS/TLS stop set, so the
// commit reads those facts directly instead of the joined wake token.
struct Http2HeadCancellation {
    let token: CancellationToken
    let caller: CancellationToken
    let authority: ?HttpConfigurationFence

    init(token: CancellationToken, caller: CancellationToken, authority!: ?HttpConfigurationFence = None) {
        this.token = token
        this.caller = caller
        this.authority = authority
    }

    func check(): Unit {
        if (token.isCancellationRequested || caller.isCancellationRequested) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (let Some(fence) <- authority) { fence.requireOpen() }
        if (let Some(scope) <- TaskScope.current() && scope.isCancellationRequested) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
    }
}
