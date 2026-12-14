package oros_pipe_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.testing.ManualClock
import oros.time.SystemClock
import std.sync.Monitor

/* Blocks a helper task until the test opens the gate: no sleeps, no races. */
class Gate {
    private let lock = Monitor()
    private var open = false
    func raise(): Unit { synchronized(lock) { open = true; lock.notifyAll() } }
    func awaitOpen(): Unit { synchronized(lock) { while (!open) { lock.wait() } } }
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

func argumentCheckBeforeScope(): Unit {
    let foreignDeadline = IOOptions(deadline: Some(ManualClock().now()))
    let (reader, writer) = pipeAsync(1)
    let (directReader, directWriter) = pipeDirect(1)
    let calls: Array<() -> Unit> = [
        { => reader.read(Array<Byte>(1, repeat: 0), options: foreignDeadline); () },
        { => directWriter.close(options: foreignDeadline) }
    ]
    for (call in calls) {
        try {
            call()
            throw IllegalStateException("Unscoped call accepted a foreign deadline")
        } catch (_: IllegalArgumentException) {}
    }
    require(!directWriter.isClosed(), "Argument rejection must not terminate the resource")
    spawnScoped {
        reader.close().await()
        writer.close().await()
        directReader.close()
        directWriter.close()
    }.await()
}

/* Capacity is positive at construction; zero and negative are argument errors. */
func capacityValidation(): Unit {
    for (capacity in [0, -1]) {
        try {
            let pair = pipeDirect(capacity)
            throw IllegalStateException("capacity ${capacity} accepted")
        } catch (_: IllegalArgumentException) {}
    }
    let (reader, writer) = pipeDirect(1)
    writer.close()
    reader.close()
    require(reader.isClosed() && writer.isClosed(), "endpoints report their own closed state")
}

/*
 * Capacity is exact. A write into a full pipe cannot complete — nothing but
 * the test can free space — so a second write in the same direction observing
 * Busy proves the first is still pending rather than silently truncated.
 */
func backpressure(): Unit {
    let (reader, writer) = pipeAsync(4)
    require(writer.write(ByteView("abcd")).await() == 4, "capacity four accepts four")
    let blocked = writer.write(ByteView("e"))
    expectIO(IOErrorKind.Busy, 0, { => writer.writeByte(0x7a).await(); () })
    let taken = Array<Byte>(2, repeat: 0)
    require(reader.read(taken).await() == 2, "read two")
    requireBytes(taken, [0x61, 0x62], "read prefix")
    require(blocked.await() == 1, "the pending write commits exactly its one byte")
    let rest = Array<Byte>(3, repeat: 0)
    require(reader.read(rest).await() == 3, "remaining three")
    requireBytes(rest, [0x63, 0x64, 0x65], "remaining cde")
    writer.close().await()
    reader.close().await()
}

/* A write into a partially free pipe accepts exactly the free room. */
func partialRoom(): Unit {
    let (reader, writer) = pipeAsync(6)
    require(writer.write(ByteView("abcd")).await() == 4, "four into six")
    require(writer.write(ByteView("efgh")).await() == 2, "only two free slots accept two")
    let out = Array<Byte>(6, repeat: 0)
    require(reader.read(out).await() == 6, "read six")
    requireBytes(out, [0x61, 0x62, 0x63, 0x64, 0x65, 0x66], "abcdef")
    writer.close().await()
    reader.close().await()
}

/* An open empty pipe blocks reads; a write releases them. */
func temporaryEmptiness(): Unit {
    let (reader, writer) = pipeAsync(2)
    let destination = Array<Byte>(1, repeat: 0)
    let pending = reader.read(destination)
    expectIO(IOErrorKind.Busy, 0, { => reader.peek().await(); () })
    require(writer.write(ByteView("z")).await() == 1, "write")
    require(pending.await() == 1 && destination[0] == 0x7a, "blocked read resumes with z")
    writer.close().await()
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 0, "drained close is EOF")
}

/* A read spanning the ring tail returns the whole available prefix. */
func wrappedRead(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("abc")) }.await()
    let two = Array<Byte>(2, repeat: 0)
    require(reader.read(two) == 2, "consume head")
    spawnScoped { writer.write(ByteView("de")) }.await()
    let all = Array<Byte>(3, repeat: 0)
    require(reader.read(all) == 3, "wrapped read must not short-read at the tail")
    requireBytes(all, [0x63, 0x64, 0x65], "wrapped content")
    spawnScoped { reader.close() }.await()
    spawnScoped { writer.close() }.await()
}

/* peek exposes one contiguous segment; consume advances only within it. */
func peekConsume(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("abcd")) }.await()
    let first = spawnScoped { reader.peek() }.await()
    require(first.size == 4, "contiguous peek")
    /* The read slot is free again, so one exposed byte can be consumed. */
    reader.consume(1)
    require(reader.peek()[0] == 0x62, "consume advanced the exposed interval")
    reader.consume(3)
    try {
        reader.consume(1)
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("consume past the exposed interval must fail")
}

/* Only one read and one write may be in flight per direction. */
func slots(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.write(ByteView("ab")).await()
    let pending = writer.write(ByteView("c"))
    expectIO(IOErrorKind.Busy, 0, { => writer.flush().await(); () })
    reader.read(Array<Byte>(2, repeat: 0)).await()
    require(pending.await() == 1, "the pending write completes")
    writer.close().await()
    reader.close().await()
}

/* Normal shutdown lets readers drain, then EOF; the writer stays open. */
func normalShutdown(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("ab")) }.await()
    spawnScoped { writer.shutdownWrite() }.await()
    let out = Array<Byte>(2, repeat: 0)
    require(reader.read(out) == 2, "accepted bytes drain first")
    require(reader.read(out) == 0, "then EOF")
    require(!writer.isClosed(), "shutdownWrite does not close the writer")
    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView([0x7a])) })
    spawnScoped { writer.close() }.await()
    spawnScoped { reader.close() }.await()
}

/* Abort before a normal end discards the queue and reports BrokenPipe. */
func abnormalEnd(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("ab")) }.await()
    spawnScoped { writer.abort() }.await()
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.read(Array<Byte>(1, repeat: 0)) })

    let (r2, w2) = pipeDirect(4)
    spawnScoped { w2.write(ByteView("ab")) }.await()
    spawnScoped { w2.shutdownWrite() }.await()
    spawnScoped { w2.abort() }.await()
    let out = Array<Byte>(2, repeat: 0)
    require(r2.read(out) == 2, "normal end wins over a later abort")
    require(r2.read(out) == 0, "and then EOF")
}

/* A committed peek keeps its bytes after the writer ends abnormally. */
func publishedPeek(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("abcd")) }.await()
    let published = spawnScoped { reader.peek() }.await()
    spawnScoped { writer.abort() }.await()
    require(published.size == 4 && published[0] == 0x61, "published peek content survives the abnormal end")
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.consume(1) })
}

/* Closing the reader abandons consumption and fails pending writes. */
func readerAbandonment(): Unit {
    let (reader, writer) = pipeDirect(1)
    spawnScoped { writer.write(ByteView("a")) }.await()
    reader.close()
    expectIO(IOErrorKind.BrokenPipe, 0, { => writer.write(ByteView([0x62])) })
    require(!writer.isClosed(), "peer abandonment must not close the writer")
    spawnScoped { writer.close() }.await()
    expectIO(IOErrorKind.Closed, 0, { => reader.read(Array<Byte>(1, repeat: 0)) })
}

/* Entry order: Closed, empty success, slot, stop, then peer fate. */
func entryOrder(): Unit {
    let (reader, writer) = pipeAsync(2)
    /* Empty operations succeed 0 even with a pre-cancelled token. */
    let source = CancellationSource()
    source.cancel()
    let cancelled = source.token
    require(reader.read(Array<Byte>(0, repeat: 0),
        options: IOOptions(token: cancelled)).await() == 0, "empty read is a no-op success")

    /* A pre-cancelled non-empty request fails Cancelled(0) after the slot. */
    try {
        reader.read(Array<Byte>(1, repeat: 0), options: IOOptions(token: cancelled)).await()
        throw IllegalStateException("pre-cancelled read accepted")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Cancelled && e.transferred == 0, "pre-cancelled read")
    }
    try {
        writer.write(ByteView("ab"), options: IOOptions(token: cancelled)).await()
        throw IllegalStateException("pre-cancelled write accepted")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Cancelled && e.transferred == 0, "pre-cancelled write")
    }

    /* The slot was released by both refusals. */
    require(writer.write(ByteView("hi")).await() == 2, "pipe usable after refusals")
    require(reader.read(Array<Byte>(2, repeat: 0)).await() == 2, "read after refusals")
    writer.close().await()
    reader.close().await()
    /* A closed reader rejects even an empty request. */
    try {
        reader.read(Array<Byte>(0, repeat: 0)).await()
        throw IllegalStateException("closed reader accepted a read")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Closed, "closed reader rejects empty reads")
    }
}

/* Stopping a write on a full pipe accepts none of it and keeps the earlier bytes. */
func writeCancellation(): Unit {
    let (reader, writer) = pipeAsync(4)
    /* Fill the ring so the next non-empty write cannot commit on entry. */
    require(writer.write(ByteView("abcd")).await() == 4, "fill the ring")
    let source = CancellationSource()
    let blocked = writer.write(ByteView("ef"), options: IOOptions(token: source.token))
    source.cancel()
    try {
        blocked.await()
            throw IllegalStateException("cancelled write settled successfully")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Cancelled && e.transferred == 0,
            "a stopped write reports its own zero progress, got ${e.kind}/${e.transferred}")
    }
    let out = Array<Byte>(4, repeat: 0)
    require(reader.read(out).await() == 4, "the earlier bytes stay queued")
    requireBytes(out, [0x61, 0x62, 0x63, 0x64], "committed content")
    /* The slot was released; an ordinary write proceeds. */
    require(writer.write(ByteView("z")).await() == 1, "write after the stopped write")
    writer.close().await()
    reader.close().await()
}

/* Exit the owner body without awaiting its already-admitted read. */
func scopeDrain(): Unit {
    for (exceptional in [false, true]) {
        let (reader, writer) = pipeAsync(2)
        let issued = Gate()
        let leave = Gate()
        let destination = Array<Byte>(1, repeat: 0x58)
        let observed = Array<Option<Operation<Int64>>>(1, repeat: None)
        let original = IllegalStateException("scope body failed")
        let owner = spawnScoped {
            observed[0] = Some(reader.read(destination))
            issued.raise()
            leave.awaitOpen()
            if (exceptional) { throw original }
            7
        }
        issued.awaitOpen()
        let read = observed[0].getOrThrow()
        try {
            require(!read.isCompleted, "the owned read must be pending")
            expectIO(IOErrorKind.Busy, 0, { => reader.peek().await(); () })
        } finally { leave.raise() }
        try {
            require(owner.await() == 7 && !exceptional, "scope exit changed the body outcome")
        } catch (error: IllegalStateException) {
            if (!exceptional || !refEq(error, original)) { throw error }
        }
        /* Do not await the read until after checking that the scope retired it. */
        require(read.isCompleted, "scope returned with its read still in flight")
        expectIO(IOErrorKind.Cancelled, 0, { => read.await(); () })
        require(destination[0] == 0x58, "retirement modified the cancelled destination")
        require(writer.write(ByteView("k")).await() == 1 && reader.read(destination).await() == 1 &&
            destination[0] == 0x6b, "scope retirement must release the read slot")
        writer.close().await()
        reader.close().await()
    }
}

/* close stops the in-flight write with Closed and waits for its retirement. */
func closeWhilePending(): Unit {
    let (reader, writer) = pipeAsync(1)
    require(writer.write(ByteView("a")).await() == 1, "fill")
    let pending = writer.write(ByteView("b"))
    let closing = writer.close()
    try {
        pending.await()
        throw IllegalStateException("close must stop the in-flight write")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Closed && e.transferred == 0, "close stops with Closed")
    }
    closing.await()
    require(writer.isClosed(), "close completes")
    /* Queued bytes stay readable, then EOF. */
    let out = Array<Byte>(1, repeat: 0)
    require(reader.read(out).await() == 1 && out[0] == 0x61, "accepted byte survives close")
    require(reader.read(out).await() == 0, "close implies a normal end for the reader")
    reader.close().await()
}

/*
 * A blocked read must observe the normal end a close commits on its behalf,
 * not wait for a wake that never comes.
 */
func blockedReadAcrossClose(): Unit {
    let (reader, writer) = pipeAsync(2)
    let pending = reader.read(Array<Byte>(1, repeat: 0))
    let closing = writer.close()
    require(pending.await() == 0, "blocked read sees EOF after the peer closes")
    closing.await()
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 0, "later reads stay EOF")
    reader.close().await()
}

/* §5.1/§8.2: a finished write direction rejects data calls, including empty ones. */
func finishedDirection(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.shutdownWrite().await()
    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView.empty).await(); () })
    expectIO(IOErrorKind.Closed, 0, { => writer.writeByte(0x61).await(); () })
    /* flush and a repeated shutdown stay no-ops, even after the peer went away. */
    writer.flush().await()
    writer.shutdownWrite().await()
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 0, "drained finished direction is EOF")
    reader.close().await()
    writer.flush().await()
    writer.close().await()
    require(writer.isClosed(), "close after shutdown releases the writer")
}

/* §5.5: consume(0) succeeds before any peer-fate check; positive consume fails. */
func zeroConsumeAfterAbort(): Unit {
    let (reader, writer) = pipeAsync(4)
    writer.write(ByteView("ab")).await()
    writer.abort().await()
    reader.consume(0)
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.consume(1); () })
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.read(Array<Byte>(1, repeat: 0)).await(); () })
    reader.close().await()
}

/*
 * §8.1/§8.3: close rejects new data at once and leaves the resource Closed only
 * after the release finishes. Closing is a short window by design, so this pins
 * behaviour that must hold in both: data calls are Closed, not Busy.
 */
func closingRejectsData(): Unit {
    let (reader, writer) = pipeAsync(1)
    writer.write(ByteView("a")).await()
    let parked = writer.write(ByteView("b"))
    let closing = writer.close()
    /* A second terminal call joins the same release instead of re-closing. */
    let second = writer.close()
    expectIO(IOErrorKind.Closed, 0, { => writer.write(ByteView("c")).await(); () })
    expectIO(IOErrorKind.Closed, 0, { => writer.writeByte(0x64).await(); () })
    /* The close stops the parked write with Closed and keeps the queue. */
    expectIO(IOErrorKind.Closed, 0, { => parked.await(); () })
    closing.await()
    second.await()
    require(writer.isClosed(), "close completes the release")
    let out = Array<Byte>(1, repeat: 0)
    require(reader.read(out).await() == 1 && out[0] == 0x61, "accepted byte survives close")
    require(reader.read(out).await() == 0, "then EOF")
    reader.close().await()
}

/* §8.5: abort after an observed normal close must not revoke its peer end. */
func abortAfterClose(): Unit {
    let (reader, writer) = pipeAsync(1)
    require(writer.write(ByteView("a")).await() == 1, "fill before close")
    writer.close().await()
    require(writer.isClosed(), "the normal end has committed")
    writer.abort().await()
    let out = Array<Byte>(1, repeat: 0)
    require(reader.read(out).await() == 1 && out[0] == 0x61, "abort revoked the committed normal end")
    require(reader.read(out).await() == 0, "then EOF")
    reader.close().await()
}

/* §7.2: across the tail, peek yields the tail run first, then the head run. */
func crossTailPeek(): Unit {
    let (reader, writer) = pipeDirect(4)
    spawnScoped { writer.write(ByteView("abc")) }.await()
    reader.consume(2)
    spawnScoped { writer.write(ByteView("de")) }.await()
    /* Ring is [e,d,c] with head at 2: the contiguous run is "cd", then "e". */
    let first = reader.peek()
    require(first.size == 2, "tail run first")
    requireBytes(first.toArray(), [0x63, 0x64], "tail run content")
    reader.consume(2)
    let second = reader.peek()
    require(second.size == 1 && second[0] == 0x65, "head run next")
    reader.consume(1)
    spawnScoped { reader.close() }.await()
    spawnScoped { writer.close() }.await()
}

/* §5.4–5.5: the read slot gates positive consume; consume(0) never contends. */
func consumeSlot(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.write(ByteView("ab")).await()
    require(reader.read(Array<Byte>(2, repeat: 0)).await() == 2, "drain both bytes")
    /* Empty with the writer still open: the parked read owns the slot and waits. */
    let parked = reader.read(Array<Byte>(1, repeat: 0))
    reader.consume(0)
    /* The slot precedes the exposed-interval check, so this is Busy, not a range error. */
    expectIO(IOErrorKind.Busy, 0, { => reader.consume(1); () })
    require(writer.write(ByteView("c")).await() == 1, "write one more")
    require(parked.await() == 1, "the parked read completes")
    writer.close().await()
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 0, "then EOF")
    reader.close().await()
}

/* §7.3–7.4: shutdownWrite shares the write slot and does not wait for it. */
func shutdownSlot(): Unit {
    let (reader, writer) = pipeAsync(1)
    writer.write(ByteView("a")).await()
    let parked = writer.write(ByteView("b"))
    /* The slot is taken by the parked write, so Busy precedes any stop check. */
    expectIO(IOErrorKind.Busy, 0, { => writer.shutdownWrite().await(); () })
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 1, "drain the one accepted byte")
    require(parked.await() == 1, "the parked write commits after space frees")
    /* Drain it: capacity is one, so the next write needs the space back. */
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 1, "drain the committed byte")
    /* With the slot free, a pre-cancelled shutdown is refused before acceptance. */
    let source = CancellationSource()
    source.cancel()
    expectIO(IOErrorKind.Cancelled, 0, { => writer.shutdownWrite(options: IOOptions(token: source.token)).await(); () })
    /* A refused shutdown leaves the direction open, so data still flows. */
    require(writer.write(ByteView("c")).await() == 1, "direction stayed open")
    writer.shutdownWrite().await()
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 1, "drain the second byte")
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 0, "then EOF")
    writer.close().await()
    reader.close().await()
}

/* §5.1: a host cancel that lands before the read starts still decides. */
func hostCancelBeatsData(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.write(ByteView("ab")).await()
    /* The channel makes "cancel requested" precede the first read call. */
    let gate = Gate()
    let task = spawnScoped {
        gate.awaitOpen()
        try {
            reader.read(Array<Byte>(2, repeat: 0)).await()
            false
        } catch (e: IOException) {
            e.kind == IOErrorKind.Cancelled
        }
    }
    task.requestCancel()
    gate.raise()
    require(task.await(), "a cancelled read reports Cancelled even with data queued")
    /* Zero progress: both bytes are still there for the next reader. */
    let out = Array<Byte>(2, repeat: 0)
    require(reader.read(out).await() == 2, "queued bytes survive the cancelled read")
    requireBytes(out, [0x61, 0x62], "content")
    writer.close().await()
    reader.close().await()
}

/* §5.2–5.6: a settled Operation is stable when observed repeatedly. */
func repeatedObservation(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.write(ByteView("a")).await()
    let ok = reader.read(Array<Byte>(1, repeat: 0))
    require(ok.await() == 1, "first observation")
    require(ok.await() == 1, "a settled success repeats without replaying I/O")
    writer.close().await()
    let eof = reader.read(Array<Byte>(1, repeat: 0))
    require(eof.await() == 0, "EOF")
    let refused = writer.write(ByteView("z"))
    for (attempt in 0..2) {
        try {
            refused.await()
            throw IllegalStateException("closed writer accepted a write")
        } catch (e: IOException) {
            require(e.kind == IOErrorKind.Closed && e.transferred == 0, "same failure twice")
        }
    }
    reader.close().await()
}

/* §5.6: a completed peek remains intact even when abort precedes its first observation. */
func publishedPeekContent(): Unit {
    let (reader, writer) = pipeAsync(4)
    require(writer.write(ByteView("abcd")).await() == 4, "fill before peek")
    let peek = reader.peek()
    require(peek.isCompleted, "peek of available in-memory data has published")
    writer.abort().await()
    let view = peek.await()
    requireBytes(view.toArray(), [0x61, 0x62, 0x63, 0x64], "bytes intact after the abnormal end")
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.consume(1) })
    requireBytes(view.toArray(), [0x61, 0x62, 0x63, 0x64], "the failed consume does not rewrite the view")
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.read(Array<Byte>(1, repeat: 0)).await(); () })
    reader.close().await()
}

/*
 * §8.5: a repeated abort joins the same cleanup. It must not invent a
 * Cancelled reason for a close that never had its drain interrupted, and both
 * waiters must observe one shared outcome.
 */
func repeatedAbort(): Unit {
    let (reader, writer) = pipeAsync(2)
    writer.write(ByteView("ab")).await()
    let first = writer.abort()
    let second = writer.abort()
    first.await()
    second.await()
    require(writer.isClosed(), "one release for both aborts")
    /* The abnormal end wins, so the queued bytes are gone. */
    expectIO(IOErrorKind.BrokenPipe, 0, { => reader.read(Array<Byte>(1, repeat: 0)).await(); () })
    /* A close that joins afterwards observes the finished cleanup, not Cancelled. */
    writer.close().await()
    reader.close().await()
}

/*
 * §8.3: a host cancel latched before the first close still performs the release
 * and reports Cancelled(0). Only abort is exempt from host cancellation.
 * The gate makes "cancelled" precede the close call deterministically.
 */
func hostCancelledClose(): Unit {
    let (reader, writer) = pipeAsync(2)
    let gate = Gate()
    let outcome = spawnScoped {
        gate.awaitOpen()
        try {
            writer.close().await()
            (false, writer.isClosed())
        } catch (e: IOException) {
            require(e.kind == IOErrorKind.Cancelled && e.transferred == 0, "close reports Cancelled(0)")
            (true, writer.isClosed())
        }
    }
    outcome.requestCancel()
    gate.raise()
    let (cancelled, closed) = outcome.await()
    require(cancelled, "an already-cancelled scope makes close report Cancelled")
    require(closed, "the release still happened")
    reader.close().await()
}

/*
 * §8.5: repeating a terminal call on a Closed endpoint succeeds and hands its
 * own scope registration back. A leaked registration would hang the drain.
 */
func repeatedTerminal(): Unit {
    let (reader, writer) = pipeAsync(1)
    writer.close().await()
    reader.close().await()
    /* Both again, plus an abort after Closed: all must retire cleanly. */
    writer.close().await()
    writer.abort().await()
    reader.close().await()
    reader.abort().await()
    require(writer.isClosed() && reader.isClosed(), "still Closed")
}

/*
 * §8.3/§8.5: a pre-cancelled close still performs the release, reports
 * Cancelled(0) and keeps that reason in `causes`. Once the endpoint is Closed,
 * a later close is a plain success that does not replay the old error.
 */
func cancelledClose(): Unit {
    let (reader, writer) = pipeAsync(1)
    let source = CancellationSource()
    source.cancel()
    try {
        writer.close(options: IOOptions(token: source.token)).await()
        throw IllegalStateException("cancelled close must report Cancelled")
    } catch (e: IOException) {
        require(e.kind == IOErrorKind.Cancelled && e.transferred == 0, "Cancelled(0)")
        require(e.causes.size == 1, "the stop reason rides in causes")
        let first = (e.causes[0] as IOException).getOrThrow()
        require(first.kind == IOErrorKind.Cancelled && first.transferred == 0, "cause is the stop")
    }
    require(writer.isClosed(), "release still happened")
    /* Closed now: a later close succeeds without replaying the old failure. */
    writer.close().await()
    reader.close().await()
}

/* A past deadline fails immediately and leaves the read slot reusable. */
func expiredDeadline(): Unit {
    let (reader, writer) = pipeAsync(1)
    let asyncClock = (writer.clock as SystemClock).getOrThrow()
    require(refEq((reader.clock as SystemClock).getOrThrow(), asyncClock),
        "Async endpoints do not share the pipe clock")
    let due = asyncClock.now() - Duration.second
    expectIO(IOErrorKind.TimedOut, 0, { =>
        reader.read(Array<Byte>(1, repeat: 0), options: IOOptions(deadline: Some(due))).await()
        ()
    })
    require(writer.write(ByteView("q")).await() == 1, "write after the expired read")
    require(reader.read(Array<Byte>(1, repeat: 0)).await() == 1, "reader is usable after a timeout")
    writer.close().await()
    reader.close().await()

    let (directReader, directWriter) = pipeDirect(1)
    let directClock = (directReader.clock as SystemClock).getOrThrow()
    require(refEq(directClock, (directWriter.clock as SystemClock).getOrThrow()),
        "Direct endpoints do not share the pipe clock")
    let directDue = directClock.now() - Duration.second
    expectIO(IOErrorKind.TimedOut, 0, { =>
        directWriter.write(ByteView("x"), options: IOOptions(deadline: Some(directDue)))
        ()
    })
    require(directWriter.write(ByteView("y")) == 1 && directReader.readByte().getOrThrow() == 0x79,
        "Direct timeout changed the pipe or held the write slot")
    directWriter.close()
    directReader.close()
}

func consumedPrefix(): Unit {
    for (discarded in [false, true]) {
        let (reader, writer) = pipeDirect(2)
        try {
            require(writer.write(ByteView("ab")) == 2, "pipe did not accept the exact prefix")
            writer.flush()
            require(writer.queuedBytes == 2, "visibility flush must not consume")
            writer.shutdownWrite()
            if (discarded) {
                reader.abort()
                require(writer.queuedBytes == 0, "abort did not discard unread bytes")
                expectIO(IOErrorKind.BrokenPipe, 0, { => writer.awaitConsumed() })
            } else {
                let worker = spawnScoped {
                    let data = Array<Byte>(2, repeat: 0)
                    readExactDirect(reader, data)
                    requireBytes(data, [0x61u8, 0x62u8], "drain changed the published bytes")
                    require(reader.readByte().isNone(), "successful shutdown did not end with EOF")
                }
                writer.awaitConsumed()
                worker.await()
                require(writer.queuedBytes == 0, "verified consumption left unread bytes")
            }
        } finally {
            reader.abort()
            writer.abort()
        }
    }
    println("[pipe] visibility=2 consumed=0/EOF discarded=0/BrokenPipe(0)")
}

func explicitPipeClock(): Unit {
    let clock = ManualClock()
    let (reader, writer) = pipeDirectOnClock(1, clock)
    try {
        require(refEq((reader.clock as ManualClock).getOrThrow(), clock) &&
            refEq((writer.clock as ManualClock).getOrThrow(), clock), "bound clock not shared")
        let due = clock.now() + Duration.second
        let options = IOOptions(deadline: Some(due))
        require(writer.write(ByteView("a"), options: options) == 1, "first bound write failed")
        clock.advance(Duration.second)
        expectIO(IOErrorKind.TimedOut, 0, { => reader.readByte(options: options); () })
        require(writer.queuedBytes == 1 && reader.readByte().getOrThrow() == 0x61u8, "elapsed read moved data")
        writer.shutdownWrite()
        writer.awaitConsumed()
        require(reader.readByte().isNone() && clock.pending == 0, "clock pipe did not retire after drain")
    } finally {
        reader.abort()
        writer.abort()
    }
    println("[pipe] bound-clock=shared deadline-equal=TimedOut(0) pending=0")
}

/*
 * Unsettled operations may only be observed while a host scope is registered:
 * the scope is what guarantees the request retires before the task ends.
 */
func runAll(): Unit {
    capacityValidation()
    backpressure()
    partialRoom()
    temporaryEmptiness()
    wrappedRead()
    peekConsume()
    slots()
    normalShutdown()
    abnormalEnd()
    publishedPeek()
    readerAbandonment()
    entryOrder()
    writeCancellation()
    scopeDrain()
    closeWhilePending()
    blockedReadAcrossClose()
    expiredDeadline()
    finishedDirection()
    consumedPrefix()
    explicitPipeClock()
    zeroConsumeAfterAbort()
    closingRejectsData()
    abortAfterClose()
    crossTailPeek()
    consumeSlot()
    shutdownSlot()
    hostCancelBeatsData()
    repeatedObservation()
    publishedPeekContent()
    repeatedTerminal()
    cancelledClose()
    repeatedAbort()
    hostCancelledClose()
}

main() {
    argumentCheckBeforeScope()
    spawnScoped { runAll() }.await()
    println("PASS pipe")
}
