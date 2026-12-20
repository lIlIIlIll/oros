package oros.hash

import oros.bytes.ByteView

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class HashXxHash64Test {
    @TestCase
    func xxh64PublishedAndIndependentVectors(): Unit {
        @Expect(hash(Array<Byte>(), 0u64), 0xef46db3751d8e999u64)
        @Expect(hash(Array<Byte>(), 0x1234u64), 0x6e01c0317d5c53d0u64)
        @Expect(hash(ByteView("abc"), 0u64), 0x44bc2cf5ad770999u64)
        @Expect(hash(ByteView("123456789"), 0u64), 0x8cb841db40e6ae83u64)
        @Expect(hash(ByteView("abcdefghijklmnopqrstuvwxyz"), 0u64), 0xcfe1f278fa89835cu64)
        @Expect(hash(ByteView("123456789"), 0x123456789abcdef0u64), 0xe7d756004abac3a0u64)
        @Expect(hash(Array<Byte>(100, { i => Byte(i) }), 42u64), 0x819d2b726001d507u64)
    }

    @TestCase
    func xxh64MatchesLibxxhashAcrossLengths(): Unit {
        let cases: Array<(Int64, UInt64, UInt64)> = [
            (1, 0xf592c0c7639c4cb6u64, 0x0ed0d6a13cc52e0au64),
            (4, 0xfb1e5cf2f1ae4d95u64, 0x25ad71c276a88f81u64),
            (7, 0x5613ac510496c04eu64, 0x23cef44b0ba08fbcu64),
            (8, 0x57cb2b7521f3e21au64, 0x48f76c205ce221a1u64),
            (15, 0x90a9714eb00e8d29u64, 0xfc984faf1ae788b1u64),
            (16, 0xc6843cef99721174u64, 0x9cf687a398b1d145u64),
            (31, 0xe4a0e629e519a4aeu64, 0xb5ff3fef27553617u64),
            (32, 0xcc6b8aaada790b2du64, 0x397cf7d12b7e438cu64),
            (33, 0x35ec49850475a832u64, 0xe39469f42e2fd6e4u64),
            (63, 0xbf9f0ba3cf95b28au64, 0xd61515af63d708d1u64),
            (64, 0x155ccce4bf32befcu64, 0xd86cde23b501d126u64),
            (65, 0xda5ee441a595cfb8u64, 0x9b35746e7fda8246u64),
            (100, 0x4826e367566ea023u64, 0x311bdd41dac2d78eu64)
        ]
        for ((length, zero, seeded) in cases) {
            let data = pattern(length)
            @Expect(hash(data, 0u64), zero)
            @Expect(hash(data, 42u64), seeded)
        }
    }

    @TestCase
    func xxh64ChunkingValueAndSnapshots(): Unit {
        let data = pattern(65)
        let expected = hash(data, 42u64)
        var stream = XxHash64(seed: 42u64)
        var at: Int64 = 0
        while (at < data.size) {
            let step = if (at % 7 == 0) { 1 } else if (at % 5 == 0) { 32 } else { 11 }
            let width = min(step, data.size - at)
            stream.update(ByteView(data).slice(at, width))
            at += width
        }
        @Expect(stream.value, expected)
        @Expect(stream.value, expected)
        let snapshot = stream
        stream.update(ByteView("tail"))
        @Expect(snapshot.value, expected)
        let combined = Array<Byte>(69, repeat: 0)
        data.copyTo(combined, 0, 0, data.size)
        ByteView("tail").copyTo(combined, destinationOffset: data.size)
        @Expect(stream.value, hash(combined, 42u64))
        // A reset and reuse must not overwrite the saved value's partial stripe.
        stream.reset()
        stream.update(ByteView("different"))
        @Expect(snapshot.value, expected)
    }

    @TestCase
    func xxh64ResetRestoresSeed(): Unit {
        var stream = XxHash64(seed: 42u64)
        let stripes = ByteView(pattern(65))
        stream.update(stripes)
        @Expect(stream.value, 0x9b35746e7fda8246u64)
        stream.reset()
        stream.update(stripes)
        @Expect(stream.value, 0x9b35746e7fda8246u64)
        stream.reset()
        stream.update(ByteView("123456789"))
        @Expect(stream.value, 0xa18395713e7331f3u64)
        stream.reset()
        @Expect(stream.value, 0x98b1582b0977e704u64)
        stream.update(ByteView("123456789"))
        @Expect(stream.value, 0xa18395713e7331f3u64)
    }
}

private func hash(data: Array<Byte>, seed: UInt64): UInt64 {
    var stream = XxHash64(seed: seed)
    stream.update(ByteView(data))
    stream.value
}

private func hash(text: ByteView, seed: UInt64): UInt64 {
    var stream = XxHash64(seed: seed)
    stream.update(text)
    stream.value
}

private func pattern(length: Int64): Array<Byte> {
    let out = Array<Byte>(length, repeat: 0u8)
    for (index in 0..length) {
        out[index] = Byte((index * 37 + 11) & 255)
    }
    out
}
