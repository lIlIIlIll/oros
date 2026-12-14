/*
 * URL behavior vectors from Wirestack src/http/websocket_url_test.cj,
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; THIRD_PARTY_NOTICES.md).
 */
package oros.http

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class WebSocketUrlContractTest {
    @TestCase
    func urlRetainsCanonicalAuthorityAndWrittenTargets(): Unit {
        for ((value, scheme, host, port, explicitPort, authority, target) in [
            ("WS://EXAMPLE.TEST", "ws", "example.test", 80, false, "example.test", "/"),
            ("Wss://Example.Test?x=%2f", "wss", "example.test", 443, false, "example.test", "/?x=%2f"),
            ("ws://192.0.2.1:00080/a%2Fb?q=%23", "ws", "192.0.2.1", 80, true, "192.0.2.1:80", "/a%2Fb?q=%23"),
            ("wss://[2001:DB8::1]:443/path?", "wss", "2001:db8::1", 443, true, "[2001:db8::1]:443", "/path?"),
            ("ws://[::1]:65535/", "ws", "::1", 65535, true, "[::1]:65535", "/"),
            ("wss://[::ffff:192.0.2.1]/?a=b", "wss", "::ffff:192.0.2.1", 443, false, "[::ffff:192.0.2.1]", "/?a=b")
        ]) {
            let parsed = WebSocketUrl.parse(value)
            @Expect(parsed.scheme, scheme)
            @Expect(parsed.host, host)
            @Expect(parsed.port, port)
            @Expect(parsed.explicitPort, explicitPort)
            @Expect(parsed.authority, authority)
            @Expect(parsed.requestTarget, target)
            @Expect(parsed.toString(), "${scheme}://${authority}${target}")
        }
        let ipv6 = WebSocketUrl.parse("wss://[2001:0DB8:0:0::0001]:00443/path?")
        @Expect(ipv6.host, "2001:0db8:0:0::0001")
        @Expect(ipv6.authority, "[2001:0db8:0:0::0001]:443")
        @Expect(ipv6.origin.authority, "[2001:0DB8:0:0::0001]")
    }

    @TestCase
    func invalidWebSocketOriginsFailAtTheWebSocketEntryPoint(): Unit {
        for (value in ["", "example.test/a", "ws:/example.test", "http://example.test/", "https://example.test/",
            "ftp://example.test/", "ws:///", "ws://user@example.test/", "wss://user:secret@example.test/",
            "ws://example.test/#fragment", "ws://example.test/#", "ws://example.test/a b", "ws://example.test/a\\b",
            "ws://example.test/a\n", "ws://example.test/é", "ws://example.test/%", "ws://example.test/%0",
            "ws://example.test/%GG", "ws://bad_label/", "ws://exa%6dple.test/", "ws://127.01.0.1/", "ws://256.0.0.1/",
            "ws://example.test:0/", "ws://example.test:65536/", "ws://example.test:-1/", "ws://example.test:/",
            "ws://2001:db8::1/", "ws://[::1/", "ws://[::1]suffix/", "ws://[2001::db8::1]/", "ws://[fe80::1%25eth0]/",
            "ws://example.test:000080/", "ws://192.0.2.1./", "wss://[::ffff:192.0.2.1.]/", "wss://[vA.future:part]/"]) {
            requireInvalidWebSocketOrigin(value)
        }
    }

    @TestCase
    func originalWebSocketSizeLimitDoesNotCountProjectedSchemeBytes(): Unit {
        for (scheme in ["ws", "wss"]) {
            let prefix = "${scheme}://example.test/"
            let pathTail = "a" * (8192 - prefix.size)
            let value = prefix + pathTail
            @Expect(WebSocketUrl.parse(value).requestTarget, "/" + pathTail)
            requireInvalidWebSocketOrigin(value + "a")
        }
    }

    @TestCase
    func ordinaryHttpStillRefusesWebSocketSchemes(): Unit {
        for (url in ["ws://example.test/socket", "wss://example.test/socket"]) {
            @AssertThrows[HttpAssemblyException](HttpOrigin.parse(url))
        }
        @Expect(HttpOrigin.parse("https://example.test/socket").port, 443)
    }

    @TestCase
    func targetOctetsKeepValidEscapesAndRefuseUnsafeRawBytes(): Unit {
        let hex = "0123456789ABCDEF"
        for (octet in 0..256) {
            let encoded = "%" + String.fromUtf8([hex[octet / 16], hex[octet % 16]])
            for (scheme in ["ws", "wss"]) {
                let prefix = "${scheme}://example.test"
                let target = "/${encoded}?q=${encoded}"
                @Expect(WebSocketUrl.parse(prefix + target).requestTarget, target)
                if (octet < 128) {
                    let raw = String.fromUtf8([UInt8(octet)])
                    let url = prefix + "/" + raw
                    let refused = octet <= 32 || octet == 34 || octet == 35 || octet == 37 || octet == 60 ||
                        octet == 62 || octet == 91 || octet == 92 || octet == 93 || octet == 94 || octet == 96 ||
                        octet == 123 || octet == 124 || octet == 125 || octet == 127
                    if (refused) { requireInvalidWebSocketOrigin(url) }
                    else { @Expect(WebSocketUrl.parse(url).requestTarget, "/" + raw) }
                }
            }
        }
    }

    @TestCase
    func canonicalAuthorityIsUsedForDirectAndForwardHandshake(): Unit {
        let url = WebSocketUrl.parse("ws://EXAMPLE.test:00080/a%2Fb?q=%23")
        let request = WebSocketHandshakeRequest(url)
        let direct = handshakeHead(request, "test-key")
        let forward = handshakeHead(request, "test-key", forwarding: Some(Http1ProxyRequest(true, None)))
        @Expect(direct.startsWith("GET /a%2Fb?q=%23 HTTP/1.1\r\nHost: example.test:80\r\n"))
        @Expect(forward.startsWith("GET http://example.test:80/a%2Fb?q=%23 HTTP/1.1\r\nHost: example.test:80\r\n"))
        @Expect(handshakeHead(WebSocketHandshakeRequest(url.origin), "test-key").contains("\r\nHost: EXAMPLE.test\r\n"))
    }
}

@When[test]
private func requireInvalidWebSocketOrigin(value: String): Unit {
    let error = @AssertThrows[HttpAssemblyException](WebSocketUrl.parse(value))
    @Expect(if (let HttpAssemblyErrorCode.InvalidOrigin <- error.code) { true } else { false })
}
