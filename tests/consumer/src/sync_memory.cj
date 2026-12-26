package oros_consumer

import oros.bytes.ByteView
import oros.io.*

func syncMemoryZeroCapacity(): Unit {
    let stream = MemoryStream()
    require(stream.capacity == 0 && stream.length == 0 && stream.position == 0,
        "zero-capacity stream allocated backing capacity")
    let emptyCopy = MemoryStream.fromBytes(ByteView.empty)
    require(emptyCopy.capacity == 0 && emptyCopy.length == 0,
        "empty fromBytes allocated backing capacity")
    let emptyClone = stream.clone()
    require(emptyClone.capacity == 0 && emptyClone.length == 0 && emptyClone.position == 0,
        "empty clone allocated backing capacity")
    let exactStream = MemoryStream.fromBytes(ByteView("fit"))
    let exactStreamBytes = exactStream.takeBytes()
    require(exactStreamBytes.size == 3 && exactStreamBytes[0] == 0x66 &&
        exactStreamBytes[1] == 0x69 && exactStreamBytes[2] == 0x74 &&
        exactStream.capacity == 0 && exactStream.length == 0,
        "exact-fit stream takeBytes changed content or retained storage")
    exactStream.write(ByteView("!"))
    require(exactStream.length == 1 && exactStreamBytes[2] == 0x74,
        "exact-fit stream regrowth changed transferred bytes")


    stream.ensureCapacity(3)
    require(stream.capacity >= 3 && stream.length == 0,
        "stream did not grow from zero on ensureCapacity")
    stream.write(ByteView("a"))
    let returned = stream.takeBytes()
    require(returned.size == 1 && returned[0] == 0x61 && stream.capacity == 0 &&
        stream.length == 0 && stream.position == 0,
        "stream takeBytes did not transfer content and reset capacity")
    stream.write(ByteView("b"))
    require(stream.capacity > 0 && stream.length == 1 && returned[0] == 0x61,
        "stream did not regrow independently after takeBytes")

    let queue = ByteQueue()
    require(queue.capacity == 0 && queue.size == 0 && queue.peek().size == 0,
        "zero-capacity queue allocated backing capacity")
    queue.reserve(0)
    queue.consume(0)
    require(queue.capacity == 0, "zero reservation grew the queue")
    queue.reserve(1)
    require(queue.capacity >= 1, "queue did not grow from zero on reserve")
    queue.write(ByteView("ab"))
    let queued = queue.takeBytes()
    require(queued.size == 2 && queued[0] == 0x61 && queued[1] == 0x62 &&
        queue.size == 0 && queue.capacity == 0,
        "queue takeBytes did not reset capacity")
    queue.consume(0)
    queue.write(ByteView("z"))
    require(queue.capacity > 0 && queue.size == 1 && queue.peek()[0] == 0x7a,
        "queue did not regrow after takeBytes")
    let retainedCapacity = queue.capacity
    queue.clear()
    require(queue.size == 0 && queue.capacity == retainedCapacity,
        "queue clear did not retain capacity")
    let emptyQueueBytes = queue.takeBytes()
    require(emptyQueueBytes.size == 0 && queue.capacity == 0,
        "empty queue takeBytes did not reset capacity")
    queue.consume(0)
    let exactQueue = ByteQueue(capacity: 2)
    exactQueue.write(ByteView("xy"))
    let exactQueueBytes = exactQueue.takeBytes()
    require(exactQueueBytes.size == 2 && exactQueueBytes[0] == 0x78 &&
        exactQueueBytes[1] == 0x79 && exactQueue.capacity == 0,
        "exact-fit queue takeBytes changed content or retained storage")

    let wrappedQueue = ByteQueue(capacity: 4)
    wrappedQueue.write(ByteView("abcd"))
    wrappedQueue.consume(2)
    wrappedQueue.write(ByteView("ef"))
    let wrappedBytes = wrappedQueue.takeBytes()
    require(wrappedBytes.size == 4 && wrappedBytes[0] == 0x63 &&
        wrappedBytes[1] == 0x64 && wrappedBytes[2] == 0x65 &&
        wrappedBytes[3] == 0x66 && wrappedQueue.capacity == 0,
        "wrapped queue takeBytes did not compact FIFO order")
}
