package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* Covers the UnixEndpoint cases in Wirestack src/net/package_test.cj and
 * src/internal/transport/network_error_test.cj at d496a242 (Apache-2.0). */
@When[test]
@Test
class UnixEndpointTest {
    @TestCase
    func unixEndpointFormsAreDistinctAndOwned(): Unit {
        let raw = [0xaau8, 0x78u8, 0x00u8, 0xffu8, 0x00u8, 0xbbu8]
        let named = UnixEndpoint.abstractName(ByteView(raw).slice(1, 4))
        raw[1] = 0u8
        let copy = named.name.toArray()
        copy[2] = 0u8
        @Expect(named.name.toArray(), [0x78u8, 0x00u8, 0xffu8, 0x00u8])
        @Expect(named == UnixEndpoint.abstractName(ByteView([0x78u8, 0x00u8, 0xffu8, 0x00u8])))
        @Expect(named != UnixEndpoint.abstractName(ByteView([0x78u8, 0x00u8, 0xffu8])))
        let path = UnixEndpoint.pathname("test/.././x")
        @Expect(path.name.toArray(), "test/.././x".toArray())
        @Expect(path != UnixEndpoint.abstractName(path.name))
        @Expect(path != UnixEndpoint.pathname("x"))
        @Expect(UnixEndpoint.unnamed() != UnixEndpoint.abstractName(ByteView([0u8])))
        @Expect(UnixEndpoint.unnamed().name.size, 0)
    }

    @TestCase
    func unixEndpointLimitsCountBytesAndOnlyPathnamesRejectNul(): Unit {
        let longest = String.fromUtf8(Array<Byte>(107, repeat: 0x61u8))
        @Expect(UnixEndpoint.pathname(longest).name.size, 107)
        @Expect(UnixEndpoint.abstractName(ByteView(Array<Byte>(107, repeat: 0xffu8))).name.size, 107)
        let _ = @AssertThrows[IllegalArgumentException](UnixEndpoint.pathname(longest + "é"))
        let _ = @AssertThrows[IllegalArgumentException](UnixEndpoint.pathname(""))
        let _ = @AssertThrows[IllegalArgumentException](UnixEndpoint.pathname("a\u{0}b"))
        let _ = @AssertThrows[IllegalArgumentException](UnixEndpoint.abstractName(ByteView.empty))
        let _ = @AssertThrows[IllegalArgumentException](
            UnixEndpoint.abstractName(ByteView(Array<Byte>(108, repeat: 0u8))))
        @Expect(UnixEndpoint.abstractName(ByteView([0u8])).name[0], 0u8)
    }
}
