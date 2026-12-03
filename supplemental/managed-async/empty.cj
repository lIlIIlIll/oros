package empty_tools_witness

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock}

func check(ok: Bool, why: String): Unit { if (!ok) { throw IllegalStateException(why) } }

class Access {
    let sentinel = IllegalStateException("nonempty control reached this data endpoint")
    var clocks = 0; var states = 0; var reads = 0; var writes = 0
    func clock(value: Clock): Clock { clocks++; value }
    func state(value: Bool): Bool { states++; value }
    func read(): Nothing { reads++; throw sentinel }
    func write(): Nothing { writes++; throw sentinel }
    func untouched(): Bool { clocks == 0 && states == 0 && reads == 0 && writes == 0 }
}

// Implement Resource as well as the transfer capabilities so that probing even
// just isClosed() on an otherwise untouched endpoint is observable.
class AsyncEnd <: AsyncReader & AsyncWriter & AsyncResource {
    let access = Access()
    let endpoint: AsyncPipeReader
    let peer: AsyncPipeWriter
    init() { let (r,w) = pipeAsync(1); endpoint = r; peer = w }
    public prop clock: Clock { get() { access.clock(endpoint.clock) } }
    public func isClosed(): Bool { access.state(endpoint.isClosed()) }
    public func read(dst: Array<Byte>, options!: IOOptions): Operation<Int64> { access.read() }
    public func write(src: ByteView, options!: IOOptions): Operation<Int64> { access.write() }
    public func close(options!: IOOptions): Operation<Unit> { endpoint.close(options: options) }
    public func abort(): Operation<Unit> { endpoint.abort() }
}
class DirectEnd <: DirectReader & DirectWriter & DirectResource {
    let access = Access()
    let endpoint: DirectPipeReader
    let peer: DirectPipeWriter
    init() { let (r,w) = pipeDirect(1); endpoint = r; peer = w }
    public prop clock: Clock { get() { access.clock(endpoint.clock) } }
    public func isClosed(): Bool { access.state(endpoint.isClosed()) }
    public func read(dst: Array<Byte>, options!: IOOptions): Int64 { access.read() }
    public func write(src: ByteView, options!: IOOptions): Int64 { access.write() }
    public func close(options!: IOOptions): Unit { endpoint.close(options: options) }
    public func abort(): Unit { endpoint.abort() }
}

func exercise(name: String, reading: Bool, seen: Access, exact: (Bool, IOOptions) -> Unit,
    close: () -> Unit, closed: () -> Bool): Unit {
    let cancel = CancellationSource(); cancel.cancel()
    let now = SystemClock().now()
    let overdue = now - Duration.second
    let alien = MonotonicInstant(now.toMonoTime(), domain: ClockDomain())
    let foreignStopped = IOOptions(token: cancel.token, deadline: Some(alien))
    let timed = IOOptions(deadline: Some(overdue))
    let both = IOOptions(token: cancel.token, deadline: Some(overdue))
    let requests = [IOOptions(), IOOptions(token: cancel.token), timed, both, IOOptions(deadline: Some(alien)), foreignStopped]
    for (options in requests) {
        exact(true, options); check(seen.untouched(), "${name}: empty open call touched endpoint")
    }
    // An actual nonempty invocation must hit this exact endpoint and preserve
    // its exception identity; a counter wired to the wrong method cannot pass.
    let hit = try { exact(false, IOOptions()); false } catch (e: IllegalStateException) { refEq(e, seen.sentinel) }
    check(hit && seen.clocks > 0 && seen.reads == (if (reading) { 1 } else { 0 }) &&
        seen.writes == (if (reading) { 0 } else { 1 }), "${name}: dead counter or wrong direction")
    let before = seen.reads + seen.writes
    let wrong = try { exact(false, foreignStopped); false } catch (_: IllegalArgumentException) { true }
    let stop = try { exact(false, both); false } catch (e: IOException) { e.kind == IOErrorKind.Cancelled && e.transferred == 0 }
    let timeout = try { exact(false, timed); false } catch (e: IOException) { e.kind == IOErrorKind.TimedOut && e.transferred == 0 }
    check(wrong && stop && timeout && seen.reads + seen.writes == before, "${name}: nonempty preflights touched data or wrong priority")
    close(); check(closed(), "${name}: lower resource not actually closed")
    let baseline = (seen.clocks, seen.states, seen.reads, seen.writes)
    for (options in requests) {
        exact(true, options)
        check(seen.clocks == baseline[0] && seen.states == baseline[1] &&
            seen.reads == baseline[2] && seen.writes == baseline[3], "${name}: empty closed call touched endpoint")
    }
    println("PASS ${name}: open+closed x healthy/cancel/expired/cancel+expired/foreign/cancel+foreign empty=Unit clock/lifecycle/read/write delta=0/0/0/0; nonempty sentinel=1 foreign>cancel>expired")
}

main(): Unit {
    spawnScoped {
        let empty = Array<Byte>(); let one = Array<Byte>(1, repeat: 0x51)
        let ar = AsyncEnd(); let aw = AsyncEnd(); let dr = DirectEnd(); let dw = DirectEnd()
        try {
            exercise("readExactAsync", true, ar.access, { zero, opts => readExactAsync(ar, if (zero) { empty } else { one }, options: opts).await() },
                { => ar.close(options: IOOptions()).await() }, { => ar.isClosed() })
            exercise("readExactDirect", true, dr.access, { zero, opts => readExactDirect(dr, if (zero) { empty } else { one }, options: opts) },
                { => dr.close(options: IOOptions()) }, { => dr.isClosed() })
            exercise("writeAllAsync", false, aw.access, { zero, opts => writeAllAsync(aw, if (zero) { ByteView.empty } else { ByteView(one) }, options: opts).await() },
                { => aw.close(options: IOOptions()).await() }, { => aw.isClosed() })
            exercise("writeAllDirect", false, dw.access, { zero, opts => writeAllDirect(dw, if (zero) { ByteView.empty } else { ByteView(one) }, options: opts) },
                { => dw.close(options: IOOptions()) }, { => dw.isClosed() })
        } finally {
            ar.abort().await(); aw.abort().await(); dr.abort(); dw.abort()
            ar.peer.abort().await(); aw.peer.abort().await(); dr.peer.abort(); dw.peer.abort()
        }
    }.await()
}
