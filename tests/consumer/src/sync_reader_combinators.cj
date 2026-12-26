package oros_consumer

import oros.bytes.ByteView
import oros.io.*

class CombinatorCountingReader <: Reader {
    private let stream: MemoryStream
    private let maxChunk: Int64
    var reads: Int64 = 0
    var lastDestination: Option<Array<Byte>> = None

    init(source: ByteView, maxChunk!: Int64 = Int64.Max) {
        this.stream = MemoryStream.fromBytes(source)
        this.maxChunk = maxChunk
    }

    prop position: Int64 { get() { stream.position } }

    public func read(destination: Array<Byte>): Int64 {
        reads++
        lastDestination = Some(destination)
        stream.read(if (destination.size <= maxChunk) { destination } else { destination.slice(0, maxChunk) })
    }

    func append(source: ByteView): Unit {
        stream.write(source)
        ()
    }
}

class CombinatorPartialFaultReader <: Reader {
    var reads: Int64 = 0

    public func read(destination: Array<Byte>): Int64 {
        reads++
        if (reads == 1) {
            destination[0] = 0x70
            throw IOException(IOErrorKind.Other, "partial read", transferred: 1)
        }
        if (reads == 2) {
            destination[0] = 0x71
            return 1
        }
        0
    }
}

class CombinatorRetryFaultReader <: Reader {
    var reads: Int64 = 0

    public func read(destination: Array<Byte>): Int64 {
        reads++
        if (reads == 1) {
            destination[0] = 0x78
            throw IOException(IOErrorKind.Other, "retryable read failure", transferred: 1)
        }
        destination[0] = 0x79
        1
    }
}


func syncReaderCombinators(): Unit {
    let emptyChain = ChainReader<Reader>(Array<Reader>())
    require(emptyChain.read(Array<Byte>(1, repeat: 0)) == 0, "empty chain did not report EOF")

    let retryFault = CombinatorRetryFaultReader()
    let retryTail = CombinatorCountingReader(ByteView("z"))
    let retryInputs: Array<Reader> = [retryFault, retryTail]
    let retryChain = ChainReader<Reader>(retryInputs)
    let retryDestination = Array<Byte>(2, repeat: 0x5a)
    expectIO(IOErrorKind.Other, 1, { => retryChain.read(retryDestination); () })
    require(retryDestination[0] == 0x78 && retryDestination[1] == 0x5a &&
        retryFault.reads == 1 && retryTail.reads == 0,
        "chain did not propagate the current source's exact failure")
    require(retryChain.read(retryDestination) == 1 && retryDestination[0] == 0x79 &&
        retryFault.reads == 2 && retryTail.reads == 0,
        "chain skipped or retried the wrong source after a failure")


    let firstEmpty = CombinatorCountingReader(ByteView.empty)
    let firstData = CombinatorCountingReader(ByteView("a"))
    let emptyRequestChain = ChainReader<CombinatorCountingReader>([firstEmpty, firstData])
    require(emptyRequestChain.read(Array<Byte>(0, repeat: 0)) == 0 && firstEmpty.reads == 0,
        "empty destination incorrectly advanced the chain")
    let oneByte = Array<Byte>(1, repeat: 0)
    require(emptyRequestChain.read(oneByte) == 1 && oneByte[0] == 0x61 && firstEmpty.reads == 1,
        "chain did not skip an EOF source after a non-empty read")

    let retired = CombinatorCountingReader(ByteView.empty)
    let later = CombinatorCountingReader(ByteView("ok"))
    let tail = CombinatorCountingReader(ByteView("!"))
    let replacement = CombinatorCountingReader(ByteView("wrong"))
    let inputs: Array<Reader> = [retired, later, tail]
    let chain = ChainReader<Reader>(inputs)
    inputs[0] = replacement
    let destination = Array<Byte>(3, repeat: 0)
    require(chain.read(destination) == 2 && destination[0] == 0x6f && destination[1] == 0x6b,
        "chain did not retain its copied input references or skip the first EOF")
    require(retired.reads == 1 && replacement.reads == 0 && later.reads == 1 && tail.reads == 0,
        "chain touched the wrong members")
    retired.append(ByteView("late"))
    require(chain.read(destination) == 1 && destination[0] == 0x21,
        "chain revisited a source after its first EOF")
    require(retired.reads == 1 && later.reads == 2 && tail.reads == 1,
        "chain did not permanently advance in order")
    require(chain.read(destination) == 0, "exhausted chain did not report EOF")

    let limitedSource = CombinatorCountingReader(ByteView("abcd"))
    let limited = LimitedReader(limitedSource, 3)
    let prefix = Array<Byte>(2, repeat: 0)
    require(limited.read(prefix) == 2 && prefix[0] == 0x61 && prefix[1] == 0x62 &&
        limited.remainingLimit == 1,
        "limited reader did not account for the direct prefix")
    let finalByte = Array<Byte>(3, repeat: 0x5a)
    require(limited.read(finalByte) == 1 && finalByte[0] == 0x63 &&
        finalByte[1] == 0x5a && finalByte[2] == 0x5a && limited.remainingLimit == 0,
        "limited reader exceeded its final-byte boundary")
    match (limitedSource.lastDestination) {
        case Some(last) => require(last.size == 1, "limit boundary passed an oversized destination below")
        case None => throw IllegalStateException("limited reader did not reach its source")
    }
    require(limited.read(finalByte) == 0 && limitedSource.reads == 2,
        "exhausted limit probed the underlying source")

    let zeroSource = CombinatorCountingReader(ByteView("x"))
    let zeroLimit = LimitedReader(zeroSource, 0)
    require(zeroLimit.read(oneByte) == 0 && zeroLimit.remainingLimit == 0 && zeroSource.reads == 0,
        "zero limit touched the underlying source")

    let invalidLimitSource = CombinatorCountingReader(ByteView("x"))
    try {
        LimitedReader(invalidLimitSource, -1)
        throw IllegalStateException("negative limit was accepted")
    } catch (_: IllegalArgumentException) {}
    require(invalidLimitSource.reads == 0, "invalid limit touched the underlying source")

    let directFaultSource = CombinatorPartialFaultReader()
    let directFaultLimit = LimitedReader(directFaultSource, 2)
    let directFaultTarget = Array<Byte>(2, repeat: 0x5a)
    expectIO(IOErrorKind.Other, 1, { => directFaultLimit.read(directFaultTarget); () })
    require(directFaultTarget[0] == 0x70 && directFaultTarget[1] == 0x5a &&
        directFaultLimit.remainingLimit == 1,
        "direct read failure lost its delivered prefix or remaining allowance")
    let directTail = Array<Byte>(2, repeat: 0x5a)
    require(directFaultLimit.read(directTail) == 1 && directTail[0] == 0x71 &&
        directTail[1] == 0x5a && directFaultLimit.remainingLimit == 0,
        "limited retry did not honor the allowance after a partial failure")

    let boundedFaultSource = CombinatorPartialFaultReader()
    let boundedFaultLimit = LimitedReader(boundedFaultSource, 1)
    let boundedFaultTarget = Array<Byte>(2, repeat: 0x5a)
    expectIO(IOErrorKind.Other, 1, { => boundedFaultLimit.read(boundedFaultTarget); () })
    require(boundedFaultTarget[0] == 0x70 && boundedFaultTarget[1] == 0x5a &&
        boundedFaultLimit.remainingLimit == 0 && boundedFaultSource.reads == 1,
        "bounded-view failure did not preserve its exact prefix or consume the allowance")
    require(boundedFaultLimit.read(boundedFaultTarget) == 0 && boundedFaultSource.reads == 1,
        "exhausted bounded-view limit called the source again")

    syncLimitedBufferOrder()
}

private func syncLimitedBufferOrder(): Unit {
    // One source for all three paths: ASCII, a three-byte rune, another ASCII byte.
    let payload = ByteView([0x61, 0xe4, 0xbd, 0xa0, 0x7a])

    let boundedRaw = CombinatorCountingReader(payload)
    let bounded = LimitedReader(boundedRaw, 3)
    let boundedText = Utf8Reader(BufferedReader(bounded, capacity: 5))
    require(boundedText.readRune() == Some(Rune(0x61)) && boundedRaw.position == 3 &&
        boundedRaw.reads == 1 && boundedRaw.lastDestination.getOrThrow().size == 3,
        "an inner limit did not bound the raw prefetch request")
    expectIO(IOErrorKind.InvalidData, 2, { => boundedText.readRune(); () })
    require(bounded.remainingLimit == 0 && boundedRaw.position == 3 && boundedRaw.reads == 1,
        "a truncated fragment probed or consumed the raw source past its limit")
    let rawTail = Array<Byte>(2, repeat: 0)
    require(boundedRaw.read(rawTail) == 2 && rawTail[0] == 0xa0 && rawTail[1] == 0x7a,
        "the inner limit did not leave the rest of the underlying source untouched")

    let prefetchedRaw = CombinatorCountingReader(payload)
    let prefetched = BufferedReader(prefetchedRaw, capacity: 5)
    let outerLimit = LimitedReader(prefetched, 3)
    // LimitedReader is only a Reader, so text needs an outer BufferedRead adapter.
    let outerText = Utf8Reader(BufferedReader(outerLimit, capacity: 5))
    require(outerText.readRune() == Some(Rune(0x61)) && prefetchedRaw.position == 5 &&
        prefetchedRaw.reads == 1 && prefetchedRaw.lastDestination.getOrThrow().size == 5,
        "an outer limit incorrectly bounded the inner reader's raw prefetch")
    expectIO(IOErrorKind.InvalidData, 2, { => outerText.readRune(); () })
    require(outerLimit.remainingLimit == 0 && prefetchedRaw.position == 5 && prefetchedRaw.reads == 1 &&
        prefetched.bufferedBytes == 2 && prefetched.readByte() == Some(0xa0) &&
        prefetched.readByte() == Some(0x7a) && prefetchedRaw.reads == 1,
        "the outer limit did not preserve the bytes already prefetched past the fragment")

    let shortRaw = CombinatorCountingReader(payload, maxChunk: 2)
    let shortLimit = LimitedReader(shortRaw, 4)
    let shortText = Utf8Reader(BufferedReader(shortLimit, capacity: 5))
    require(shortText.readRune() == Some(Rune(0x61)) && shortRaw.position == 2 && shortRaw.reads == 1 &&
        shortRaw.lastDestination.getOrThrow().size == 4 && shortLimit.remainingLimit == 2,
        "a legal short read was mistaken for the end of the fragment")
    require(shortText.readRune() == Some(Rune(0x4f60)) && shortRaw.position == 4 && shortRaw.reads == 2 &&
        shortRaw.lastDestination.getOrThrow().size == 2 && shortLimit.remainingLimit == 0,
        "the intact rune did not survive a short raw refill inside the limit")
    require(shortText.readRune() == None && shortRaw.position == 4 && shortRaw.reads == 2,
        "the complete fragment probed the raw source after exhausting its limit")
}
