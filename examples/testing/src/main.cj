package oros_testing_example

import oros.bytes.ByteView
import oros.io.*
import oros.concurrent.spawnScoped
import oros.testing.{ManualClock, MemoryDuplex, MemoryListener, ScriptedReader, ScriptedWriter, Step,
    TransferGate, TransferStep}
import oros.time.{ClockDomain, MonotonicInstant, SystemClock}
import std.core.Duration
import std.sync.Monitor
import std.time.MonoTime

/* Callbacks cannot capture mutable locals, so counting goes through an object. */
class Counter {
    private let gate = Monitor()
    private var count: Int64 = 0
    func bump(): Unit { synchronized(gate) { count++ } }
    prop value: Int64 { get() { synchronized(gate) { count } } }
}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func requireBytes(actual: Array<Byte>, expected: Array<Byte>, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..actual.size) { require(actual[i] == expected[i], message) }
}

func expectIO(kind: IOErrorKind, transferred: Int64, body: () -> Unit): Unit {
    try { body() } catch (e: IOException) {
        require(e.kind == kind && e.transferred == transferred,
            "expected ${kind}/${transferred}, got ${e.kind}/${e.transferred}")
        return
    }
    throw IllegalStateException("Expected I/O failure ${kind}")
}

/* Short reads come from the script, not from scheduling. */
func shortTransfers(): Unit {
    let reader = ScriptedReader([Step.Emit([0x61, 0x62, 0x63])], chunk: 2)
    let first = Array<Byte>(3, repeat: 0)
    require(reader.read(first) == 2, "chunk must cap one read at two bytes")
    requireBytes(first[0..2], [0x61, 0x62], "first chunk content")
    let second = Array<Byte>(3, repeat: 0)
    require(reader.read(second) == 1 && second[0] == 0x63, "remainder of the emit")
    require(reader.read(second) == 0 && reader.bytesConsumed == 3, "scripted end is EOF")
}

/* A scripted failure keeps the exact prefix it already delivered. */
func exactFailure(): Unit {
    let reader = ScriptedReader([Step.Emit([0x61]), Step.Fail(IOErrorKind.Interrupted, 0)])
    let buffer = Array<Byte>(2, repeat: 0)
    require(reader.read(buffer) == 1 && buffer[0] == 0x61, "prefix before failure")
    expectIO(IOErrorKind.Interrupted, 0, { => reader.read(buffer); () })
    require(reader.read(buffer) == 0, "failed script stays ended")

    let byView = ScriptedReader([Step.Emit([]), Step.Emit([0x41, 0x42]), Step.Fail(IOErrorKind.Other, 0)])
    requireBytes(byView.peek().toArray(), [0x41, 0x42], "peek must fill without consuming")
    require(byView.position == 0, "peek advanced the consumer")
    byView.consume(1)
    require(byView.readByte() == Some(0x42u8), "consume/byte changed the exposed tail")
    expectIO(IOErrorKind.Other, 0, { => byView.peek(); () })
    require(byView.peek().size == 0, "a consumed failure must not replay")

    let mixed = ScriptedReader([Step.Emit([0x41]), Step.Emit([0x42]), Step.Fail(IOErrorKind.Interrupted, 0)])
    require(mixed.read(buffer) == 2, "both steps fit in the first call")
    expectIO(IOErrorKind.Interrupted, 0, { => mixed.readByte(); () })

    let partial = ScriptedReader([Step.Fail(IOErrorKind.Interrupted, 3)])
    let one = Array<Byte>(2, repeat: 0x58)
    require(partial.read(one) == 2, "failed fill did not deliver its first interval")
    requireBytes(one, [0, 0], "failed fill reported bytes it did not store")
    require(partial.readByte() == Some(0u8) && partial.bytesConsumed == 3, "lost final failed-fill byte")
    let fault = try { partial.read(one); None<IOException> } catch (error: IOException) { Some(error) }
    let seen = fault.getOrThrow()
    require(seen.kind == IOErrorKind.Interrupted && seen.transferred == 0 && seen.causes.size == 1,
        "deferred buffered failure must count no new bytes")
    require((seen.causes[0] as IOException).getOrThrow().transferred == 3, "lost raw fill progress")
    require(partial.readByte().isNone(), "scripted failure must be observed once")
}

/* The writer logs exactly what it accepted and can stop mid-call. */
func scriptedWriter(): Unit {
    let writer = ScriptedWriter(perCall: 2)
    require(writeAllCount(ByteView("abcde"), writer) == 5, "short writes must be looped")
    requireBytes(writer.toArray(), [0x61, 0x62, 0x63, 0x64, 0x65], "accepted log")

    let failing = ScriptedWriter(perCall: 4, failAt: 3)
    expectIO(IOErrorKind.Other, 3, { => writeAll(ByteView("abcdef"), to: failing); () })
    require(failing.bytesAccepted == 3, "failure must keep the accepted count")
    requireBytes(failing.toArray(), [0x61, 0x62, 0x63], "failure must keep the accepted bytes")
}

/* `writeAll` returns the loop count through a local helper. */
func writeAllCount(source: ByteView, writer: Writer): Int64 {
    writeAll(source, to: writer)
    source.size
}

func controlledDuplex(): Unit {
    spawnScoped {
        let listener = MemoryListener(backlog: 1)
        let client = listener.connect(deferred: true)
        try {
            require(listener.publishNext(), "deferred connection was lost")
            let peer = listener.accept()
            listener.close()
            try {
                require(client.write(ByteView("q")) == 1, "accepted endpoint was revoked")
                let byte = [0u8]
                require(peer.read(byte) == 1 && byte[0] == b'q', "accepted endpoint lost its byte")
            } finally { peer.close() }
        } finally { client.close(); listener.close() }
        let gate = TransferGate(capacity: 1)
        let (writer, reader) = MemoryDuplex.pair(writeSteps: [TransferStep.Delay(gate)])
        try {
            let sending = spawnScoped { writer.write(ByteView("ok")) }
            gate.awaitPending(1, writer.clock)
            require(sending.tryAwait().isNone() && gate.releaseNext(), "delay did not hold the write")
            require(sending.await() == 2, "released write lost its length")
            let pair = [0u8, 0u8]
            require(reader.read(pair) == 2 && pair == "ok".toArray(), "released bytes differ")
        } finally { writer.abort(); reader.abort() }
    }.await()
}

/* A manual clock drives both now() and due wakes; its domain is its own. */
func manualClock(): Unit {
    let clock = ManualClock()
    let start = clock.now()
    let fired = Counter()
    let deadline = start + Duration.second * 2
    let token = clock.scheduleWake(deadline, { => fired.bump() })
    require(clock.pending == 1, "wake not scheduled")
    clock.advance(Duration.second)
    require(fired.value == 0 && clock.instant < deadline, "wake fired early")
    clock.advance(Duration.second)
    require(fired.value == 1 && clock.pending == 0, "due wake did not fire")
    token.cancelWake()
    require(fired.value == 1, "repeated cancellation changed delivery")

    let anchored = ManualClock(start)
    require(!refEq(start.domain, anchored.now().domain) && anchored.now().toMonoTime() == start.toMonoTime(),
        "an explicit start keeps its coordinate in a fresh clock domain")
    let cancelled = anchored.scheduleWake(anchored.now() + Duration.second * 4, { => fired.bump() })
    cancelled.cancelWake()
    require(anchored.pending == 0, "a cancelled future deadline still owns a queue entry")
    let order = Array<Int64>(3, repeat: 0)
    let index = Array<Int64>(1, repeat: 0)
    let record = { n: Int64 => order[index[0]] = n; index[0]++ }
    let firstDue = anchored.now() + Duration.second
    let _ = anchored.scheduleWake(firstDue + Duration.second, { => record(3) })
    let _ = anchored.scheduleWake(firstDue, { => record(1) })
    let _ = anchored.scheduleWake(firstDue, { => record(2) })
    anchored.advance(Duration.second * 4)
    require(order[0] == 1 && order[1] == 2 && order[2] == 3 && fired.value == 1 && anchored.pending == 0,
        "manual deadlines did not settle in deadline/FIFO order or cancellation called back")

    /* A foreign domain must not be schedulable or comparable. */
    let foreignInstant = MonotonicInstant(MonoTime.now(), domain: ClockDomain())
        try {
        SystemClock().scheduleWake(foreignInstant + Duration.second, { => fired.bump() })
        throw IllegalStateException("system clock accepted a foreign deadline")
    } catch (_: IllegalArgumentException) {}

    let past = clock.scheduleWake(start - Duration.second, { => fired.bump() })
    require(fired.value == 2, "already-past deadline must fire immediately")
    past.cancelWake()
}

/*
 * Each scenario also runs alone, so a hang can be attributed to one case
 * instead of the whole suite: `main <name>`.
 */
main(args: Array<String>) {
    match (if (args.size == 0) { "all" } else { args[0] }) {
        case "all" =>
            shortTransfers()
            exactFailure()
            scriptedWriter()
            manualClock()
            controlledDuplex()
            managedLifetimes()
            scriptedLateRetirement()
            scriptedRetirementContention()
            edgeDelegationFailure()
            edgeBarrierRecovery()
            edgeTerminalStates()
            edgeExhaustedStop()
        case "managed-lifetimes" => managedLifetimes()
        case "subscribe-control" => subscriptionPressure(false)
        case "subscribe-capped" => subscriptionPressure(true)
        case "late-retirement" => scriptedLateRetirement()
        case "contention" => scriptedRetirementContention()
        case "delegation-failure" => edgeDelegationFailure()
        case "barrier-recovery" => edgeBarrierRecovery()
        case "terminal-states" => edgeTerminalStates()
        case "exhausted-stop" => edgeExhaustedStop()
        case _ => throw IllegalArgumentException("Unknown scenario: ${args[0]}")
    }
    println("PASS testing")
}
