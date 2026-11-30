package oros_consumer

import oros.bytes.ByteView
import oros.io.*

class CombinatorCountingReader <: Reader {
    private let stream: MemoryStream
    var reads: Int64 = 0
    var lastDestination: Option<Array<Byte>> = None

    init(source: ByteView) {
        this.stream = MemoryStream.fromBytes(source)
    }

    public func read(destination: Array<Byte>): Int64 {
        reads++
        lastDestination = Some(destination)
        stream.read(destination)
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
}
