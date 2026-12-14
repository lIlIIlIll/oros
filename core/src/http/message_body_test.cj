package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{DirectBytesReader, IOOptions}
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http1MessageBodyTest {
    @TestCase
    func bodyOwnedSnapshotReplaysWithIndependentOffsets(): Unit {
        let input = "[hello]".toArray()
        let selected = ByteView(input).slice(1, 5)
        let body = Http1MessageBody.snapshot(selected)
        let borrowed = Http1MessageBody.bytes(selected)
        input[1] = b'X'

        let first = body.open()
        let second = body.open()
        let prefix = Array<Byte>(2, repeat: 0)
        let tail = Array<Byte>(3, repeat: 0)
        let entire = Array<Byte>(5, repeat: 0)

        @Expect(body.length, Some(5))
        match (body.ownership) {
            case HttpBodyOwnership.Replayable => ()
            case HttpBodyOwnership.OneShot => @Fail("a stable snapshot must be replayable")
        }
        @Expect(borrowed.length, Some(5))
        @Expect(borrowed.open().read(entire, options: IOOptions()), 5)
        @Expect(entire, "Xello".toArray())
        let borrowError = @AssertThrows[HttpAssemblyException](borrowed.open())
        @Expect(borrowError.code == HttpAssemblyErrorCode.OneShotBodyReused)
        @Expect(first.read(prefix, options: IOOptions()), 2)
        @Expect(prefix, "he".toArray())
        @Expect(second.read(entire, options: IOOptions()), 5)
        @Expect(entire, "hello".toArray())
        @Expect(first.read(tail, options: IOOptions()), 3)
        @Expect(tail, "llo".toArray())
        @Expect(first.read(prefix, options: IOOptions()), 0)
        @Expect(second.read(prefix, options: IOOptions()), 0)
    }

    @TestCase
    func emptyAndUtf8BodiesMeasureBytes(): Unit {
        let emptyBody = Http1MessageBody.bytes(ByteView.empty)
        @Expect(emptyBody.length, Some(0))
        let nonempty = Array<Byte>(1, repeat: 0)
        @Expect(emptyBody.open().read(nonempty, options: IOOptions()), 0)

        let text = Http1MessageBody.bytes(ByteView("仓颉"))
        @Expect(text.length, Some(6))
        let source = text.open()
        let bytes = Array<Byte>(6, repeat: 0)
        @Expect(source.read(bytes[0..2], options: IOOptions()), 2)
        @Expect(source.read(bytes[2..6], options: IOOptions()), 4)
        @Expect(bytes, "仓颉".toArray())
        @Expect(source.read(nonempty, options: IOOptions()), 0)
    }

    @TestCase
    func snapshotsKeepEmptyAndUtf8ByteLengths(): Unit {
        let empty = Http1MessageBody.snapshot(ByteView.empty)
        let text = Http1MessageBody.snapshot(ByteView("仓颉"))
        let sentinel = Array<Byte>(1, repeat: 0xff)
        @Expect(empty.length, Some(0))
        @Expect(text.length, Some(6))
        for (_ in 0..2) {
            @Expect(empty.open().read(sentinel, options: IOOptions()), 0)
            @Expect(sentinel[0], 0xffu8)
            let source = text.open()
            let bytes = Array<Byte>(6, repeat: 0)
            @Expect(source.read(bytes[0..2], options: IOOptions()), 2)
            @Expect(source.read(bytes[2..6], options: IOOptions()), 4)
            @Expect(bytes, "仓颉".toArray())
            @Expect(source.read(sentinel, options: IOOptions()), 0)
        }
    }

    @TestCase
    func oneShotClaimRejectsBeforeReenteringTheOpener(): Unit {
        let opened = AtomicInt64(0)
        let body = Http1MessageBody(Some(3), { =>
            let _ = opened.fetchAdd(1)
            DirectBytesReader(ByteView("one"))
        })
        let source = body.open()
        let bytes = Array<Byte>(3, repeat: 0)
        @Expect(source.read(bytes, options: IOOptions()), 3)
        @Expect(bytes, "one".toArray())
        @Expect(source.read(bytes, options: IOOptions()), 0)
        let error = @AssertThrows[HttpAssemblyException](body.open())
        @Expect(error.code == HttpAssemblyErrorCode.OneShotBodyReused)
        @Expect(opened.load(), 1)
    }
}
