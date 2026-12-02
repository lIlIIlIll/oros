package oros_testing_example

import oros.bytes.ByteView
import oros.io.*
import oros.testing.{ManualClock, ScriptedReader, ScriptedWriter, Step}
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

func expectIO(kind: Int32, transferred: Int64, body: () -> Unit): Unit {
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
            scriptedLateRetirement()
            scriptedRetirementContention()
            edgeDelegationFailure()
            edgeBarrierRecovery()
            edgeTerminalStates()
            edgeExhaustedStop()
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
