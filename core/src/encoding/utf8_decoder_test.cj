package oros.encoding

import oros.bytes.ByteView
import std.unittest.*
import std.unittest.testmacro.*

@Test
func replacementSplits(): Unit {
    let cases: Array<(ByteView, String)> = [(ByteView("A中\u{1f642}Z"), "A中\u{1f642}Z"),
        (ByteView([0xe1u8, 0x80, b'a']), "\u{fffd}\u{fffd}a"),
        (ByteView([0xedu8, 0xa0, 0x80]), "\u{fffd}\u{fffd}\u{fffd}"),
        (ByteView([0xf4u8, 0x90]), "\u{fffd}\u{fffd}")]
    for ((bytes, expected) in cases) {
        let decoder = Utf8ReplacementDecoder()
        for (i in 0..=bytes.size) {
            let start = decoder.feed(bytes.slice(0, i))
            @Expect(decoder.feed(ByteView.empty), "")
            let end = decoder.feed(bytes.slice(i, bytes.size - i))
            @Expect(start + end + decoder.finish(), expected)
        }
        let output = StringBuilder()
        for (i in 0..bytes.size) { output.append(decoder.feed(bytes.slice(i, 1))) }
        @Expect(output.toString() + decoder.finish(), expected)
    }
}

@Test
func asciiAroundSplitScalarsAndMalformedBytes(): Unit {
    let decoder = Utf8ReplacementDecoder()
    let start = decoder.feed(ByteView([b'a', 0, 0x7f, 0xf0]))
    @Expect(decoder.feed(ByteView([0x9fu8, 0x99])), "")
    @Expect(decoder.feed(ByteView([0x82u8, b'z', 0xff, b'!'])), "\u{1f642}z\u{fffd}!")
    @Expect(start, "a\u{0}\u{7f}")
    @Expect(decoder.finish(), "")
}

@Test
func replacementOwnsOnlyTail(): Unit {
    let decoder = Utf8ReplacementDecoder()
    let input: Array<Byte> = [0xe4, 0xb8]
    @Expect(decoder.feed(ByteView(input)), "")
    input[0] = 0
    @Expect(decoder.feed(ByteView([0xadu8, b'Z'])), "中Z")
    @Expect(decoder.feed(ByteView("中").slice(0, 2)), "")
    @Expect(decoder.finish(), "\u{fffd}")
    @Expect(decoder.finish(), "")
    @Expect(decoder.feed(ByteView("new")), "new")
    let limit = Int64(UInt32.Max)
    @Expect(checkedOutputSize(limit - 4, 4), limit)
    @ExpectThrows[IllegalArgumentException](checkedOutputSize(limit - 2, 3))
}
