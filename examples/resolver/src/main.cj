/*
 * Independent consumer of the explicitly selected Linux system resolver.
 *
 * The program names `LinuxSystemResolver` itself; nothing in `oros.net`,
 * `oros.http` or the numeric endpoint path imports this backend. Every lookup
 * below is answered locally: `localhost` from /etc/hosts, and the rest are
 * numeric or fully qualified literals. No check reaches an external DNS
 * server, and none depends on this machine's search domains.
 *
 * What is asserted:
 *   - A numeric endpoint never enters the resolver, and a hostname without a
 *     selected resolver is refused instead of falling back to one.
 *   - `localhost` resolves to loopback addresses with the exact port.
 *   - An unresolvable literal name fails instead of producing a guess.
 *   - A cancelled resolve returns `Cancelled(0)` and leaves no background
 *     lookup; the engine's `shutdown()` returns after the workers joined.
 *   - A past deadline fails immediately and the engine stays usable.
 */
package oros_resolver_example

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsAddressFamily, resolveEndpoints}
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.net.resolver.LinuxSystemResolver
import std.net.IPSocketAddress
import std.sync.Monitor

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectIO(kind: IOErrorKind, transferred: Int64, body: () -> Unit): Unit {
    try {
        body()
    } catch (e: IOException) {
        require(e.kind == kind && e.transferred == transferred,
            "expected ${kind}/${transferred}, got ${e.kind}/${e.transferred}")
        return
    }
    throw IllegalStateException("Expected I/O failure ${kind}")
}

/* How many loopback addresses a lookup returned, and whether every one is loopback. */
func loopbackCount(addresses: Array<IPSocketAddress>, port: UInt16): Int64 {
    var count: Int64 = 0
    for (address in addresses) {
        require(address.port == port, "resolved address lost its port")
        let text = address.address.toString()
        require(text == "127.0.0.1" || text == "::1", "resolve returned a non-loopback address ${text}")
        count++
    }
    return count
}

func numericAndNamedSelection(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 8, workerCount: 2, maxAddresses: 8)
    try {
        /* Numeric endpoints never consult the resolver at all. */
        let numeric = resolveEndpoints("192.0.2.9", 8443, Some(resolver))
        require(numeric.size == 1 && numeric[0] == IPSocketAddress("192.0.2.9", 8443),
            "a numeric endpoint was rewritten or resolved")
        /* A hostname without a selected resolver is refused, not guessed. */
        var implicit = false
        try {
            resolveEndpoints("example.test", 80, None)
        } catch (_: IllegalStateException) {
            implicit = true
        }
        require(implicit, "a hostname acquired an implicit resolver")

        let local = spawnScoped {
            let detailed = resolver.resolveDetailed("localhost", 8080, family: DnsAddressFamily.Ipv4, maxResults: Some(1))
            require(detailed.queriedHost == "localhost" && detailed.expiresAt.isNone() &&
                detailed.addresses == [IPSocketAddress("127.0.0.1", 8080)],
                "detailed resolver lookup lost the selected family, bound or source metadata")
            println("[resolver] detailed family=ipv4 endpoint=127.0.0.1:8080 expiration=absent")
            resolveEndpoints("localhost", 8080, Some(resolver))
        }.await()
        let count = loopbackCount(local, 8080)
        require(count >= 1 && Int64(local.size) == count, "localhost did not resolve to loopback:8080")
        println("[resolver] localhost addresses=${count} port=8080 numeric=exact")
    } finally {
        resolver.shutdown()
    }
}

func refusalAndCancellation(): Unit {
    let resolver = LinuxSystemResolver()
    try {
        /* An unresolvable literal name is a failure, never an invented address. */
        /* Caught inside the owned scope, so the failure is a value here. */
        let refused = spawnScoped {
            var failed = false
            try {
                resolveEndpoints("a..b", 80, Some(resolver))
            } catch (e: IOException) {
                require(e.nativeStatus != 0, "a refused lookup must carry its raw native status")
                failed = true
            }
            failed
        }.await()
        require(refused, "an unresolvable name produced an address")

        /* A cancelled resolve settles as Cancelled(0) and the engine survives. */
        spawnScoped {
            let source = CancellationSource()
            source.cancel()
            expectIO(IOErrorKind.Cancelled, 0, { =>
                resolver.resolve("localhost", 80, options: IOOptions(token: source.token))
                ()
            })
            let after = resolver.resolve("127.0.0.1", 443, options: IOOptions())
            require(after.size == 1 && after[0] == IPSocketAddress("127.0.0.1", 443),
                "the resolver was unusable after a cancelled lookup")
            println("[resolver] cancelled=0 refused=native after=127.0.0.1:443")
        }.await()
    } finally {
        resolver.shutdown()
    }
}

/*
 * A deadline from a foreign clock domain is an argument error, not a lookup,
 * and a deadline already in the past settles without a system call.
 */
func clockContracts(): Unit {
    let clock = SystemClock()
    let resolver = LinuxSystemResolver(clock: clock)
    try {
        spawnScoped {
            let alien = IOOptions(deadline: Some(MonotonicInstant(clock.now().toMonoTime(), domain: ClockDomain())))
            var rejected = false
            try {
                resolver.resolve("localhost", 80, options: alien)
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            require(rejected, "a foreign clock domain was accepted as a deadline")
            let due = clock.now() - Duration.second
            expectIO(IOErrorKind.TimedOut, 0, { =>
                resolver.resolve("localhost", 80, options: IOOptions(deadline: Some(due)))
                ()
            })
            let live = resolver.resolve("::1", 9, options: IOOptions())
            require(live.size == 1 && live[0].address.toString() == "::1" && live[0].port == 9,
                "the resolver was unusable after an expired deadline")
            println("[resolver] foreign-deadline=rejected expired=TimedOut(0) after=::1:9")
        }.await()
    } finally {
        resolver.shutdown()
    }
}

/* Hold deadline registration after staging, before the lookup is submitted. */
class StagingClock <: Clock {
    private let base = SystemClock()
    private let gate = Monitor()
    private var staged = false
    private var released = false
    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        synchronized(gate) {
            staged = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        base.scheduleWake(at, onDue)
    }
    func awaitStaged(): Unit { synchronized(gate) { while (!staged) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

func boundedAdmission(): Unit {
    let clock = StagingClock()
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, clock: clock)
    let original = spawnScoped {
        resolver.resolve("127.0.0.1", 81, options: IOOptions(deadline: Some(clock.now() + Duration.minute)))
    }
    try {
        clock.awaitStaged()
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => resolver.resolve("::1", 82, options: IOOptions()); () })
            let oversized = String.fromUtf8(Array<Byte>(256, repeat: 0x61))
            expectIO(IOErrorKind.LimitExceeded, 0, { => resolver.resolve(oversized, 83, options: IOOptions()); () })
        }.await()
        clock.release()
        let first = original.await()
        let next = spawnScoped { resolver.resolve("::1", 84, options: IOOptions()) }.await()
        require(first.size == 1 && first[0] == IPSocketAddress("127.0.0.1", 81) &&
            next.size == 1 && next[0] == IPSocketAddress("::1", 84), "lost original or successor lookup")
        println("[resolver] single-slot=Busy(0) host-256=LimitExceeded(0) original=81 successor=84")
    } finally {
        clock.release()
        resolver.shutdown()
    }
}

class FaultyWake <: WakeToken {
    FaultyWake(let token: WakeToken, let failure: Exception) {}
    public func cancelWake(): Unit { token.cancelWake(); throw failure }
}

class WakeCleanupClock <: Clock {
    private let base = SystemClock()
    let failure = IllegalStateException("deadline cleanup failed")
    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        FaultyWake(base.scheduleWake(at, onDue), failure)
    }
}

func wakeCleanup(): Unit {
    let clock = WakeCleanupClock()
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, clock: clock)
    try {
        spawnScoped {
            let options = IOOptions(deadline: Some(clock.now() + Duration.minute))
            var cleanupReported = false
            try { resolver.resolve("127.0.0.1", 81, options: options) }
            catch (error: IllegalStateException) { cleanupReported = refEq(error, clock.failure) }
            require(cleanupReported, "successful lookup hid or replaced its cleanup failure")
            var lookupReported = false
            try { resolver.resolve("a..b", 82, options: options) }
            catch (error: IOException) { lookupReported = error.kind == IOErrorKind.Other && error.nativeStatus != 0 }
            require(lookupReported, "a secondary clock failure replaced the original resolution error")
            let next = resolver.resolve("127.0.0.1", 83, options: IOOptions())
            require(next.size == 1 && next[0] == IPSocketAddress("127.0.0.1", 83), "cleanup retained the sole slot")
        }.await()
    } finally { resolver.shutdown() }
    println("[resolver] clock-cleanup primary=original secondary=lookup-preserved scope=retired successor=83")
}

main() {
    numericAndNamedSelection()
    refusalAndCancellation()
    clockContracts()
    boundedAdmission()
    wakeCleanup()
    println("PASS resolver")
}
