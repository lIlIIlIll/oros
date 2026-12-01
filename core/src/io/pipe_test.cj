package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

// One deadline per fixture. The first clock read after registration is made
// under the pipe lock, so a competing request cannot overtake slot admission.
@When[test]
private class PipeTestClock <: Clock & WakeToken {
    private let gate = Monitor()
    private var instant = SystemClock().now()
    private var due: Option<MonotonicInstant> = None
    private var callback: Option<() -> Unit> = None
    private var enteringSlot = false
    private var running = false

    public func now(): MonotonicInstant {
        synchronized(gate) {
            if (due.isSome()) { enteringSlot = true; gate.notifyAll() }
            instant
        }
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        synchronized(gate) {
            if (due.isSome()) { throw IllegalStateException("Expected one wake registration") }
            due = Some(at)
            callback = Some(onDue)
        }
        this
    }

    func awaitEntry(): Unit {
        synchronized(gate) { while (!enteringSlot) { gate.wait() } }
    }

    func expire(): Unit {
        let action = synchronized(gate) {
            instant = due.getOrThrow()
            let action = callback.getOrThrow()
            callback = None
            running = true
            action
        }
        try { action() } finally {
            synchronized(gate) { running = false; gate.notifyAll() }
        }
    }

    public func cancelWake(): Unit {
        synchronized(gate) {
            callback = None
            while (running) { gate.wait() }
        }
    }
}

@When[test]
private func expectPipeFailure(kind: Int32, action: () -> Unit): Unit {
    try { action() } catch (error: IOException) {
        if (error.kind == kind && error.transferred == 0) { return }
        throw error
    }
    throw IllegalStateException("Expected pipe failure ${kind}(0)")
}

@When[test]
@Test
func pendingAsyncPipeReadTimesOut(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = AsyncPipeReader(state)
        let writer = AsyncPipeWriter(state)
        let bytes = Array<Byte>(1, repeat: 0x58)
        try {
            let due = clock.now() + Duration.second
            let pending = reader.read(bytes, options: IOOptions(deadline: Some(due)))
            if (pending.isCompleted) { throw IllegalStateException("An open empty pipe read did not wait") }
            expectPipeFailure(IOErrorKind.Busy, { => reader.peek().await(); () })
            clock.expire()
            expectPipeFailure(IOErrorKind.TimedOut, { => pending.await(); () })
            if (bytes[0] != 0x58 || writer.write(ByteView("m")).await() != 1 ||
                reader.read(bytes).await() != 1 || bytes[0] != 0x6d) {
                throw IllegalStateException("Timeout changed the destination or held the read slot")
            }
        } finally {
            reader.abort().await()
            writer.abort().await()
        }
    }.await()
}

@When[test]
@Test
func pendingDirectPipeReadTimesOut(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        let bytes = Array<Byte>(1, repeat: 0x58)
        try {
            let due = clock.now() + Duration.second
            let pending = spawnScoped {
                expectPipeFailure(IOErrorKind.TimedOut, { =>
                    reader.read(bytes, options: IOOptions(deadline: Some(due)))
                    ()
                })
            }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => reader.peek(); () })
            clock.expire()
            pending.await()
            if (bytes[0] != 0x58 || writer.write(ByteView("m")) != 1 || reader.read(bytes) != 1 || bytes[0] != 0x6d) {
                throw IllegalStateException("Direct timeout changed the destination or held the read slot")
            }
        } finally {
            reader.abort()
            writer.abort()
        }
    }.await()
}

@When[test]
@Test
func directPipeBackpressurePreservesPrefixThroughHalfClose(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(4, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        try {
            if (writer.write(ByteView("abcd")) != 4) { throw IllegalStateException("Pipe did not accept capacity") }
            let due = clock.now() + Duration.second
            let pending = spawnScoped { writer.write(ByteView("efg"), options: IOOptions(deadline: Some(due))) }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => writer.flush() })
            expectPipeFailure(IOErrorKind.Busy, { => writer.shutdownWrite() })
            let prefix = Array<Byte>(2, repeat: 0)
            if (reader.read(prefix) != 2 || String.fromUtf8(prefix) != "ab" || pending.await() != 2) {
                throw IllegalStateException("Direct pipe did not preserve the prefix or limited write room")
            }
            writer.shutdownWrite()
            let rest = Array<Byte>(4, repeat: 0)
            if (writer.isClosed() || reader.read(rest) != 4 || String.fromUtf8(rest) != "cdef" ||
                reader.read(rest) != 0) {
                throw IllegalStateException("Half-close did not retain exactly cdef before EOF")
            }
        } finally {
            writer.abort()
            reader.abort()
        }
    }.await()
}

@When[test]
@Test
func directPipeCloseStopsBorrowedWriteBeforeNormalEnd(): Unit {
    spawnScoped {
        let clock = PipeTestClock()
        let state = PipeState(1, clock)
        let reader = DirectPipeReader(state)
        let writer = DirectPipeWriter(state)
        let source: Array<Byte> = [0x62]
        try {
            if (writer.write(ByteView("a")) != 1) { throw IllegalStateException("Pipe was not filled") }
            let due = clock.now() + Duration.second
            let pending = spawnScoped {
                expectPipeFailure(IOErrorKind.Closed, { =>
                    writer.write(ByteView(source), options: IOOptions(deadline: Some(due)))
                    ()
                })
            }
            clock.awaitEntry()
            expectPipeFailure(IOErrorKind.Busy, { => writer.flush() })
            writer.close()
            pending.await()
            source[0] = 0x63
            if (!writer.isClosed() || reader.readByte().getOrThrow() != 0x61 || reader.readByte().isSome()) {
                throw IllegalStateException("Close transferred stopped bytes or discarded committed data")
            }
        } finally {
            writer.abort()
            reader.abort()
        }
    }.await()
}
