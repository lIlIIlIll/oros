/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/hpack_block.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`; consume excess message fields without losing indexes.
 *
 * Each connection owns one decoder per inbound compression direction and one
 * encoder per outbound direction; the dynamic table is per direction and is
 * never shared between them.
 */
internal package oros.http.h2

import std.collection.ArrayList
import oros.bytes.ByteView

public class HpackFieldEncoding {
    public let field: HpackHeaderField
    public let mode: HpackIndexingMode

    public init(field: HpackHeaderField, mode!: HpackIndexingMode = HpackIndexingMode.Incremental) {
        this.field = field
        this.mode = if (field.sensitive) { HpackIndexingMode.NeverIndexed } else { mode }
    }
}

/** Stateful HPACK decoder. One instance is owned by one compression direction. */
public class HpackDecoder {
    private let limits: Http2Limits
    private let table: HpackDynamicTable

    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        table = HpackDynamicTable(UInt64(limits.maxHeaderTableBytes))
    }

    public func updateAllowedTableCapacity(value: UInt64): Unit { table.updateAllowedCapacity(value) }

    public func decode(block: Array<Byte>): Array<HpackHeaderField> {
        // Explicit match avoids cjc 1.3.0-alpha.15 -O2 cross-package Option.getOrThrow throwing base Exception.
        match (decodeMessage(block)) {
            case Some(fields) => fields
            case None => throw HpackException("HPACK header count exceeds the configured limit")
        }
    }

    /** None denotes a syntactically complete block exceeding the field count.
     * Continue checking byte limits and updating the table for subsequent streams.
     * An invalid representation or a hard byte limit still fails the connection. */
    public func decodeMessage(block: Array<Byte>): ?Array<HpackHeaderField> {
        if (UInt64(block.size) > UInt64(limits.maxHeaderBlockBytes)) {
            throw HpackException("HPACK block exceeds the configured compressed limit")
        }
        let fields = ArrayList<HpackHeaderField>()
        var listBytes = 0u64
        var cursor: Int64 = 0
        var count = 0u64
        while (cursor < block.size) {
            if ((block[cursor] & 0xe0u8) == 0x20u8) {
                if (count != 0) { throw HpackException("HPACK table size update must precede every header field") }
                let update = decodeHpackInteger(block, cursor, 5u8)
                table.setCapacity(update.value)
                cursor = update.nextOffset
                continue
            }
            let (field, next, insert) = decodeField(block, cursor)
            let size = field.tableSize
            if (size > UInt64(limits.maxHeaderListBytes) - listBytes) {
                throw HpackException("HPACK header list exceeds the configured limit")
            }
            listBytes += size
            count++
            if (count <= UInt64(limits.maxHeaderFields)) { fields.add(field) }
            if (insert) { let _ = table.record(field, HpackIndexingMode.Incremental) }
            cursor = next
        }
        if (count > UInt64(limits.maxHeaderFields)) { None<Array<HpackHeaderField>> } else { Some(fields.toArray()) }
    }

    public func dynamicEntry(index: UInt64): HpackHeaderField { table.get(index) }

    private func decodeField(block: Array<Byte>, cursor: Int64): (HpackHeaderField, Int64, Bool) {
        let first = block[cursor]
        if ((first & 0x80u8) != 0u8) {
            let indexed = decodeHpackInteger(block, cursor, 7u8)
            if (indexed.value == 0u64) { throw HpackException("HPACK indexed field cannot use index zero") }
            return (table.get(indexed.value), indexed.nextOffset, false)
        }
        let insert = (first & 0x40u8) != 0u8
        let mode = if (insert) { HpackIndexingMode.Incremental }
            else if ((first & 0x10u8) != 0u8) { HpackIndexingMode.NeverIndexed }
            else { HpackIndexingMode.WithoutIndexing }
        let decoded = decodeLiteral(block, cursor, if (insert) { 6u8 } else { 4u8 }, mode)
        (decoded.field, decoded.nextOffset, insert)
    }

    private func decodeLiteral(
        block: Array<Byte>,
        offset: Int64,
        prefixBits: UInt8,
        mode: HpackIndexingMode
    ): DecodedLiteral {
        let nameIndex = decodeHpackInteger(block, offset, prefixBits)
        var cursor = nameIndex.nextOffset
        let name = if (nameIndex.value == 0u64) {
            let decodedName = decodeHpackString(
                block,
                cursor,
                UInt64(limits.maxHeaderListBytes),
                maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
            )
            cursor = decodedName.nextOffset
            hpackUtf8(decodedName.bytes, "name")
        } else {
            table.get(nameIndex.value).name
        }
        if (cursor >= block.size) { throw HpackException("HPACK literal value is missing") }
        let decodedValue = decodeHpackString(
            block,
            cursor,
            UInt64(limits.maxHeaderListBytes),
            maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
        )
        let sensitive = isNeverIndexed(mode)
        DecodedLiteral(
            HpackHeaderField(name, hpackUtf8(decodedValue.bytes, "value"), sensitive: sensitive),
            decodedValue.nextOffset
        )
    }
}

/** An unpublished HPACK block tied to one encoder revision. Its bytes and
 * tentative dynamic table remain private to the serialized header owner. */
public struct HpackEncodingDraft {
    let encoder: HpackEncoder
    let revision: UInt64
    let stagedTable: HpackDynamicTable
    let block: Array<Byte>

    init(encoder: HpackEncoder, revision: UInt64, table: HpackDynamicTable, block: Array<Byte>) {
        this.encoder = encoder
        this.revision = revision
        stagedTable = table
        this.block = block
    }

    /** Borrows the immutable compressed representation for frame staging. */
    public func bytes(): ByteView { ByteView(block) }
}

/** Stateful HPACK encoder paired with one peer decoder. */
public class HpackEncoder {
    private let limits: Http2Limits
    private var table: HpackDynamicTable
    private var pendingCapacity: ?UInt64 = None<UInt64>
    private var smallestPending: ?UInt64 = None
    private var revision = 0u64

    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        table = HpackDynamicTable(UInt64(limits.maxHeaderTableBytes))
    }

    public func updatePeerTableCapacity(value: UInt64): Unit {
        requireNextRevision()
        let capacity = min(value, UInt64(limits.maxHeaderTableBytes))
        table.updateAllowedCapacity(capacity)
        table.setCapacity(capacity)
        smallestPending = Some(min(smallestPending.getOrDefault({ => capacity }), capacity))
        pendingCapacity = Some(capacity)
        revision++
    }

    public func encode(fields: Array<HpackFieldEncoding>): Array<Byte> {
        encodeAndPublish(fields, { block => block })
    }

    /** Commit dynamic indexes and SETTINGS instructions only if the entire batch
     * is accepted. A rejected block must never be referenced on this connection. */
    public func encodeAndPublish<T>(fields: Array<HpackFieldEncoding>, publish: (Array<Byte>) -> T): T {
        let draft = prepare(fields)
        // The direct encoding API has exclusive ownership throughout its
        // publication callback; outside-gate callers use a validated draft.
        let result = publish(draft.block)
        install(draft)
        result
    }

    public func prepare(fields: Array<HpackFieldEncoding>): HpackEncodingDraft {
        requireNextRevision()
        validateEncodeList(fields)
        let output = ArrayList<Byte>()
        if (let Some(value) <- pendingCapacity) {
            if (let Some(low) <- smallestPending && low < value) {
                appendEncoded(output, encodeHpackInteger(low, 5u8, prefix: 0x20u8))
            }
            appendEncoded(output, encodeHpackInteger(value, 5u8, prefix: 0x20u8))
        }
        let staged = HpackEncodingTable(table)
        for (encodedField in fields) {
            encodeField(output, encodedField, staged)
            if (UInt64(output.size) > UInt64(limits.maxHeaderBlockBytes)) {
                throw HpackException("encoded HPACK block exceeds the configured compressed limit")
            }
        }
        HpackEncodingDraft(this, revision, staged.current, output.toArray())
    }

    /** Call under the same serialization that will publish the entire batch. */
    public func isCurrent(draft: HpackEncodingDraft): Bool {
        refEq(draft.encoder, this) && draft.revision == revision
    }

    /** Commits after wire admission in the same serialized transaction. */
    public func commit(draft: HpackEncodingDraft): Unit {
        if (!isCurrent(draft)) { throw IllegalStateException("stale HTTP/2 header encoding") }
        install(draft)
    }

    private func install(draft: HpackEncodingDraft): Unit {
        table = draft.stagedTable
        pendingCapacity = None
        smallestPending = None
        revision++
    }

    private func requireNextRevision(): Unit {
        if (revision == UInt64.Max) { throw IllegalStateException("HTTP/2 header revision space exhausted") }
    }

    private func encodeField(output: ArrayList<Byte>, encoded: HpackFieldEncoding, staged: HpackEncodingTable): Unit {
        let field = encoded.field
        if (!isNeverIndexed(encoded.mode)) {
            if (let Some(index) <- staged.current.findExact(field.name, field.value)) {
                appendEncoded(output, encodeHpackInteger(index, 7u8, prefix: 0x80u8))
                return
            }
        }
        let nameIndex = match (staged.current.findName(field.name)) {
            case Some(value) => value
            case None => 0u64
        }
        match (encoded.mode) {
            case HpackIndexingMode.Incremental =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 6u8, 0x40u8))
                staged.record(field)
            case HpackIndexingMode.WithoutIndexing =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 4u8, 0x00u8))
            case HpackIndexingMode.NeverIndexed =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 4u8, 0x10u8))
        }
    }

    private func encodeLiteral(
        field: HpackHeaderField,
        nameIndex: UInt64,
        prefixBits: UInt8,
        prefix: Byte
    ): Array<Byte> {
        let output = ArrayList<Byte>()
        appendEncoded(output, encodeHpackInteger(nameIndex, prefixBits, prefix: prefix))
        if (nameIndex == 0u64) { appendEncoded(output, bestString(field.name.toArray())) }
        appendEncoded(output, bestString(field.value.toArray()))
        output.toArray()
    }

    private func bestString(value: Array<Byte>): Array<Byte> {
        let raw = encodeHpackString(value, maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes))
        let huffman = encodeHpackString(
            value, huffman: true, maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
        )
        if (huffman.size < raw.size) { huffman } else { raw }
    }

    private func validateEncodeList(fields: Array<HpackFieldEncoding>): Unit {
        if (UInt64(fields.size) > UInt64(limits.maxHeaderFields)) {
            throw HpackException("HPACK header count exceeds the configured limit")
        }
        var bytes = 0u64
        for (encoded in fields) {
            let size = encoded.field.tableSize
            if (size > UInt64(limits.maxHeaderListBytes) -
                min(bytes, UInt64(limits.maxHeaderListBytes))) {
                throw HpackException("HPACK header list exceeds the configured limit")
            }
            bytes += size
        }
    }
}

private class HpackEncodingTable {
    var current: HpackDynamicTable
    private var owned = false
    init(current: HpackDynamicTable) { this.current = current }
    func record(field: HpackHeaderField): Unit {
        if (!owned) { current = current.fork(); owned = true }
        let _ = current.record(field, HpackIndexingMode.Incremental)
    }
}

private class DecodedLiteral {
    let field: HpackHeaderField
    let nextOffset: Int64
    init(field: HpackHeaderField, nextOffset: Int64) {
        this.field = field; this.nextOffset = nextOffset
    }
}

private func appendEncoded(output: ArrayList<Byte>, bytes: Array<Byte>): Unit {
    for (octet in bytes) { output.add(octet) }
}

private func hpackUtf8(bytes: Array<Byte>, kind: String): String {
    try {
        String.fromUtf8(bytes)
    } catch (_: IllegalArgumentException) {
        throw HpackException("HPACK literal ${kind} is not valid UTF-8")
    }
}

private func isNeverIndexed(mode: HpackIndexingMode): Bool {
    match (mode) { case HpackIndexingMode.NeverIndexed => true; case _ => false }
}
