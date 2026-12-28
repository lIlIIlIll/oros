package oros_bytes_example

import oros.bytes.{ByteBuffer, ByteView}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func requireBytes(actual: Array<Byte>, expected: Array<Byte>, message: String): Unit {
    require(actual.size == expected.size, message)
    for (i in 0..actual.size) { require(actual[i] == expected[i], message) }
}

func expectRangeError(body: () -> Unit): Unit {
    try { body() } catch (_: IndexOutOfBoundsException) { return }
    throw IllegalStateException("Expected IndexOutOfBoundsException")
}

private func overlappingCopies(): Unit {
    let right: Array<Byte> = [0, 1, 2, 3, 4, 5, 6, 7]
    ByteView(right.slice(1, 5)).slice(1, 3).copyTo(right.slice(2, 5), destinationOffset: 1)
    requireBytes(right, [0, 1, 2, 2, 3, 4, 6, 7], "Wrong right-overlap copy")

    let left: Array<Byte> = [0, 1, 2, 3, 4, 5, 6, 7]
    ByteView(left.slice(2, 5)).slice(1, 3).copyTo(left.slice(1, 5), destinationOffset: 1)
    requireBytes(left, [0, 1, 3, 4, 5, 5, 6, 7], "Wrong left-overlap copy")
}

private func rangeBoundaries(): Unit {
    let backing: Array<Byte> = [0, 1, 2, 3, 4, 5]
    let destination = backing.slice(1, 3)
    let view = ByteView(backing).slice(2, 3)
    expectRangeError({ => view.copyTo(destination, destinationOffset: 1) })
    expectRangeError({ => view.copyTo(destination, destinationOffset: -1) })
    expectRangeError({ => view.copyTo(destination, destinationOffset: Int64.Max) })
    expectRangeError({ => view.slice(-1, 1); () })
    expectRangeError({ => view.slice(0, -1); () })
    expectRangeError({ => view.slice(view.size + 1, 0); () })
    expectRangeError({ => view.slice(1, Int64.Max); () })
    expectRangeError({ => view[-1]; () })
    expectRangeError({ => view[view.size]; () })

    let empty = view.slice(view.size, 0)
    require(empty.size == 0 && empty.toArray().size == 0 && ByteView("").size == 0, "Invalid empty view")
    empty.copyTo(Array<Byte>())
    empty.copyTo(destination)
    empty.copyTo(destination, destinationOffset: destination.size)
    expectRangeError({ => empty.copyTo(destination, destinationOffset: destination.size + 1) })
    expectRangeError({ => empty.copyTo(destination, destinationOffset: -1) })
    requireBytes(backing, [0, 1, 2, 3, 4, 5], "Invalid or empty copy modified the backing array")
}

private func aliasesAndSnapshots(): Unit {
    let data: Array<Byte> = [0x58, 0x61, 0x62, 0x63, 0x59]
    let view = ByteView(data).slice(1, 3).slice(1, 2)
    let snapshot = view.toArray()
    let second = view.toArray()
    data[2] = 0x7a
    snapshot[1] = 0x78
    require(view.size == 2 && view[0] == 0x7a && view[1] == 0x63, "Nested view lost the source alias")
    requireBytes(snapshot, [0x62, 0x78], "Snapshot changed with the source")
    requireBytes(second, [0x62, 0x63], "Separate snapshots alias")
}

private func nativeCopies(): Unit {
    let empty = unsafe { CPointer<Byte>() }
    unsafe { ByteView.empty.copyToNative(empty, 0) }
    let view = ByteView("x你好y").slice(1, 6).slice(1, 4)
    let target = Array<Byte>(6, repeat: 0x55)
    // The destination is pinned for these synchronous calls only.
    unsafe {
        let pin = acquireArrayRawData(target)
        try {
            for ((address, capacity) in [(pin.pointer, -1i64), (pin.pointer, 3i64), (empty, 4i64)]) {
                try {
                    view.copyToNative(address, capacity)
                    throw IllegalStateException("Invalid native range was accepted")
                } catch (_: IllegalArgumentException) { () }
            }
            requireBytes(target, [85, 85, 85, 85, 85, 85], "Rejected copy modified the destination")
            view.copyToNative(pin.pointer + 1, 4)
            requireBytes(target, [85, 0xbd, 0xa0, 0xe5, 0xa5, 85], "Native copy lost UTF-8 slice bounds")
            ByteView(target).slice(1, 3).copyToNative(pin.pointer + 2, 4)
            requireBytes(target, [85, 0xbd, 0xbd, 0xa0, 0xe5, 85], "Overlapping native copy lost source bytes")
        } finally { releaseArrayRawData(pin) }
    }
}

private func utf8(): Unit {
    let text = "L你好R".removePrefix("L").removeSuffix("R")
    let view = ByteView(text)
    requireBytes(view.toArray(), [0xe4, 0xbd, 0xa0, 0xe5, 0xa5, 0xbd], "Wrong interior UTF-8 view")
    let slice = view.slice(1, 4)
    let copied = Array<Byte>(4, repeat: 0)
    slice.copyTo(copied)
    requireBytes(copied, [0xbd, 0xa0, 0xe5, 0xa5], "Slice should use byte offsets")
    let snapshot = slice.toArray()
    snapshot[0] = 0
    require(view.size == 6 && slice[0] == 0xbd && text == "你好", "Snapshot mutated string data")
}

main(args: Array<String>) {
    overlappingCopies()
    nativeCopies()
    rangeBoundaries()
    aliasesAndSnapshots()
    let owner = ByteBuffer()
    owner.append(ByteView("abc"))
    owner.consume(1)
    let moved = owner.takeArray()
    owner.append(ByteView("xy"))
    moved[0] = 0x7a
    requireBytes(moved, [0x7a, 0x63], "Move did not return just the live range")
    requireBytes(owner.toArray(), [0x78, 0x79], "Reuse after transfer aliases the returned array")
    utf8()
    byteStorageChecks()
    // The multi-gigabyte case is opt-in so the default example stays small.
    if (args.size == 1 && args[0] == "large") {
        verifyLargeForwardOverlap()
        println("PASS bytes-large-overlap")
        return
    }
    println("PASS bytes")
}