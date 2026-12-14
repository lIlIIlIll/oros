package oros.http.gzip

@When[test]
import oros.http.{Http1ClientRequest, HttpHeaders, HttpLimits, HttpMethod}
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func gzipOfferAndDecodedViewRespectTheWrappedHeaderBudget(): Unit {
    let two = HttpLimits(maxHeaderCount: 2)
    let first = HttpHeaders.builder().add("x-kept", "1").build()
    let get = Http1ClientRequest(HttpMethod("GET"), headers: first)
    let accepted = gzipOffer(get, two)
    @Expect(accepted.headers.getAll("accept-encoding"), ["gzip"])
    @Expect(accepted.headers.getFirst("x-kept"), Some("1"))
    @Expect(!get.headers.contains("accept-encoding"))
    let _ = @AssertThrows[IllegalArgumentException](gzipOffer(get, HttpLimits(maxHeaderCount: 1)))
    let supplied = HttpHeaders.builder().add("AcCePt-EnCoDiNg", "identity").add("Accept-Encoding", "br").build()
    let custom = Http1ClientRequest(HttpMethod("GET"), headers: supplied)
    @Expect(gzipOffer(custom, two).headers.getAll("accept-encoding"), ["identity", "br"])
    let builder = HttpHeaders.builder(limits: HttpLimits(maxHeaderCount: 102))
    for (i in 0..101) { builder.add("x-repeat", i.toString()) }
    let wire = builder.add("etag", "validator").build()
    let decoded = gzipDecodedHeaders(wire, HttpLimits(maxHeaderCount: 101))
    @Expect(decoded.getAll("x-repeat").size, 101)
    @Expect(decoded.getAll("x-repeat")[100], "100")
    let _ = @AssertThrows[IllegalArgumentException](gzipDecodedHeaders(wire, HttpLimits(maxHeaderCount: 100)))
    @Expect(!decoded.contains("etag") && wire.contains("etag"))
}

@When[test]
@Test
func gzipAddsAnOfferWithoutReapplyingTheDefaultCountLimit(): Unit {
    let limits = HttpLimits(maxHeaderCount: 102)
    let fields = HttpHeaders.builder(limits: limits)
    for (index in 0..101) { fields.add("x-${index}", index.toString()) }
    let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
    let sent = gzipOffer(request, limits)
    @Expect(sent.headers.getAll("accept-encoding"), ["gzip"])
    @Expect(sent.headers.getFirst("x-0"), Some("0"))
    @Expect(sent.headers.getFirst("x-100"), Some("100"))
    @Expect(!request.headers.contains("accept-encoding"))
}
