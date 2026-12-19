package oros_bytes_example

import oros.bytes.{ByteBuffer, ByteView, compare, endsWith, indexOf, lastIndexOf, startsWith}

/* Growth must not mutate the array a retained view still reads. */
private func retainedViewAcrossGrowth(): Unit {
    let buffer = ByteBuffer(initialCapacity: 4)
    buffer.append(ByteView("abcd"))
    buffer.consume(1)
    let retained = buffer.view()
    buffer.append(ByteView("ef"))
    require(retained.size == 3 && retained[0] == 0x62 && retained[1] == 0x63 && retained[2] == 0x64,
        "growth overwrote a retained view")
    requireBytes(buffer.toArray(), [0x62, 0x63, 0x64, 0x65, 0x66], "grown value is wrong")
}

/* Appending the buffer's own view must not read compacted or overwritten bytes. */
private func aliasedAppend(): Unit {
    let compacting = ByteBuffer(initialCapacity: 8)
    compacting.append(ByteView("abcdef"))
    compacting.consume(2)
    compacting.append(compacting.view())
    requireBytes(compacting.toArray(), [0x63, 0x64, 0x65, 0x66, 0x63, 0x64, 0x65, 0x66], "compacting aliased append")

    /* Start full so the second append really reallocates while aliased. */
    let growing = ByteBuffer(initialCapacity: 2)
    growing.append(ByteView("ab"))
    let capacityBefore = growing.capacity
    growing.append(growing.view())
    require(growing.capacity > capacityBefore, "aliased case did not grow")
    requireBytes(growing.toArray(), [0x61, 0x62, 0x61, 0x62], "growing aliased append")
}

/* Extreme offsets must report a range error, not an arithmetic overflow. */
private func extremeOffsets(): Unit {
    let buffer = ByteBuffer()
    expectRangeError({ => buffer.view(start: Int64.Min); () })
    expectRangeError({ => buffer.view(start: Int64.Max); () })
    expectRangeError({ => buffer.view(start: 0, length: Int64.Max); () })
    expectRangeError({ => buffer.consume(Int64.Max) })
}

private func growth(): Unit {
    let buffer = ByteBuffer()
    require(buffer.length == 0 && buffer.isEmpty, "new buffer is not empty")
    for (i in 0..100) { buffer.append(UInt8(i)) }
    require(buffer.length == 100 && !buffer.isEmpty, "append lost bytes")
    let tail = buffer.view(start: 90)
    require(tail.size == 10 && tail[9] == 99, "view of stored tail is wrong")
    let copy = buffer.toArray()
    copy[0] = 200
    require(buffer.view()[0] == 0, "toArray aliased the buffer")
}

private func recycling(): Unit {
    let buffer = ByteBuffer(initialCapacity: 4)
    buffer.append(ByteView("abcd"))
    buffer.consume(2)
    require(buffer.length == 2 && buffer.view()[0] == 0x63, "consume did not move the front")
    let before = buffer.capacity
    /* Four stored bytes fit the original capacity, so the freed prefix is reused. */
    buffer.append(ByteView("ef"))
    require(buffer.length == 4 && buffer.capacity == before, "freed prefix was not reused")
    requireBytes(buffer.toArray(), [0x63, 0x64, 0x65, 0x66], "recycled content is wrong")
    let stale = buffer.view(start: 0, length: 2)
    /* This append needs six bytes, so it grows; the old view must stay valid. */
    buffer.append(ByteView("ghij"))
    require(stale.size == 2 && stale[0] == 0x63 && stale[1] == 0x64, "an earlier view was invalidated by growth")
    requireBytes(buffer.toArray(), [0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a], "grown content is wrong")
    buffer.clear()
    /* clear drops content but never releases the backing array. */
    require(buffer.isEmpty && buffer.capacity >= 8, "clear dropped capacity")
    expectRangeError({ => buffer.consume(1) })
    expectRangeError({ => buffer.view(start: 1); () })
    expectRangeError({ => buffer.view(start: -1); () })
}

private func ordering(): Unit {
    let a = ByteView("abc")
    let b = ByteView("abd")
    let prefix = ByteView("ab")
    require(compare(a, b) == LT && compare(b, a) == GT && compare(a, ByteView("abc")) == EQ, "ordering wrong")
    require(compare(prefix, a) == LT, "prefix must sort before a longer value")
    require(startsWith(a, prefix) && !startsWith(prefix, a) && endsWith(a, ByteView("bc")), "affix checks wrong")
    require(indexOf(a, ByteView("bc")) == Some(1) && indexOf(a, ByteView("z")) == None, "search wrong")
    require(indexOf(ByteView("aaa"), ByteView("aa"), from: 1) == Some(1), "search start ignored")
    require(indexOf(a, ByteView(""), from: 3) == Some(3), "empty needle should match the end")
    expectRangeError({ => indexOf(a, ByteView("a"), from: 4); () })
    let part = ByteView("xababax").slice(1, 5)
    let aba = ByteView("aba")
    require(lastIndexOf(part, aba, from: part.size) == Some(2), "last overlapping match")
    require(lastIndexOf(part, aba, from: 2) == Some(2), "inclusive start, not end")
    require(lastIndexOf(part, aba, from: 1) == Some(0), "earlier match")
    require(lastIndexOf(part, ByteView("ax"), from: 5).isNone(), "search escaped view")
    require(lastIndexOf(part, ByteView.empty, from: 5) == Some(5), "empty at end")
    require(lastIndexOf(ByteView.empty, aba, from: 0).isNone(), "needle longer than view")
    expectRangeError({ => lastIndexOf(part, aba, from: -1); () })
    expectRangeError({ => lastIndexOf(part, ByteView.empty, from: Int64.Max); () })
}

func byteStorageChecks(): Unit {
    growth()
    retainedViewAcrossGrowth()
    aliasedAppend()
    extremeOffsets()
    recycling()
    ordering()
}
