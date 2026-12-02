package oros_http_core_example

import oros.bytes.{ByteView, compare}
import oros.concurrent.spawnScoped
import oros.http.{Http1BodyReader, Http1ResponseHeadParser, HttpMethod}
import oros.io.DirectBytesReader

main(): Int64 {
    let parser = Http1ResponseHeadParser(HttpMethod("GET"))
    if (parser.feed("HTTP/1.1 200 O".toArray()).isSome()) { return 1 }
    let response = parser.feed("K\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nab".toArray()).getOrThrow()
    let rest = DirectBytesReader(ByteView("c\r\n0\r\n\r\nNEXT"))
    let body = Http1BodyReader(response.head.framing, rest, prefetched: ByteView(response.remaining))
    let count = spawnScoped {
        let one = Array<Byte>(1, repeat: 0)
        for (b in "abc".toArray()) {
            if (body.read(one) != 1 || one[0] != b) { return -1 }
        }
        body.read(one)
    }.await()
    if (response.head.status != 200 || count != 0 || !body.isReusable || body.bodyBytesRead != 3 ||
        compare(body.messageRemainder, ByteView("NEXT")) != EQ) { return 1 }
    println("PASS http-core")
    return 0
}
