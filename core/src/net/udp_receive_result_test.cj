/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/net/package_test.cj. Preserve both the original length and the prefix. */
package oros.net

import oros.bytes.ByteView
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

@Test
func udpResultSnapshotsOnlyTheBorrowedSlice(): Unit {
    let peer = IPSocketAddress("192.0.2.1", 53)
    let source: Array<Byte> = [0, 1, 2, 3, 4]
    let result = UdpReceiveResult(Datagram(peer, 3, 4), ByteView(source).slice(1, 3))
    source[1] = 9
    @Expect(result.payload.toArray(), [1u8, 2u8, 3u8])
    @Expect(result.datagram.truncated && result.datagram.source == peer)
    @AssertThrows[IllegalArgumentException](UdpReceiveResult(result.datagram, ByteView(source)))
    @AssertThrows[IllegalArgumentException](UdpReceiveResult.takeOwnership(result.datagram, [1u8, 2u8]))
    let owned = UdpReceiveResult.takeOwnership(result.datagram, source)
    @Expect(owned.payload.toArray(), [0u8, 9u8, 2u8])
}

@Test
func udpResultChecksOriginalIpv4LengthEvenForEmptyPrefixes(): Unit {
    let peer = IPSocketAddress("192.0.2.1", 53)
    let maximum = Array<Byte>(65507, repeat: 7)
    let full = UdpReceiveResult(Datagram(peer, 65507, 65507), ByteView(maximum))
    @Expect(full.payload.size == 65507 && full.payload[65506] == 7)
    @AssertThrows[IllegalArgumentException](UdpReceiveResult(Datagram(peer, 65508, 65508),
        ByteView(Array<Byte>(65508, repeat: 0))))
    let tooLarge = Datagram(peer, 0, 65508)
    @AssertThrows[IllegalArgumentException](UdpReceiveResult(tooLarge, ByteView.empty))
    @AssertThrows[IllegalArgumentException](UdpReceiveResult.takeOwnership(tooLarge, []))
    let empty = UdpReceiveResult.takeOwnership(Datagram(peer, 0, 0), [])
    let truncated = UdpReceiveResult.takeOwnership(Datagram(peer, 0, 1), [])
    @Expect(!empty.datagram.truncated && truncated.datagram.truncated)
    @Expect(empty.payload.size == 0 && truncated.payload.size == 0)
    let v6 = Datagram(IPSocketAddress("2001:db8::1", 53), 1, 65527)
    let received = UdpReceiveResult.takeOwnership(v6, [42u8, 3u8])
    @Expect(received.datagram.truncated && received.datagram.datagramBytes == 65527)
    @Expect(received.payload.toArray(), [42u8])
}
