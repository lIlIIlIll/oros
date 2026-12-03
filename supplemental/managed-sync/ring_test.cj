package oros.io

import oros.bytes.ByteView
import std.unittest.*
import std.unittest.testmacro.*

private func sameRingBacking(lhs: Array<Byte>, rhs: Array<Byte>): Bool {
    unsafe {
        let left = acquireArrayRawData(lhs)
        try {
            let right = acquireArrayRawData(rhs)
            try { left.pointer.toUIntNative() == right.pointer.toUIntNative() }
            finally { releaseArrayRawData(right) }
        } finally { releaseArrayRawData(left) }
    }
}

@Test
func wrappedReserveKeepsBackingUntilGrowth(): Unit {
    let queue = ByteQueue(capacity: 8)
    queue.write(ByteView("abcdef"))
    queue.consume(5)
    queue.write(ByteView("ghij"))
    let original = queue.takeBytesBackingForTest()
    queue.reserve(3)
    if (!sameRingBacking(original, queue.takeBytesBackingForTest())) {
        throw IllegalStateException("sufficient reserve replaced ring backing")
    }
    queue.reserve(4)
    if (sameRingBacking(original, queue.takeBytesBackingForTest())) {
        throw IllegalStateException("growth did not replace ring backing")
    }
}
