package wrapped_readers

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.*
import oros.time.Clock
import std.sync.Monitor

func check(ok: Bool, why: String): Unit { if (!ok) { throw IllegalStateException(why) } }
class Gate {
    let lock = Monitor(); var ready = false
    func open(): Unit { synchronized(lock) { ready = true; lock.notifyAll() } }
    func wait(): Unit { synchronized(lock) { while (!ready) { lock.wait() } } }
    func opened(): Bool { synchronized(lock) { ready } }
}

// The real pipe child is admitted; its enclosing lower read/peek still owns the
// call (and any caller buffer) after the inherited Closed stop until released.
class Leaf {
    let input: AsyncPipeReader; let output: AsyncPipeWriter
    let entered = Gate(); let stopped = Gate(); let resume = Gate()
    let failure = IllegalStateException("lower release sentinel")
    let fail: Bool
    var closes = 0; var aborts = 0
    init(fail: Bool) { let (r, w) = pipeAsync(4); input = r; output = w; this.fail = fail }
    func hold<T>(op: Operation<T>): Operation<T> {
        if (op.isCompleted) { return op }
        entered.open()
        let closed = try { op.await(); false } catch (e: IOException) { e.kind == IOErrorKind.Closed && e.transferred == 0 }
        check(closed, "in-flight leaf did not receive Closed(0)"); stopped.open(); resume.wait()
        op
    }
    func release(aborting: Bool, options: IOOptions): Operation<Unit> {
        let op = if (aborting) { aborts++; input.abort() } else { closes++; input.close(options: options) }
        op.await(); if (fail) { throw failure }; op
    }
}

class AsyncLeaf <: AsyncBufferedRead & AsyncResource {
    let leaf: Leaf
    init(leaf: Leaf) { this.leaf = leaf }
    public prop clock: Clock { get() { leaf.input.clock } }
    public func peek(options!: IOOptions): Operation<ByteView> { leaf.hold(leaf.input.peek(options: options)) }
    public func read(dst: Array<Byte>, options!: IOOptions): Operation<Int64> { leaf.hold(leaf.input.read(dst, options: options)) }
    public func readByte(options!: IOOptions): Operation<Option<Byte>> { leaf.hold(leaf.input.readByte(options: options)) }
    public func consume(count: Int64): Unit { leaf.input.consume(count) }
    public func close(options!: IOOptions): Operation<Unit> { leaf.release(false, options) }
    public func abort(): Operation<Unit> { leaf.release(true, IOOptions()) }
    public func isClosed(): Bool { leaf.input.isClosed() }
}

class DirectLeaf <: DirectBufferedRead & DirectResource {
    let leaf: Leaf
    init(leaf: Leaf) { this.leaf = leaf }
    public prop clock: Clock { get() { leaf.input.clock } }
    public func peek(options!: IOOptions): ByteView { leaf.hold(leaf.input.peek(options: options)).await() }
    public func read(dst: Array<Byte>, options!: IOOptions): Int64 { leaf.hold(leaf.input.read(dst, options: options)).await() }
    public func readByte(options!: IOOptions): Option<Byte> { leaf.hold(leaf.input.readByte(options: options)).await() }
    public func consume(count: Int64): Unit { leaf.input.consume(count) }
    public func close(options!: IOOptions): Unit { leaf.release(false, options).await() }
    public func abort(): Unit { leaf.release(true, IOOptions()).await() }
    public func isClosed(): Bool { leaf.input.isClosed() }
}

func closedRead(read: () -> Unit): Bool {
    try { read(); false } catch (e: IOException) { e.kind == IOErrorKind.Closed && e.transferred == 0 }
}
func exercise(name: String, leaf: Leaf, dst: Array<Byte>, read: () -> Unit, terminal: () -> Unit,
    isClosed: () -> Bool, owned: Bool, aborting: Bool): Unit {
    let doneRead = Gate(); let doneTerminal = Gate()
    let active = spawnScoped { let closed = closedRead(read); doneRead.open(); closed }
    leaf.entered.wait()
    let busy = try { read(); false } catch (e: IOException) { e.kind == IOErrorKind.Busy && e.transferred == 0 }
    check(busy, "concurrent call did not hit the wrapper slot")
    let ending = spawnScoped {
        try { terminal(); !leaf.fail } catch (e: IllegalStateException) { leaf.fail && refEq(e, leaf.failure) }
        finally { doneTerminal.open() }
    }
    try {
        leaf.stopped.wait()
        check(!doneRead.opened() && !doneTerminal.opened() && !isClosed() && closedRead(read) &&
            !leaf.input.isClosed() && leaf.closes == 0 && leaf.aborts == 0, "terminal escaped or released borrowed leaf early")
    } finally { leaf.resume.open() }
    check(active.await() && ending.await() && isClosed() && closedRead(read) && String.fromUtf8(dst) == "??",
        "invalid read/terminal settlement or caller prefix")
    terminal()
    check(leaf.input.isClosed() == owned && leaf.closes == (if (owned && !aborting) { 1 } else { 0 }) &&
        leaf.aborts == (if (owned && aborting) { 1 } else { 0 }), "wrong lower release method/count")
    if (!owned) {
        leaf.output.write(ByteView("k")).await()
        check(leaf.input.readByte().await().getOrThrow() == 0x6b, "borrowed input became unusable")
        leaf.input.close().await()
    }
    leaf.output.close().await()
    println("PASS ${name} terminal abort=${aborting} owned=${owned} releaseFault=${leaf.fail} held-read=Closed(0) premature-end=false")
}

func wrapped(owned: Bool, aborting: Bool, fail: Bool): Unit {
    let dst = Array<Byte>(2, repeat: 0x3f)
    let a = Leaf(fail); let ab = AsyncBufferedReader(AsyncLeaf(a), capacity: 2, leaveOpen: !owned)
    exercise("AsyncBufferedReader", a, dst, { => ab.read(dst).await(); () },
        { => if (aborting) { ab.abort().await() } else { ab.close().await() } }, { => ab.isClosed() }, owned, aborting)
    let b = Leaf(fail); let db = DirectBufferedReader(DirectLeaf(b), capacity: 2, leaveOpen: !owned)
    exercise("DirectBufferedReader", b, dst, { => db.read(dst); () },
        { => if (aborting) { db.abort() } else { db.close() } }, { => db.isClosed() }, owned, aborting)
    let c = Leaf(fail); let at = AsyncUtf8Reader(AsyncLeaf(c), leaveOpen: !owned)
    exercise("AsyncUtf8Reader", c, dst, { => at.readRune().await(); () },
        { => if (aborting) { at.abort().await() } else { at.close().await() } }, { => at.isClosed() }, owned, aborting)
    let d = Leaf(fail); let dt = DirectUtf8Reader(DirectLeaf(d), leaveOpen: !owned)
    exercise("DirectUtf8Reader", d, dst, { => dt.readRune(); () },
        { => if (aborting) { dt.abort() } else { dt.close() } }, { => dt.isClosed() }, owned, aborting)
}

func populated(aborting: Bool): Unit {
    let a = Leaf(true); let ab = AsyncBufferedReader(AsyncLeaf(a), capacity: 2, leaveOpen: false)
    let b = Leaf(true); let db = DirectBufferedReader(DirectLeaf(b), capacity: 2, leaveOpen: false)
    a.output.write(ByteView("ab")).await(); b.output.write(ByteView("cd")).await()
    check(String.fromUtf8(ab.peek().await().toArray()) == "ab" && ab.bufferedBytes == 2 &&
        String.fromUtf8(db.peek().toArray()) == "cd" && db.bufferedBytes == 2, "not populated")
    let ea = try { if (aborting) { ab.abort().await() } else { ab.close().await() }; false }
        catch (e: IllegalStateException) { refEq(e, a.failure) }
    let eb = try { if (aborting) { db.abort() } else { db.close() }; false }
        catch (e: IllegalStateException) { refEq(e, b.failure) }
    check(ea && eb && ab.bufferedBytes == 0 && db.bufferedBytes == 0 && ab.isClosed() && db.isClosed(),
        "populated cache survived a failed lower release")
    a.output.close().await(); b.output.close().await()
    println("PASS populated Async+Direct buffers 2->0 despite lower program failure; abort=${aborting}")
}

main(): Unit {
    spawnScoped {
        for (aborting in [false, true]) {
            wrapped(false, aborting, false); wrapped(true, aborting, false); wrapped(true, aborting, true)
            populated(aborting)
        }
    }.await()
}
