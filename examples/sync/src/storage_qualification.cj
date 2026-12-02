package oros_sync_example

import oros.bytes.{ByteBuffer, ByteView}
import oros.io.*

/*
 * P1-01a / P1-03: `peek` view lifetime (interfaces.md 3.14) and growth
 * allocation failure for the two real containers, `ByteBuffer` and
 * `MemoryStream`.
 *
 * The growth half is an explicit mode, so running the example normally never
 * forks a helper or reads the environment:
 *
 *   main storage-growth control|capped bytebuffer|memorystream
 *
 * The caller owns the memory bound: it starts each process with `cjHeapSize`
 * (128MB for `control`, 8MB for `capped`) under its own address-space limit.
 * Both modes use identical seed, source and request sizes, so `control` proves
 * the same calls succeed while `capped` proves the allocator refuses them.
 * A refusal must stay the language's `OutOfMemoryError`; it is never reported
 * as an `IOException`, and a failed instance is recovered in place, not
 * replaced by a fresh one.
 */

private let StorageMegabyte: Int64 = 1024 * 1024
private let StorageSeedBytes: Int64 = StorageMegabyte
private let StorageSourceBytes: Int64 = 2 * StorageMegabyte
private let StorageRequest: Int64 = 16 * StorageMegabyte
private let StorageModes: Array<String> = ["control", "capped"]
private let StorageContainers: Array<String> = ["bytebuffer", "memorystream"]

private func storageSeed(value: Byte): Array<Byte> {
    let bytes = Array<Byte>(StorageSeedBytes, repeat: value)
    bytes[0] = 0x61
    bytes[StorageSeedBytes - 1] = 0x7a
    bytes
}

/* One marker byte for the in-place recovery write; built before any growth. */
private func storageMarker(): Array<Byte> {
    let marker = Array<Byte>(1, repeat: 0x21)
    marker
}

/*
 * Runs one growth call. `true` means it succeeded, so the caller can require
 * that outcome in `control` mode and the opposite in `capped` mode. An
 * allocation failure reported as `IOException`, or as any other `Error`, is a
 * contract violation and fails here instead of being counted as a refusal.
 */
private func storageGrew(api: String, body: () -> Unit): Bool {
    var grew = false
    try {
        body()
        grew = true
    } catch (e: IOException) {
        throw IllegalStateException("${api}: allocation failure was reported as IOException")
    } catch (e: OutOfMemoryError) {
        println("[storage] refusal step=${api} error=OutOfMemoryError")
        grew = false
    } catch (e: Error) {
        throw IllegalStateException("${api}: allocation failure was a different Error")
    }
    grew
}

/*
 * `ByteBuffer.append`. The source is built before the call and its ends are
 * marked, so a caught failure can only come from the growth allocation, not
 * from the fixture wrapping the input. After a refusal the same buffer
 * recovers through `consume(1)` + a one-byte `append`, which compacts inside
 * the capacity it already owns.
 */
private func byteBufferAppend(mode: String, seed: Array<Byte>): Bool {
    let capped = mode == "capped"
    let source = Array<Byte>(StorageSourceBytes, repeat: 0x2f)
    source[0] = 0x62
    source[StorageSourceBytes - 1] = 0x79
    let sourceView = ByteView(source)
    let marker = ByteView(storageMarker())

    let buffer = ByteBuffer()
    buffer.append(ByteView(seed))
    let lengthBefore = buffer.length
    let capacityBefore = buffer.capacity
    let headBefore = buffer.view()[0]
    let tailBefore = buffer.view()[lengthBefore - 1]
    let grew = storageGrew("bytebuffer append", { => buffer.append(sourceView); () })
    if (grew) {
        require(!capped, "storage: capped bytebuffer append unexpectedly succeeded")
        require(buffer.length == lengthBefore + StorageSourceBytes,
            "storage: successful append length")
        require(buffer.view()[lengthBefore] == 0x62 &&
            buffer.view()[buffer.length - 1] == 0x79,
            "storage: successful append content")
    } else {
        require(capped, "storage: control bytebuffer append was refused")
        require(buffer.length == lengthBefore && buffer.capacity == capacityBefore,
            "storage: failed append changed length or capacity")
        require(buffer.view()[0] == headBefore &&
            buffer.view()[lengthBefore - 1] == tailBefore,
            "storage: failed append lost stored bytes")
    }

    /* Recovery on the instance that just failed (or just grew). */
    let accepted = buffer.length
    let acceptedTail = buffer.view()[accepted - 1]
    buffer.consume(1)
    buffer.append(marker)
    require(buffer.length == accepted,
        "storage: bytebuffer unusable after the append outcome")
    require(buffer.view()[accepted - 2] == acceptedTail &&
        buffer.view()[accepted - 1] == 0x21,
        "storage: bytebuffer recovery lost the stored tail")
    grew
}

/*
 * `ByteBuffer.reserve` with one explicit 16MB request, far below any 1GB
 * bound. On refusal length and capacity are unchanged and the stored bytes are
 * still readable; the same buffer then compacts to accept one more byte.
 */
private func byteBufferReserve(mode: String, seed: Array<Byte>): Bool {
    let capped = mode == "capped"
    let marker = ByteView(storageMarker())
    let buffer = ByteBuffer()
    buffer.append(ByteView(seed))
    let lengthBefore = buffer.length
    let capacityBefore = buffer.capacity
    let headBefore = buffer.view()[0]
    let tailBefore = buffer.view()[lengthBefore - 1]
    let grew = storageGrew("bytebuffer reserve", { => buffer.reserve(StorageRequest); () })
    if (grew) {
        require(!capped, "storage: capped bytebuffer reserve unexpectedly succeeded")
        require(buffer.capacity >= StorageRequest && buffer.length == lengthBefore,
            "storage: successful reserve state")
    } else {
        require(capped, "storage: control bytebuffer reserve was refused")
        require(buffer.length == lengthBefore && buffer.capacity == capacityBefore,
            "storage: failed reserve changed length or capacity")
        require(buffer.view()[0] == headBefore &&
            buffer.view()[lengthBefore - 1] == tailBefore,
            "storage: failed reserve lost stored bytes")
    }

    let accepted = buffer.length
    let acceptedTail = buffer.view()[accepted - 1]
    buffer.consume(1)
    buffer.append(marker)
    require(buffer.length == accepted &&
        buffer.view()[accepted - 2] == acceptedTail &&
        buffer.view()[accepted - 1] == 0x21,
        "storage: bytebuffer unusable after the reserve outcome")
    grew
}

/* Reads the first and last stored byte through one-byte destinations. */
private func storageEnds(stream: MemoryStream, length: Int64, probe: Array<Byte>): Unit {
    require(stream.readAt(0, probe) == 1 && probe[0] == 0x61,
        "storage: memorystream lost its first byte")
    require(stream.readAt(length - 1, probe) == 1 && probe[0] == 0x7a,
        "storage: memorystream lost its last byte")
}

/*
 * `MemoryStream.ensureCapacity` with one explicit 16MB request. On refusal
 * length, position and capacity are unchanged; the same stream then writes one
 * byte inside its existing capacity and reads it back.
 */
private func memoryStreamEnsure(mode: String, seed: Array<Byte>): Bool {
    let capped = mode == "capped"
    let marker = ByteView(storageMarker())
    let probe = Array<Byte>(1, repeat: 0)
    let stream = MemoryStream.fromBytes(ByteView(seed))
    let lengthBefore = stream.length
    let positionBefore = stream.position
    let capacityBefore = stream.capacity
    let grew = storageGrew("memorystream ensureCapacity",
        { => stream.ensureCapacity(StorageRequest); () })
    if (grew) {
        require(!capped, "storage: capped memorystream ensureCapacity unexpectedly succeeded")
        require(stream.capacity >= StorageRequest && stream.length == lengthBefore &&
            stream.position == positionBefore, "storage: successful ensureCapacity state")
    } else {
        require(capped, "storage: control memorystream ensureCapacity was refused")
        require(stream.length == lengthBefore && stream.position == positionBefore &&
            stream.capacity == capacityBefore,
            "storage: failed ensureCapacity changed length, position or capacity")
        storageEnds(stream, lengthBefore, probe)
    }

    /* Recovery on the same stream: overwrite byte 0 without growing. */
    require(stream.write(marker) == 1 && stream.length == lengthBefore &&
        stream.position == 1, "storage: memorystream unusable after ensureCapacity outcome")
    require(stream.readAt(0, probe) == 1 && probe[0] == 0x21,
        "storage: memorystream recovery did not write byte 0")
    grew
}

/*
 * The implicit growth inside `MemoryStream.write`: seek to the 16MB request
 * offset, then write one byte. On refusal length and position are unchanged
 * and capacity did not grow; the same stream then writes at offset 0.
 */
private func memoryStreamWrite(mode: String, seed: Array<Byte>): Bool {
    let capped = mode == "capped"
    let marker = ByteView(storageMarker())
    let probe = Array<Byte>(1, repeat: 0)
    let stream = MemoryStream.fromBytes(ByteView(seed))
    stream.seek(SeekFrom.Begin(StorageRequest))
    let lengthBefore = stream.length
    let positionBefore = stream.position
    let capacityBefore = stream.capacity
    let grew = storageGrew("memorystream write growth", { => stream.write(marker); () })
    if (grew) {
        require(!capped, "storage: capped memorystream write unexpectedly succeeded")
        require(stream.length == StorageRequest + 1 &&
            stream.position == StorageRequest + 1,
            "storage: successful write state")
        require(stream.readAt(StorageRequest, probe) == 1 && probe[0] == 0x21,
            "storage: successful write content")
    } else {
        require(capped, "storage: control memorystream write was refused")
        require(stream.length == lengthBefore && stream.position == positionBefore &&
            stream.capacity == capacityBefore,
            "storage: failed write changed length, position or capacity")
        storageEnds(stream, lengthBefore, probe)
    }

    /* Recovery on the same stream: write at offset 0, no growth needed. */
    let accepted = stream.length
    stream.seek(SeekFrom.Begin(0))
    require(stream.write(marker) == 1 && stream.length == accepted,
        "storage: memorystream unusable after the write outcome")
    require(stream.readAt(0, probe) == 1 && probe[0] == 0x21,
        "storage: memorystream recovery did not write byte 0")
    grew
}

/*
 * Explicit entry for the qualification gate. It runs only the selected
 * container in the selected mode and prints one summary line with the value
 * actually observed; the memory bound belongs to the caller.
 */
func storageGrowth(mode: String, container: String): Int64 {
    if (mode != "control" && mode != "capped") {
        println("storage-growth: unknown mode ${mode}")
        return 2
    }
    if (container != "bytebuffer" && container != "memorystream") {
        println("storage-growth: unknown container ${container}")
        return 2
    }
    let seed = storageSeed(0x2e)
    var result = ""
    match (container) {
        case "bytebuffer" =>
            let append = byteBufferAppend(mode, seed)
            let reserve = byteBufferReserve(mode, seed)
            require(append == reserve,
                "storage: bytebuffer APIs disagreed on the growth outcome")
            result = if (append) { "ok" } else { "OutOfMemoryError" }
        case _ =>
            let ensure = memoryStreamEnsure(mode, seed)
            let write = memoryStreamWrite(mode, seed)
            require(ensure == write,
                "storage: memorystream APIs disagreed on the growth outcome")
            result = if (ensure) { "ok" } else { "OutOfMemoryError" }
    }
    require(result == if (mode == "control") { "ok" } else { "OutOfMemoryError" },
        "storage: ${mode} ${container} result was ${result}, not the mode's outcome")
    println("[storage] growth container=${container} expectation=${mode} result=${result}")
    0
}

/*
 * interfaces.md 3.14: non-invalidating operations leave the view describing
 * the same region, and `toArray` is an independent snapshot. Where a snapshot
 * is asserted independent, the shared region is really overwritten afterwards
 * (or the snapshot itself is mutated) instead of only moving a cursor. After
 * a real mutation only a fresh `peek` is asserted; no stale view is required
 * to change or to throw.
 */
func storagePeekLifetime(): Unit {
    /* MemoryStream: overwrite the shared region through `write`. */
    let stream = MemoryStream.fromBytes(ByteView("abcdef"))
    let view = stream.peek()
    require(view.size == 6 && view[0] == 0x61 && view[5] == 0x66,
        "storage: memorystream peek")
    require(stream.position == 0 && stream.length == 6,
        "storage: memorystream queries moved state")
    require(stream.read(Array<Byte>(0, repeat: 0)) == 0, "storage: empty read")
    require(stream.write(ByteView.empty) == 0, "storage: empty write")
    stream.consume(0)
    stream.ensureCapacity(stream.capacity)
    require(view.size == 6 && view[0] == 0x61 && view[5] == 0x66,
        "storage: view changed across non-invalidating operations")
    let snapshot = stream.toArray()
    stream.seek(SeekFrom.Begin(0))
    require(stream.write(ByteView([0x58, 0x59])) == 2, "storage: overwrite prefix")
    require(snapshot.size == 6 && snapshot[0] == 0x61 && snapshot[1] == 0x62,
        "storage: memorystream snapshot followed a real overwrite")
    stream.seek(SeekFrom.Begin(0))
    let fresh = stream.peek()
    require(fresh.size == 6 && fresh[0] == 0x58 && fresh[1] == 0x59 && fresh[2] == 0x63,
        "storage: memorystream fresh peek after overwrite")

    /* ByteQueue: reuse the freed slots physically after consuming a prefix. */
    let queue = ByteQueue(capacity: 4)
    queue.write(ByteView("abcd"))
    let queued = queue.peek()
    let queuedSnapshot = queue.toArray()
    queue.consume(0)
    queue.reserve(0)
    require(queue.size == 4 && queued.size == 4 && queued[3] == 0x64,
        "storage: queue view across non-invalidating operations")
    queue.consume(2)
    queue.write(ByteView("ef"))
    require(queuedSnapshot.size == 4 && queuedSnapshot[0] == 0x61 &&
        queuedSnapshot[3] == 0x64, "storage: queue snapshot changed after slot reuse")
    let firstRun = queue.peek()
    require(firstRun.size == 2 && firstRun[0] == 0x63 && firstRun[1] == 0x64,
        "storage: queue contiguous run")
    queue.consume(2)
    let secondRun = queue.peek()
    require(secondRun.size == 2 && secondRun[0] == 0x65 && secondRun[1] == 0x66,
        "storage: queue second run")

    /* BytesReader: mutate the caller-owned array the view shares. */
    let data: Array<Byte> = [0x68, 0x65, 0x6c, 0x6c, 0x6f]
    let reader = BytesReader(ByteView(data))
    let readView = reader.peek()
    let readSnapshot = readView.toArray()
    reader.consume(0)
    require(reader.peek().size == 5 && readView.size == 5,
        "storage: bytesreader no-op consume")
    data[0] = 0x48
    require(readSnapshot.size == 5 && readSnapshot[0] == 0x68,
        "storage: bytesreader snapshot followed a real overwrite")
    reader.consume(2)
    let tail = reader.peek()
    require(tail.size == 3 && tail[0] == 0x6c && tail[2] == 0x6f,
        "storage: bytesreader fresh peek")

    /* BufferedReader: snapshot is an independent copy of the buffered run. */
    let buffered = BufferedReader(BytesReader(ByteView("abcdef")), capacity: 4)
    let bufferedView = buffered.peek()
    require(bufferedView.size == 4 && buffered.bufferedBytes == 4 &&
        buffered.position == 0, "storage: buffered peek and queries")
    require(buffered.read(Array<Byte>(0, repeat: 0)) == 0, "storage: buffered empty read")
    buffered.consume(0)
    let bufferedSnapshot = bufferedView.toArray()
    require(bufferedView.size == 4 && bufferedView[0] == 0x61,
        "storage: buffered view across non-invalidating operations")
    bufferedSnapshot[0] = 0x21
    require(bufferedView[0] == 0x61, "storage: buffered snapshot aliases the view")
    buffered.consume(1)
    let bufferedFresh = buffered.peek()
    require(bufferedFresh.size == 3 && bufferedFresh[0] == 0x62 && bufferedFresh[2] == 0x64,
        "storage: buffered fresh peek")

    /* ByteBuffer: snapshot copy is independent of the storage it came from. */
    let buffer = ByteBuffer()
    buffer.append(ByteView("wxyz"))
    let bufferView = buffer.view()
    buffer.reserve(buffer.length)
    require(bufferView.size == 4 && bufferView[0] == 0x77,
        "storage: bytebuffer view across a no-op reserve")
    let bufferSnapshot = buffer.toArray()
    bufferSnapshot[0] = 0x21
    require(buffer.view()[0] == 0x77,
        "storage: bytebuffer snapshot aliases the storage")
    buffer.consume(1)
    let bufferFresh = buffer.view()
    require(bufferFresh.size == 3 && bufferFresh[0] == 0x78 && bufferFresh[2] == 0x7a,
        "storage: bytebuffer fresh view")

    println("[storage] peek containers=memorystream,bytequeue,bytesreader," +
        "bufferedreader,bytebuffer non-invalidating=queries,no-ops snapshot=independent")
}
