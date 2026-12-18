package oros.text

import oros.bytes.ByteView
import std.unittest.*
import std.unittest.testmacro.*

@Test
func scanOnlyVisibleBytes(): Unit {
    let bytes = ByteView("xA中\u{1f642}Z").slice(1, 9)
    for (end in [1, 2, 3]) {
        match (scanUtf8(bytes.slice(0, end), from: 1)) {
            case Utf8Step.NeedMore => ()
            case _ => @Expect(false)
        }
    }
    var offset: Int64 = 0
    for (expected in "A中\u{1f642}Z".runes()) {
        match (scanUtf8(bytes, from: offset)) {
            case Utf8Step.Scalar(value, width) =>
                @Expect(value, expected)
                offset += width
            case _ => @Expect(false)
        }
    }
    @Expect(offset, bytes.size)
    @ExpectThrows[IndexOutOfBoundsException](scanUtf8(bytes, from: -1))
    @ExpectThrows[IndexOutOfBoundsException](scanUtf8(bytes, from: bytes.size + 1))
}

@Test
func rejectBeforeExpectedWidth(): Unit {
    let cases: Array<(Array<Byte>, Int64)> = [([0x80], 1), ([0xc0], 1), ([0xe1, 0x61], 3),
        ([0xe1, 0x80, 0x61], 3), ([0xed, 0xa0], 3), ([0xf4, 0x90], 4), ([0xf0, 0x80], 4)]
    for ((input, required) in cases) {
        match (scanUtf8(ByteView(input))) {
            case Utf8Step.Invalid(width) => @Expect(width, required)
            case _ => @Expect(false)
        }
    }
}
