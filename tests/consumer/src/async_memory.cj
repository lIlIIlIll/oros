package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.*

func asyncMemory(): Unit {
    memoryReaderStopsBeforeTransfer()
    memoryReaderOverlappingDestination()
    memoryStreamKeepsPositionAndStorage()
    byteQueueKeepsContiguousPeek()
}

private func memoryReaderStopsBeforeTransfer(): Unit {
    let source: Array<Byte> = [97, 98, 99]
    let async = AsyncBytesReader(ByteView(source))
    let direct = DirectBytesReader(ByteView(source))
    let expired = IOOptions(deadline: Some(async.clock.now() - Duration.second))
    let cancelled = CancellationSource()
    cancelled.cancel()
    let both = IOOptions(token: cancelled.token, deadline: expired.deadline)
    let destination: Array<Byte> = [90, 90]

    let pending = async.read(destination, options: expired)
    require(pending.isCompleted, "memory timeout was not decided inline")
    expectIO(IOErrorKind.TimedOut, 0, { => pending.await(); () })
    expectIO(IOErrorKind.Cancelled, 0, { => direct.read(destination, options: both); () })
    require(destination[0] == 90 && destination[1] == 90 &&
        async.position().await() == 0 && direct.position() == 0, "early stop changed bytes or the cursor")
    require(async.read([], options: both).await() == 0 && direct.read([], options: both) == 0,
        "healthy empty memory reads observed a stop")

    let other = ManualClock()
    var foreignRejected = false
    try {
        async.read([], options: IOOptions(deadline: Some(other.now())))
    } catch (_: IllegalArgumentException) { foreignRejected = true }
    require(foreignRejected, "foreign deadline did not fail at the call boundary")

    source[0] = 120
    let got = async.read(destination)
    require(got.isCompleted, "memory read started background work")
    got.requestCancel()
    require(got.await() == 2 && got.await() == 2 && destination[0] == 120 && destination[1] == 98 &&
        async.position().await() == 2, "late cancel or repeat wait changed committed data")
    require(direct.readByte().getOrThrow() == 120, "BytesReader copied the source view")

    let invalid = async.seek(SeekFrom.Current(-3))
    var rangeRejected = false
    try { invalid.await() } catch (_: IllegalArgumentException) { rangeRejected = true }
    require(rangeRejected && async.position().await() == 2, "dynamic range error was not stable and atomic")

    let entered = Latch()
    let proceed = Latch()
    let owner = spawnScoped {
        entered.open()
        proceed.wait()
        expectIO(IOErrorKind.Cancelled, 0, { => async.readByte().await(); () })
        expectIO(IOErrorKind.Cancelled, 0, { => direct.readByte(); () })
    }
    try {
        entered.wait()
        owner.requestCancel()
    } finally { proceed.open() }
    owner.await()
    require(async.readByte().await().getOrThrow() == 99 && direct.readByte().getOrThrow() == 98,
        "owner stop consumed input or leaked into unrelated operations")
    require(direct.seek(SeekFrom.Begin(9)) == 9 && direct.read(destination) == 0,
        "byte reader did not return EOF past the end")
}

private func memoryReaderOverlappingDestination(): Unit {
    let left: Array<Byte> = [97, 98, 99, 100, 101, 102]
    let right = left.clone()
    let async = AsyncBytesReader(ByteView(left))
    let direct = DirectBytesReader(ByteView(right))
    require(async.readAt(0, left.slice(1, 4)).await() == 4 && direct.readAt(0, right.slice(1, 4)) == 4,
        "overlapping read transferred the wrong length")
    for (bytes in [left, right]) {
        require(String.fromUtf8(bytes) == "aabcdf", "overlapping read was not a memmove of the original prefix")
    }
    require(async.position().await() == 0 && direct.position() == 0, "overlapping positioned read moved the cursor")
}

private func memoryStreamKeepsPositionAndStorage(): Unit {
    let source: Array<Byte> = [97, 98, 99]
    let async = AsyncMemoryStream.fromBytes(ByteView(source))
    let direct = DirectMemoryStream.fromBytes(ByteView(source))
    source[0] = 90

    require(async.seek(SeekFrom.Begin(1)).await() == 1 && direct.seek(SeekFrom.Begin(1)) == 1, "seek")
    async.writeByte(88).await()
    direct.writeByte(88)
    require(async.writeAt(4, ByteView([33])).await() == 1 && direct.writeAt(4, ByteView([33])) == 1,
        "positioned write count")
    require(async.position().await() == 2 && direct.position() == 2 &&
        async.length().await() == 5 && direct.length() == 5, "positioned write changed the cursor or length")

    let readback: Array<Byte> = [90, 90, 90]
    require(async.readAt(3, readback).await() == 2 && readback[0] == 0 && readback[1] == 33 && readback[2] == 90,
        "positioned read changed the suffix outside its exact prefix")
    let copy = direct.clone()
    direct.setLength(1)
    direct.setLength(5)
    let shrunk = direct.takeBytes()
    require(shrunk[0] == 97 && shrunk[1] == 0 && shrunk[4] == 0 && direct.capacity == 0 && direct.position() == 0,
        "truncated bytes reappeared or takeBytes retained the old storage")
    let original = async.takeBytes()
    require(original[0] == 97 && original[1] == 88 && original[2] == 99 && original[3] == 0 && original[4] == 33 &&
        copy.toArray()[4] == 33 && copy.position() == 2 && async.capacity == 0 && async.length().await() == 0,
        "clone/snapshot or exact storage transfer lost content")
}

private func byteQueueKeepsContiguousPeek(): Unit {
    let async = AsyncByteQueue(capacity: 4)
    let direct = DirectByteQueue(capacity: 4)
    async.write(ByteView([97, 98, 99])).await()
    direct.write(ByteView([97, 98, 99]))
    async.consume(2)
    direct.consume(2)
    async.write(ByteView([100, 101])).await()
    direct.write(ByteView([100, 101]))
    let view = async.peek().await()
    require(view.size == 2 && view[0] == 99 && view[1] == 100 && direct.peek().size == 2,
        "queue peek crossed the ring boundary")
    expectIO(IOErrorKind.LimitExceeded, 0, { => async.reserve(Int64.Max) })
    expectIO(IOErrorKind.LimitExceeded, 0, { => direct.reserve(Int64.Max) })
    require(async.capacity == 4 && direct.capacity == 4 && async.size == 3 && direct.size == 3,
        "overflowing reservation changed the queue")
    async.reserve(0)
    async.consume(0)
    direct.reserve(0)
    direct.consume(0)
    require(view[0] == 99 && view[1] == 100 && direct.peek()[1] == 100,
        "no-op storage calls invalidated the exposed prefix")
    var crossingRejected = false
    try { async.consume(3) } catch (_: IllegalArgumentException) { crossingRejected = true }
    require(crossingRejected && async.size == 3, "consume crossed the exposed interval")
    let destination: Array<Byte> = [90, 90, 90, 90]
    require(async.read(destination).await() == 3 && destination[0] == 99 && destination[1] == 100 && destination[2] == 101 &&
        destination[3] == 90 && async.size == 0, "async read did not span the ring or overwrote the tail")
    let popped = direct.takeBytes()
    require(popped.size == 3 && popped[0] == 99 && popped[1] == 100 && popped[2] == 101 &&
        direct.size == 0 && direct.capacity == 0 && direct.readByte().isNone(), "direct transfer did not restore an empty queue")
    direct.writeByte(122)
    require(direct.readByte().getOrThrow() == 122 && popped[0] == 99 && popped[2] == 101,
        "queue reuse modified the transferred array")
}
