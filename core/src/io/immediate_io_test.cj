package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func memoryQueueRefusesSameSlotUntilRetired(): Unit {
    let async = AsyncByteQueue(capacity: 2)
    let direct = DirectByteQueue(capacity: 2)
    async.writeByte(97).await()
    direct.writeByte(97)
    let rejected: Array<Byte> = [90]

    async.holdSlotForTest({ =>
        let read = async.read(rejected)
        if (!read.isCompleted) { throw IllegalStateException("Async Busy was not decided inline") }
        expectMemoryBusy({ => read.await(); () })
        expectMemoryBusy({ => async.clear() })
        if (async.read([]).await() != 0 || async.size != 1 || async.capacity != 2) {
            throw IllegalStateException("Async empty read or a pure query contended for the slot")
        }
    })
    direct.holdSlotForTest({ =>
        expectMemoryBusy({ => direct.read(rejected); () })
        expectMemoryBusy({ => direct.writeByte(98) })
        expectMemoryBusy({ => direct.takeBytes(); () })
        if (direct.write(ByteView.empty) != 0 || direct.size != 1 || direct.capacity != 2) {
            throw IllegalStateException("Direct empty write or a pure query contended for the slot")
        }
    })
    if (rejected[0] != 90 || async.readByte().await().getOrThrow() != 97 || direct.readByte().getOrThrow() != 97 ||
        async.readByte().await().isSome() || direct.readByte().isSome()) {
        throw IllegalStateException("Busy changed a borrowed byte or prevented re-admission")
    }
}

@When[test]
private func expectMemoryBusy(body: () -> Unit): Unit {
    try { body() } catch (error: IOException) {
        if (error.kind == IOErrorKind.Busy && error.transferred == 0) { return }
        throw error
    }
    throw IllegalStateException("Contending memory operation did not report Busy(0)")
}

@When[test]
private class ShortSyncCopySink <: Writer {
    let collected = MemoryStream()
    public func write(source: ByteView): Int64 {
        if (collected.length == 0) { return collected.write(source.slice(0, 2)) }
        collected.write(source.slice(0, 1))
        throw IOException(IOErrorKind.Other, 1)
    }
}

@When[test]
@Test
func defaultSyncCopyReportsPendingAndRemainingDoesNotSeek(): Unit {
    let input = BytesReader(ByteView("zabcde"))
    input.seek(SeekFrom.Begin(1))
    if (remaining(input) != 5 || input.position != 1) {
        throw IllegalStateException("remaining changed the shared cursor or measured total length")
    }
    let sink = ShortSyncCopySink()
    try { copy(input, sink); throw IllegalStateException("Expected copy failure") }
    catch (error: CopyException) {
        if (error.kind != IOErrorKind.Other || error.transferred != 3 || error.writtenBytes != 3 ||
            error.readBytes != 5 || String.fromUtf8(error.pending.toArray()) != "de" ||
            String.fromUtf8(sink.collected.toArray()) != "abc" || remaining(input) != 0) { throw error }
    }
    input.seek(SeekFrom.Begin(9))
    if (remaining(input) != 0 || input.position != 9) {
        throw IllegalStateException("remaining rewound the cursor after EOF")
    }
}
