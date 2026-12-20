package oros.hash

import oros.bytes.ByteView

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class HashCrcTest {
    @TestCase
    func crc32KeepsIeeeVectors(): Unit {
        var ieee = Crc32()
        @Expect(ieee.value, 0u32)
        ieee.update(ByteView("123456789"))
        @Expect(ieee.value, 0xcbf43926u32)
        var abc = Crc32()
        abc.update(ByteView("abc"))
        @Expect(abc.value, 0x352441c2u32)
    }

    @TestCase
    func crc32cMatchesCastagnoliVectors(): Unit {
        var c = Crc32c()
        @Expect(c.value, 0u32)
        c.update(ByteView("123456789"))
        @Expect(c.value, 0xe3069283u32)
        var hello = Crc32c()
        hello.update(ByteView("abc"))
        @Expect(hello.value, 0x364b3fb7u32)
        var hw = Crc32c()
        hw.update(ByteView("hello world"))
        @Expect(hw.value, 0xc99465aau32)
    }

    @TestCase
    func crc32cStreamsAndResets(): Unit {
        var c = Crc32c()
        let digits = ByteView("123456789")
        for (index in 0..digits.size) { c.update(digits[index]) }
        @Expect(c.value, 0xe3069283u32)
        @Expect(c.value, 0xe3069283u32)
        var snap = c
        c.update(ByteView("x"))
        @Expect(snap.value, 0xe3069283u32)
        snap.reset()
        @Expect(snap.value, 0u32)
        snap.update(ByteView("hello world"))
        @Expect(snap.value, 0xc99465aau32)
    }
}
