package overlap

import oros.concurrent.spawnScoped
import oros.io.{IOException, IOErrorKind, IOOptions}
import oros.net.resolveEndpoints
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.net.resolver.{LinuxSystemResolver, refuseResolverDecisionForQualification}
import std.net.IPSocketAddress
import std.sync.Monitor

foreign {
    func probe_released(): Int32
    func ol_resolver_test_lookup_calls(): Int64
    func ol_resolver_test_completed_destroys(): Int64
    func ol_resolver_test_break_next_hint(): Unit
}
func check(ok: Bool, message: String): Unit { if (!ok) { throw IllegalStateException(message) } }
class HeldClock <: Clock {
    let base = SystemClock()
    let gate = Monitor()
    var staged = false
    var localRelease = false
    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, f: () -> Unit): WakeToken {
        synchronized(gate) { staged = true; gate.notifyAll() }
        while (!synchronized(gate) { localRelease } && unsafe { probe_released() } == 0) { sleep(Duration.millisecond) }
        base.scheduleWake(at, f)
    }
    func awaitStage(): Unit { synchronized(gate) { while (!staged) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { localRelease = true } }
}
func originalError(): Error {
    try { let n = Array<Byte>(Int64.Max, repeat: 0).size; throw IllegalStateException("unexpected allocation ${n}") }
    catch (e: OutOfMemoryError) { e }
}
func catchesOriginal(action: () -> Unit, original: Error): Unit {
    try { action() } catch (e: Error) { check(refEq(original, e), "wrong error identity"); return }
    throw IllegalStateException("missing Error")
}
func observedShutdown(r: LinuxSystemResolver, original: Error, before: Int64, epipe: Bool): ?IOException {
    if (epipe) {
        try { r.shutdown() } catch (e: IOException) {
            check(e.kind == IOErrorKind.Faulted && e.nativeStatus == 32 && e.transferred == 0, "wrong EPIPE")
            check(unsafe { ol_resolver_test_completed_destroys() } == before + 1, "EPIPE before real destroy")
            return Some(e)
        }
        throw IllegalStateException("missing EPIPE")
    }
    catchesOriginal({ => r.shutdown() }, original)
    check(unsafe { ol_resolver_test_completed_destroys() } == before + 1, "error before real destroy")
    None
}
func badHost(action: () -> Unit): Unit {
    try { action() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("invalid host accepted")
}
func preflight(): Unit {
    let clock = HeldClock()
    let r = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, maxAddresses: 1, clock: clock)
    let before = unsafe { ol_resolver_test_lookup_calls() }
    try {
        for (host in ["", "a\u{0}b"]) {
            spawnScoped { badHost({ => r.resolve(host, 88, options: IOOptions()); () }) }.await()
            badHost({ => resolveEndpoints(host, 88, Some(r)); () })
        }
        let missingScope = try { r.resolve("127.0.0.1", 88, options: IOOptions()); false }
            catch (_: IllegalStateException) { true }
        check(missingScope && unsafe { ol_resolver_test_lookup_calls() } == before, "resolver preflight dispatched")
        let staged = spawnScoped {
            try { r.resolve("127.0.0.1", 89, options: IOOptions(deadline: Some(clock.now() + Duration.minute))); false }
            catch (e: IOException) { e.kind == IOErrorKind.Closed && e.transferred == 0 }
        }
        clock.awaitStage()
        staged.requestCancel()
        clock.release()
        check(staged.await() && unsafe { ol_resolver_test_lookup_calls() } == before, "scope stop missed staging")
        let v = spawnScoped { r.resolve("localhost", 65535, options: IOOptions()) }.await()
        check(v.size == 1 && v[0].port == 65535 &&
            (v[0].address.toString() == "127.0.0.1" || v[0].address.toString() == "::1"), "capped successor")
        let wide = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, maxAddresses: 32)
        try {
            let raw = spawnScoped { wide.resolve("localhost", 65535, options: IOOptions()) }.await()
            check(raw.size > 1, "multi-address localhost control needed to distinguish a cap from a single result")
            for (a in raw) {
                check(a.port == 65535 && (a.address.toString() == "127.0.0.1" || a.address.toString() == "::1"), "not loopback")
            }
            check(unsafe { ol_resolver_test_lookup_calls() } == before + 2, "expected two genuine lookups")
        } finally { wide.shutdown() }
    } finally { clock.release(); r.shutdown() }
    println("PASS preflight public-empty=argument public-nul=argument unscoped=state lookup=0 scope-stop=Closed(0) staged-lookup=0 successor=65535 cap=1 wide>1 real-lookups=2")
}
main(args: Array<String>): Int64 {
    let mode = args[0]
    if (mode == "preflight") { preflight(); return 0 }
    check(mode == "decision" || mode == "report" || mode == "epipe", "invalid mode")
    let clock = HeldClock()
    let r = LinuxSystemResolver(requestCapacity: 2, workerCount: 1, clock: clock)
    let original = originalError()
    let lookups = unsafe { ol_resolver_test_lookup_calls() }
    let before = unsafe { ol_resolver_test_completed_destroys() }
    let held = spawnScoped {
        try { r.resolve("127.0.0.1", 85, options: IOOptions(deadline: Some(clock.now() + Duration.minute))); false }
        catch (e: IOException) { e.kind == IOErrorKind.Closed && e.transferred == 0 }
    }
    clock.awaitStage()
    if (mode != "epipe") { refuseResolverDecisionForQualification(original) }
    if (mode == "decision") {
        spawnScoped { catchesOriginal({ => r.resolve("a..b", 87, options: IOOptions()); () }, original) }.await()
    } else {
        unsafe { ol_resolver_test_break_next_hint() }
        let v = spawnScoped { r.resolve("127.0.0.1", 756, options: IOOptions()) }.await()
        check(v.size == 1 && v[0] == IPSocketAddress("127.0.0.1", 756), "hint rewrote original answer")
    }
    check(unsafe { ol_resolver_test_lookup_calls() } == lookups + 1, "expected one native lookup")
    let a = spawn { observedShutdown(r, original, before, mode == "epipe") }
    let b = spawn { observedShutdown(r, original, before, mode == "epipe") }
    let left = a.get(); let right = b.get()
    check(held.await(), "staged request was not rolled back Closed(0)")
    let replay = observedShutdown(r, original, before, mode == "epipe")
    if (mode == "epipe") {
        check(refEq(left.getOrThrow(), right.getOrThrow()) && refEq(left.getOrThrow(), replay.getOrThrow()), "EPIPE identity")
    }
    check(unsafe { ol_resolver_test_lookup_calls() } == lookups + 1, "held lookup unexpectedly executed")
    println("PASS overlap mode=${mode} lookups=1 staged=Closed(0) callers=2 original=same destroyAtEachReturn=1 sequentialReplay=same")
    0
}
