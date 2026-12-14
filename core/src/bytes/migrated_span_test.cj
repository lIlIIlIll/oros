// Ported from Wirestack src/internal/transport/byte_span_test.cj, d496a242 (Apache-2.0).
// Offset is deliberately not public: compare the exact aliased range and its neighbours.
package oros.bytes

import std.unittest.*
import std.unittest.testmacro.*

@Test
class MigratedSpanTest {
    @TestCase
    func defaultsCoverWholeArrayAndEmptyArray(): Unit {
        let bytes: Array<Byte> = [0, 2, 255]
        let view = ByteView(bytes)
        @Expect(view.size, 3)
        @Expect(view.toArray(), bytes)
        @Expect(view.byteAt(0), Some(0u8))
        let empty = ByteView(Array<Byte>())
        @Expect(empty.size, 0)
        @Expect(empty.byteAt(0), None<Byte>)
    }

    @TestCase
    func sliceAndAdvanceKeepTheOriginalArray(): Unit {
        let bytes: Array<Byte> = [10, 20, 30, 40]
        let span = ByteView(bytes).slice(1, 3)
        let middle = span.slice(1, 1)
        let suffix = span.slice(2, span.size - 2)
        @Expect(middle.size, 1)
        @Expect(middle[0], 30u8)
        @Expect(suffix.size, 1)
        bytes[2] = 99; bytes[3] = 77
        @Expect(middle[0], 99u8)
        @Expect(suffix[0], 77u8)
        @Expect(middle.byteAt(1), None<Byte>)
    }

    @TestCase
    func mutableViewWritesThroughAndConvertsWithoutCopying(): Unit {
        let bytes: Array<Byte> = [1, 2, 3, 4]
        let target = bytes.slice(1, 2).slice(1, 1)
        let source = ByteView(target)
        target[0] = 9
        @Expect(bytes, [1u8, 2u8, 9u8, 4u8])
        @Expect(source.size, 1)
        @Expect(source[0], 9u8)
        bytes[2] = 0
        @Expect(source[0], 0u8)
    }

    @TestCase
    func permitsBoundaryEmptyRanges(): Unit {
        let bytes: Array<Byte> = [1, 2]
        let end = ByteView(bytes).slice(2, 0)
        @Expect(end.size, 0)
        @Expect(end.byteAt(0), None<Byte>)
        end.copyTo(bytes, destinationOffset: 2)
        let last = ByteView(bytes.slice(1, 1)).slice(1, 0)
        @Expect(last.toArray().isEmpty())
        @Expect(bytes, [1u8, 2u8])
    }

    @TestCase
    func rejectsEveryOutOfRangeShape(): Unit {
        let bytes: Array<Byte> = [1, 2, 3]
        let span = ByteView(bytes)
        for ((at, count) in [(-1i64, 1i64), (0, -1), (4, 0), (2, 2), (-1, 0), (3, 1), (1, Int64.Max)]) {
            let _ = @AssertThrows[IndexOutOfBoundsException](span.slice(at, count))
        }
        // A writable destination uses std Array slicing, not a second Span API.
        for ((at, count) in [(3i64, 1i64), (-1, 0), (4, 0)]) {
            let _ = @AssertThrows[Exception](bytes.slice(at, count))
        }
        let _ = @AssertThrows[IndexOutOfBoundsException](span.slice(1, 1).slice(1, 1))
        @Expect(bytes, [1u8, 2u8, 3u8])
    }
}
