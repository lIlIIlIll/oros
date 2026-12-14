package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.http.h2.Http2DataClaim
@When[test]
import oros.io.{IOErrorKind, IOException}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func receiveBodyKeepsTheWholeFrameClaimThroughAPartialRead(): Unit {
    let body = Http2ReceivedBody()
    let first = ReceiveBodyTestClaim(5)
    let second = ReceiveBodyTestClaim(3)
    let paddingOnly = ReceiveBodyTestClaim(2)
    body.append(ByteView([2u8, b'a', b'b', 0u8, 0u8]).slice(1, 2), Some(first))
    body.append(ByteView("cde"), Some(second))
    body.append(ByteView.empty, Some(paddingOnly))
    let target = [b'?', b'?', b'?']
    body.consume(target, 1)
    @Expect(target, [b'a', b'?', b'?'])
    @Expect(body.length == 4 && first.retained == 5 && second.retained == 3 && paddingOnly.retained == 0)
    body.consume(target, 2)
    @Expect(target, [b'b', b'c', b'?'])
    @Expect(body.length == 2 && first.releases == 1 && second.releases == 0)
    body.clear()
    body.clear()
    @Expect(body.length == 0 && first.releases == 1 && second.releases == 1 && paddingOnly.releases == 1)
}

@When[test]
@Test
func aFullBodySegmentQueueDoesNotTakeARefusedFrameClaim(): Unit {
    let body = Http2ReceivedBody()
    let payload = ByteView("x")
    for (_ in 0..256) { body.append(payload, None) }
    let waiting = ReceiveBodyTestClaim(1)
    let failure = @AssertThrows[IOException](body.append(ByteView("y"), Some(waiting)))
    @Expect(failure.kind == IOErrorKind.LimitExceeded && waiting.retained == 1)
    let target = [0u8]
    body.consume(target, 1)
    @Expect(target, [b'x'])
    body.append(ByteView("y"), Some(waiting))
    let suffix = Array<Byte>(256, repeat: 0u8)
    body.consume(suffix, suffix.size)
    @Expect(suffix, Array<Byte>(256, { index => if (index == 255) { b'y' } else { b'x' } }))
    @Expect(waiting.releases == 1 && body.isEmpty)
}

@When[test]
private class ReceiveBodyTestClaim <: Http2DataClaim {
    var retained: Int64
    var releases = 0
    init(bytes: Int64) { retained = bytes }

    public func release(): Unit {
        retained = 0
        releases++
    }
}
