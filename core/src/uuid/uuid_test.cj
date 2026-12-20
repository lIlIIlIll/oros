package oros.uuid

import oros.bytes.ByteView
import oros.crypto.SecureRandom

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class UuidTest {
    @TestCase
    func parseStrictCanonicalText(): Unit {
        let text = "01234567-89ab-4def-8123-456789abcdef"
        let parsed = Uuid.parse(text)
        @Expect(parsed.toString(), text)
        let folded = Uuid.parse("01234567-89AB-4DEF-8123-456789ABCDEF")
        @Expect(folded.toString(), text)
        @Expect(folded.hashCode(), parsed.hashCode())
        @Expect(parsed, Uuid.fromBytes(ByteView([0x01u8, 0x23u8, 0x45u8, 0x67u8, 0x89u8, 0xabu8, 0x4du8, 0xefu8,
            0x81u8, 0x23u8, 0x45u8, 0x67u8, 0x89u8, 0xabu8, 0xcdu8, 0xefu8])))
        for (bad in ["", "0123456789ab4def8123456789abcdef", "01234567-89ab-4def-8123-456789abcde",
            "01234567-89ab-4def-8123-456789abcdef0", "01234567+89ab-4def-8123-456789abcdef",
            "01234567-89ab-4def-8123-456789abcdeg", "01234567-89ab-4def-8123-456789abcde ",
            "01234567-89ab-4def-8123-456789abcde\u{0000}"]) {
            let _ = @AssertThrows[IllegalArgumentException](Uuid.parse(bad))
        }
    }

    @TestCase
    func bytesAreNetworkOrderSnapshots(): Unit {
        let input = Array<Byte>(16, repeat: 0u8)
        for (index in 0..16) { input[index] = Byte(index) }
        let value = Uuid.fromBytes(ByteView(input))
        input[0] = 0xffu8
        let first = value.toBytes()
        first[1] = 0xffu8
        @Expect(value.toString(), "00010203-0405-0607-0809-0a0b0c0d0e0f")
        @Expect(value.toBytes()[0], 0u8)
        @Expect(value.toBytes()[1], 1u8)
        for (badSize in [0, 1, 15, 17]) {
            let bad = Array<Byte>(badSize, repeat: 0u8)
            let _ = @AssertThrows[IllegalArgumentException](Uuid.fromBytes(ByteView(bad)))
        }
    }

    @TestCase
    func v4SetsVersionAndVariantBits(): Unit {
        let bytes: Array<Byte> = [0xffu8, 0x00u8, 0xffu8, 0x00u8, 0xffu8, 0x00u8, 0xffu8, 0x00u8,
            0xffu8, 0x00u8, 0xffu8, 0x00u8, 0xffu8, 0x00u8, 0xffu8, 0x00u8]
        let id = Uuid.v4(RecordingRandom(bytes))
        let out = id.toBytes()
        @Expect(out[6] & 0xf0u8, 0x40u8)
        @Expect(out[8] & 0xc0u8, 0x80u8)
        @Expect(out[0], 0xffu8)
        @Expect(out[15], 0x00u8)
    }

    @TestCase
    func badEntropySizeAndFailurePropagate(): Unit {
        let _ = @AssertThrows[IllegalStateException](Uuid.v4(RecordingRandom(Array<Byte>(15, repeat: 0u8))))
        let source = FailingRandom()
        let error = @AssertThrows[IllegalArgumentException](Uuid.v4(source))
        @Expect(refEq(error, source.failure))
    }
}

private class RecordingRandom <: SecureRandom {
    private let bytes: Array<Byte>
    init(bytes: Array<Byte>) { this.bytes = bytes }
    public func randomBytes(size: Int64): Array<Byte> {
        if (size != 16) { throw IllegalStateException("unexpected request") }
        bytes.clone()
    }
}

private class FailingRandom <: SecureRandom {
    let failure = IllegalArgumentException("entropy unavailable")
    public func randomBytes(_: Int64): Array<Byte> {
        throw failure
    }
}
