package managed_tools

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*
import oros.time.{Clock, SystemClock}
import std.fs.{File, exists}

func check(ok: Bool, why: String): Unit { if (!ok) { throw IllegalStateException(why) } }

class Counts {
    var flushes = 0
    var closes = 0
    var aborts = 0
    func untouched(): Bool { flushes == 0 && closes == 0 && aborts == 0 }
}

class AsyncEnd <: AsyncReader & AsyncWriter & AsyncResource & AsyncFlusher {
    let counts = Counts()
    let data: AsyncMemoryStream
    let fail: Bool
    init(initial: String, fail: Bool) { data = AsyncMemoryStream.fromBytes(ByteView(initial)); this.fail = fail }
    public prop clock: Clock { get() { data.clock } }
    public func read(dst: Array<Byte>, options!: IOOptions): Operation<Int64> { data.read(dst, options: options) }
    public func write(src: ByteView, options!: IOOptions): Operation<Int64> {
        if (fail) { throw IOException(IOErrorKind.Other, 0) }; data.write(src, options: options)
    }
    public func isClosed(): Bool { counts.closes + counts.aborts > 0 }
    public func close(options!: IOOptions): Operation<Unit> { counts.closes++; throw IllegalStateException("unexpected close") }
    public func abort(): Operation<Unit> { counts.aborts++; throw IllegalStateException("unexpected abort") }
    public func flush(options!: IOOptions): Operation<Unit> { counts.flushes++; throw IllegalStateException("unexpected flush") }
}

class DirectEnd <: DirectReader & DirectWriter & DirectResource & DirectFlusher {
    let counts = Counts()
    let data: DirectMemoryStream
    let fail: Bool
    init(initial: String, fail: Bool) { data = DirectMemoryStream.fromBytes(ByteView(initial)); this.fail = fail }
    public prop clock: Clock { get() { data.clock } }
    public func read(dst: Array<Byte>, options!: IOOptions): Int64 { data.read(dst, options: options) }
    public func write(src: ByteView, options!: IOOptions): Int64 {
        if (fail) { throw IOException(IOErrorKind.Other, 0) }; data.write(src, options: options)
    }
    public func isClosed(): Bool { counts.closes + counts.aborts > 0 }
    public func close(options!: IOOptions): Unit { counts.closes++; throw IllegalStateException("unexpected close") }
    public func abort(): Unit { counts.aborts++; throw IllegalStateException("unexpected abort") }
    public func flush(options!: IOOptions): Unit { counts.flushes++; throw IllegalStateException("unexpected flush") }
}

func copyCase(body: () -> Int64, fail: Bool, sink: () -> Array<Byte>, left: Counts, right: Counts): Unit {
    try { check(body() == 3 && !fail, "unexpected copy success") } catch (e: CopyException) {
        check(fail && e.kind == IOErrorKind.Other && e.readBytes == 3 && e.writtenBytes == 0 &&
            String.fromUtf8(e.pending.toArray()) == "abc", "wrong copy outcome")
    }
    check(String.fromUtf8(sink()) == (if (fail) { "" } else { "abc" }) && left.untouched() && right.untouched(),
        "copy finalized a capability or committed wrong bytes")
}

class Prefix <: DirectReader {
    let error = IOException(IOErrorKind.Other, 2, nativeStatus: 5)
    var calls = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func read(dst: Array<Byte>, options!: IOOptions): Int64 {
        calls++; if (calls > 1) { return 0 }
        ByteView("ab").copyTo(dst); throw error
    }
}

func committedError(): Unit {
    let lower = Prefix(); let reader = DirectBufferedReader(lower, capacity: 4)
    let view = reader.peek(); check(String.fromUtf8(view.toArray()) == "ab", "missing prefetch")
    reader.consume(2)
    let early = CancellationSource(); early.cancel()
    let refused = try { reader.readByte(options: IOOptions(token: early.token)); false }
        catch (e: IOException) { e.kind == IOErrorKind.Cancelled && e.transferred == 0 }
    check(refused && lower.calls == 1, "early stop disturbed deferred E")
    let owner = spawnScoped {
        let expected = try { reader.readByte(); false }
            catch (e: IOException) { e.kind == IOErrorKind.Other && e.transferred == 0 && e.causes.size == 1 &&
                refEq(e.causes[0], lower.error) }
        File.writeTo("pop-returned", [0x31]); expected
    }
    while (!exists("pop-held")) { sleep(Duration.millisecond) }
    owner.requestCancel()
    check(!exists("pop-returned") && lower.calls == 1, "observer escaped before E handoff")
    File.writeTo("pop-stopped", [0x31])
    check(owner.await() && reader.readByte().isNone() && lower.calls == 2, "late stop replaced or replayed E")
    reader.close()
    println("PASS buffered E pre-stop preserved; owner stopped after pop/commit before deferredError returned; original Other(2) cause exactly once")
}

main(): Unit {
    spawnScoped {
        for (capacity in [0, -1]) {
            let rejected = try { pipeAsync(capacity); false } catch (_: IllegalArgumentException) { true }
            check(rejected, "pipeAsync accepted ${capacity}"); println("PASS pipeAsync(${capacity}) rejected")
        }
        for (fail in [false, true]) {
            for (ownBuffer in [false, true]) {
                let a = AsyncEnd("abc", false); let b = AsyncEnd("", fail)
                copyCase({ => if (ownBuffer) { copyAsync(a, b, buffer: Array<Byte>(4, repeat: 0)).await() }
                    else { copyAsync(a, b).await() } }, fail, { => b.data.toArray() }, a.counts, b.counts)
                let c = DirectEnd("abc", false); let d = DirectEnd("", fail)
                copyCase({ => if (ownBuffer) { copyDirect(c, d, buffer: Array<Byte>(4, repeat: 0)) }
                    else { copyDirect(c, d) } }, fail, { => d.data.toArray() }, c.counts, d.counts)
                println("PASS copy Async+Direct failed=${fail} suppliedBuffer=${ownBuffer} both ends flush/close/abort=0")
            }
        }
        committedError()
    }.await()
}
