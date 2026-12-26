package oros_sync_example

import oros.bytes.ByteView
import oros.io.*

private func causeSnapshots(native: Bool): Unit {
    let first = IOException(IOErrorKind.Busy, 1)
    let second = IOException(IOErrorKind.Other, 2)
    let supplied: Array<Exception> = [first, second]
    let outer = if (native) {
        IOException(IOErrorKind.InvalidData, 3, nativeStatus: 5, causes: supplied)
    } else {
        IOException(IOErrorKind.InvalidData, "bad data", transferred: 3, causes: supplied)
    }
    supplied[0] = second
    let copy = outer.causes
    require(copy.size == 2 && refEq(copy[0], first) && refEq(copy[1], second), "cause input alias/order")
    copy[1] = first
    let again = outer.causes
    require(again.size == 2 && refEq(again[0], first) && refEq(again[1], second), "cause getter alias/order")
    require(outer.kind == IOErrorKind.InvalidData && outer.transferred == 3, "cause inferred outer error")
}

private func positionedMemory(): Unit {
    let source: Array<Byte> = [0xff, 1, 2, 3, 4, 0xff]
    let stream = MemoryStream.fromBytes(ByteView(source).slice(1, 4))
    require(stream.position == 0 && stream.length == 4 && stream.capacity == 4, "fromBytes layout")
    source[1] = 9
    requireBytes(stream.toArray(), [1, 2, 3, 4], "fromBytes retained input")
    stream.seek(SeekFrom.Begin(1))
    let dst: Array<Byte> = [7, 7, 7, 7, 7]
    require(stream.readAt(2, dst.slice(1, 3)) == 2 && stream.position == 1, "readAt changed cursor/count")
    requireBytes(dst, [7, 3, 4, 7, 7], "readAt outside prefix")
    require(stream.writeAt(2, ByteView([8])) == 1 && stream.position == 1, "writeAt changed cursor/count")
    requireBytes(stream.toArray(), [1, 2, 8, 4], "writeAt outside window")
    requireBytes(source, [0xff, 9, 2, 3, 4, 0xff], "stream write reached source")
    try { stream.readAt(-1, dst); throw IllegalStateException("negative readAt succeeded") }
    catch (_: IllegalArgumentException) {}
    require(stream.position == 1, "negative readAt moved cursor")
    requireBytes(dst, [7, 3, 4, 7, 7], "negative readAt changed destination")
    try { stream.writeAt(-1, ByteView([5])); throw IllegalStateException("negative writeAt succeeded") }
    catch (_: IllegalArgumentException) {}
    require(stream.position == 1 && stream.length == 4, "negative writeAt changed metadata")
    requireBytes(stream.toArray(), [1, 2, 8, 4], "negative writeAt changed contents")
}

private func wrappedReservation(): Unit {
    let queue = ByteQueue(capacity: 8)
    queue.write(ByteView("abcdef"))
    queue.consume(5)
    queue.write(ByteView("ghij"))
    requireBytes(queue.peek().toArray(), [0x66, 0x67, 0x68], "reserve precondition: not wrapped")
    queue.reserve(3)
    require(queue.capacity == 8 && queue.size == 5, "sufficient reserve changed metadata")
    requireBytes(queue.peek().toArray(), [0x66, 0x67, 0x68], "sufficient reserve rearranged first span")
    queue.consume(3)
    requireBytes(queue.peek().toArray(), [0x69, 0x6a], "sufficient reserve rearranged second span")
}

/* Both ends expose *both* finalizers, even when copy sees them as Reader/Writer. */
private class TransferEnd <: Reader & Writer & Flusher & Resource {
    let bytes: MemoryStream
    let refuse: Bool
    var reads: Int64 = 0
    var writes: Int64 = 0
    var closes: Int64 = 0
    var flushes: Int64 = 0

    init(content: String, refuse!: Bool = false) {
        bytes = MemoryStream.fromBytes(ByteView(content))
        this.refuse = refuse
    }
    public func read(dst: Array<Byte>): Int64 {
        reads++
        if (isClosed() || refuse) { throw IOException(IOErrorKind.Closed, 0) }
        bytes.read(dst)
    }
    public func write(src: ByteView): Int64 {
        writes++
        if (isClosed() || refuse) { throw IOException(IOErrorKind.Closed, 0) }
        bytes.write(src)
    }
    public func isClosed(): Bool { closes != 0 }
    public func close(): Unit { closes++ }
    public func flush(): Unit { flushes++ }
}

private func emptyTransfers(): Unit {
    let from = TransferEnd("x")
    let to = TransferEnd("")
    from.close()
    to.close()
    readExact(Array<Byte>(), from: from)
    writeAll(ByteView.empty, to: to)
    require(from.reads == 0 && to.writes == 0, "empty exact transfer reached closed endpoint")
    try { copy(buffer: Array<Byte>(), from: from, to: to); throw IllegalStateException("accepted empty scratch") }
    catch (_: IllegalArgumentException) {}
    require(from.reads == 0 && to.writes == 0 && from.flushes == 0 && to.flushes == 0 &&
        from.closes == 1 && to.closes == 1, "empty scratch touched endpoint")
}

private func copyDoesNotFinalize(defaultBuffer: Bool, readFault: Bool, writeFault: Bool): Unit {
    let from = TransferEnd("ab", refuse: readFault)
    let to = TransferEnd("", refuse: writeFault)
    try {
        let count = if (defaultBuffer) { copy(from, to) }
            else { copy(buffer: Array<Byte>(2, repeat: 0), from: from, to: to) }
        require(!readFault && !writeFault && count == 2, "unexpected copy success/count")
        requireBytes(to.bytes.toArray(), [0x61, 0x62], "copy lost payload")
    } catch (e: CopyException) {
        require((readFault || writeFault) && e.kind == IOErrorKind.Closed && e.writtenBytes == 0 &&
            e.readBytes == (if (readFault) { 0 } else { 2 }), "wrong copy failure")
        require(from.reads == 1 && to.writes == (if (readFault) { 0 } else { 1 }), "wrong failure path")
    }
    require(from.flushes == 0 && from.closes == 0 && to.flushes == 0 && to.closes == 0,
        "copy finalized an endpoint")
}

private class MixedCloseSink <: Writer & Flusher & Resource {
    let drainFailure: Exception
    let releaseFailure: Exception
    let duringWrite: Bool
    var events: String = ""
    init(drainFailure: Exception, releaseFailure: Exception, duringWrite: Bool) {
        this.drainFailure = drainFailure
        this.releaseFailure = releaseFailure
        this.duringWrite = duringWrite
    }
    public func write(src: ByteView): Int64 {
        events += "w"
        if (duringWrite) { throw drainFailure }
        src.size
    }
    public func flush(): Unit { events += "f"; throw drainFailure }
    public func close(): Unit { events += "c"; throw releaseFailure }
    public func isClosed(): Bool { events.endsWith("c") }
}

private func checkMixedClose(resource: Resource, sink: MixedCloseSink, winner: Exception, events: String): Unit {
    var observed = false
    try { resource.close() } catch (e: Exception) {
        require(refEq(e, winner), "close replaced expected original program exception")
        observed = true
    }
    require(observed && resource.isClosed() && sink.events == events, "wrong close order/state")
    resource.close()
    require(sink.events == events, "repeated close repeated cleanup")
}

private func closeMatrix(drain: Exception, release: Exception, winner: Exception): Unit {
    let bufferSink = MixedCloseSink(drain, release, true)
    let buffer = BufferedWriter(bufferSink, capacity: 4, leaveOpen: false)
    buffer.write(ByteView("xy"))
    require(buffer.bufferedBytes == 2 && bufferSink.events == "", "pending bytes not staged")
    checkMixedClose(buffer, bufferSink, winner, "wc")
    require(buffer.bufferedBytes == 0, "failed close kept pending bytes")
    expectIO(IOErrorKind.Closed, 0, { => buffer.writeByte(1) })
    let textSink = MixedCloseSink(drain, release, false)
    let text = Utf8Writer(textSink, leaveOpen: false)
    checkMixedClose(text, textSink, winner, "fc")
    expectIO(IOErrorKind.Closed, 0, { => text.write("z") })
}

private class FailedFill <: Reader {
    let error = IOException(IOErrorKind.InvalidData, 2)
    var calls: Int64 = 0
    public func read(destination: Array<Byte>): Int64 {
        calls++
        if (calls != 1) { return 0 }
        destination[0] = 0
        destination[1] = 255
        throw error
    }
}

private func bufferedRefillBoundary(): Unit {
    let source = FailedFill()
    let input = BufferedReader(source, capacity: 4)
    require(input.readByte() == Some<Byte>(0) && source.calls == 1, "failed refill lost first byte")
    require(input.readByte() == Some<Byte>(255) && source.calls == 1, "buffer hit refilled")
    try { input.readByte(); throw IllegalStateException("missing deferred fill failure") }
    catch (e: IOException) {
        require(e.kind == IOErrorKind.InvalidData && e.transferred == 0 && source.calls == 1, "error progress")
        let causes = e.causes
        require(causes.size == 1 && refEq(causes[0], source.error), "missing original fill failure")
    }
    require(!input.readByte().isSome() && source.calls == 2, "deferred failure repeated or EOF fabricated")
}

func syncContracts(): Unit {
    causeSnapshots(true)
    causeSnapshots(false)
    println("[sync] cause-snapshot constructors=2 input/getter-mutations=isolated kind=explicit causes=ordered-originals")
    positionedMemory()
    println("[sync] fromBytes=isolated-both-ways positioned=read/write cursor=1 guards=intact negative-offsets=rejected")
    wrappedReservation()
    println("[sync] wrapped reserve(3) capacity=8 size=5 spans=fgh,ij")
    emptyTransfers()
    for (defaultBuffer in [false, true]) {
        copyDoesNotFinalize(defaultBuffer, false, false)
        copyDoesNotFinalize(defaultBuffer, true, false)
        copyDoesNotFinalize(defaultBuffer, false, true)
    }
    println("[sync] empty exact/empty scratch endpoint-calls=0 copy=default/scratch success/read-fault/write-fault flush/close=0:0")
    let ioError = IOException(IOErrorKind.Other, 0)
    let first = IndexOutOfBoundsException("bad index")
    let second = IllegalArgumentException("bad argument")
    closeMatrix(ioError, second, second)
    closeMatrix(first, ioError, first)
    closeMatrix(first, second, first)
    println("[sync] close=buffered/text io-program/program-io/program-program first-program-identity closed release-once")
    bufferedRefillBoundary()
    println("[sync] buffered refill=failed-after-two hit=255 deferred=original-cause/T0 next=EOF")
    println("PASS sync-contracts")
}
