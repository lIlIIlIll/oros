/* Adapted from Wirestack src/http/package_test.cj, d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). Use the Oros HTTP origin and model without a URL facade. */
package oros.http

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class HttpModelTest {
    @TestCase
    func methodSupportsStandardAndExtensionTokens(): Unit {
        @Expect(HttpMethod("GET").value, "GET")
        @Expect(HttpMethod("PURGE").toString(), "PURGE")
        @Expect(HttpMethod("GET"), HttpMethod("GET"))
        let _ = @AssertThrows[IllegalArgumentException](HttpMethod("GET /admin"))
    }

    @TestCase
    func headersPreserveOrderAndMultipleValues(): Unit {
        let fields = HttpHeaders.builder().add("Set-Cookie", "a=1").add("set-cookie", "b=2")
            .add("Content-Type", "text/plain").build()
        @Expect(fields.size, 3)
        @Expect(fields.contains("CONTENT-TYPE"))
        @Expect(fields.getFirst("SET-cookie"), Some("a=1"))
        @Expect(fields.getAll("set-cookie"), ["a=1", "b=2"])
        let entries = fields.entries
        @Expect(entries[0].name, "Set-Cookie")
        @Expect(entries[1].name, "set-cookie")
    }

    @TestCase
    func builderSetAndRemoveUseCaseInsensitiveNames(): Unit {
        let builder = HttpHeaders.builder().add("Cache-Control", "private").add("cache-control", "no-store")
        let original = builder.build()
        let fields = builder.set("CACHE-CONTROL", "max-age=0").add("X-Remove", "yes").remove("x-remove").build()
        @Expect(fields.getAll("cache-control"), ["max-age=0"])
        @Expect(!fields.contains("X-REMOVE"))
        @Expect(original.getAll("cache-control"), ["private", "no-store"])
    }

    @TestCase
    func rejectsInjectionAndInvalidNames(): Unit {
        for ((name, value) in [("Bad Name", "value"), ("X-Test", "safe\r\nInjected: yes"),
            ("X-Test", "nul\u{0000}value")]) {
            let _ = @AssertThrows[IllegalArgumentException](HttpHeader(name, value))
        }
    }

    @TestCase
    func enforcesCountLineAndTotalLimits(): Unit {
        let two = [HttpHeader("A", "1"), HttpHeader("B", "2")]
        let _ = @AssertThrows[IllegalArgumentException](HttpHeaders(entries: two, limits: HttpLimits(maxHeaderCount: 1)))
        let _ = @AssertThrows[IllegalArgumentException](HttpHeaders(entries: [HttpHeader("Long", "value")],
            limits: HttpLimits(maxHeaderLineBytes: 8)))
        let _ = @AssertThrows[IllegalArgumentException](HttpHeaders(entries: two,
            limits: HttpLimits(maxHeaderLineBytes: 8, maxHeaderBytes: 10)))
        @Expect(HttpHeaders(entries: two, limits: HttpLimits(maxHeaderLineBytes: 6, maxHeaderBytes: 12)).size, 2)
    }

    @TestCase
    func urlPreservesExplicitPortPathAndQuery(): Unit {
        let origin = HttpOrigin.parse("http://Example.com:8080/a%20b?q=one%2Ftwo")
        @Expect(origin.port, 8080)
        @Expect(origin.explicitPort)
        @Expect(origin.authority, "Example.com:8080")
        @Expect(origin.requestTarget, "/a%20b?q=one%2Ftwo")
        @Expect(origin.sameOrigin(HttpOrigin.parse("http://example.com:8080/")))
    }

    @TestCase
    func urlRequiresBracketedIpv6AndKeepsQueryOnlyTargetValid(): Unit {
        let origin = HttpOrigin.parse("https://[2001:DB8::1]:8443?ready=yes")
        @Expect(origin.endpointHost, "2001:DB8::1")
        @Expect(origin.authority, "[2001:DB8::1]:8443")
        @Expect(origin.requestTarget, "/?ready=yes")
        let _ = @AssertThrows[HttpAssemblyException](HttpOrigin.parse("https://2001:db8::1/"))
    }
}
