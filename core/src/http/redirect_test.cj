/* Adapted from Wirestack src/http/redirect_test.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Pure decisions supplement the wire/release cases in connection_test.cj. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import std.unittest.testmacro.*

@When[test]
private func moved(code: UInt16, location: String): Http1ResponseHead {
    Http1ResponseHead(HttpVersion.Http11, code, "", HttpHeaders(entries: [HttpHeader("Location", location)]), Http1BodyFraming.Empty)
}

@When[test]
@Test
class RedirectPolicyTest {
    @TestCase
    func resolvedUriRetainsQueryOnlyAndNormalizesRelativePaths(): Unit {
        let p = HttpRedirectPolicy()
        let origin = HttpOrigin.parse("http://EXAMPLE.test/a/b?q=old")
        let headers = HttpHeaders.builder().add("Authorization", "a").add("Cookie", "c").add("Host", "old").build()
        let req = Http1ClientRequest(HttpMethod("HEAD"), headers: headers)
        for ((location, path) in [("?q=new", "/a/b?q=new"), ("./c/../d", "/a/d"), ("//example.test/x", "/x")]) {
            let (dst, next) = p.nextRequest(origin, req, moved(303, location)).getOrThrow()
            @Expect(origin.sameOrigin(dst) && dst.requestTarget == path)
            @Expect(next.method.value, "HEAD")
            @Expect(next.headers.getFirst("Authorization") == Some("a") && next.headers.contains("Cookie"))
            @Expect(!next.headers.contains("Host"))
        }
    }

    @TestCase
    func lastAllowedHopAndDowngradeRequireExplicitPermission(): Unit {
        let _ = @AssertThrows[IllegalArgumentException](HttpRedirectPolicy(maximumRedirects: -1))
        let _ = @AssertThrows[IllegalArgumentException](HttpRedirectPolicy(maximumRedirects: 101))
        let _ = @AssertThrows[IllegalArgumentException](HttpRedirectPolicy(maximumDrainBytes: -1))
        let origin = HttpOrigin.parse("https://example.test/start")
        let body = Http1MessageBody.bytes(ByteView([1]), ownership: HttpBodyOwnership.Replayable)
        let req = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
        let head = moved(308, "http://example.test/final")
        let lim = @AssertThrows[HttpRedirectException](HttpRedirectPolicy(maximumRedirects: 0).nextRequest(origin, req, head))
        @Expect(match (lim.code) { case TooManyRedirects => true; case _ => false })
        let down = @AssertThrows[HttpRedirectException](HttpRedirectPolicy().nextRequest(origin, req, head))
        @Expect(match (down.code) { case InsecureDowngrade => true; case _ => false })
        let p = HttpRedirectPolicy(maximumRedirects: 100, allowHttpsDowngrade: true)
        let (target, next) = p.nextRequest(origin, req, head, redirectsFollowed: 99).getOrThrow()
        @Expect(!target.isSecure && next.method == req.method && refEq(next.body.getOrThrow(), body))
        let last = @AssertThrows[HttpRedirectException](p.nextRequest(origin, req, head, redirectsFollowed: 100))
        @Expect(match (last.code) { case TooManyRedirects => true; case _ => false })
        @Expect(p.nextRequest(origin, req, moved(304, "/other")).isNone())
    }
}
