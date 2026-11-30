package oros.io

import oros.bytes.{ByteBuffer, ByteView}

/*
 * Synchronous whole-transfer helpers. None of them owns the underlying
 * resources; a failure reports the exact bytes already handled.
 */

/* Reads until `destination` is full; a short source is UnexpectedEof. */
public func readExact(destination: Array<Byte>, from!: Reader): Unit {
    var done: Int64 = 0
    while (done < destination.size) {
        let target = destination[done..]
        let count = try {
            from.read(target)
        } catch (e: IOException) {
            throw IOException(e.kind, "", transferred: done + e.transferred, causes: [e])
        }
        if (count == 0) {
            throw IOException(IOErrorKind.UnexpectedEof, "Source ended before the destination filled", transferred: done)
        }
        done += count
    }
}

/* Writes the whole view; a target that accepts nothing is WriteZero. */
public func writeAll(source: ByteView, to!: Writer): Unit {
    var done: Int64 = 0
    while (done < source.size) {
        let remaining = source.slice(done, source.size - done)
        let count = try {
            to.write(remaining)
        } catch (e: IOException) {
            throw IOException(e.kind, "", transferred: done + e.transferred, causes: [e])
        }
        if (count == 0) {
            throw IOException(IOErrorKind.WriteZero, "Target accepted no bytes", transferred: done)
        }
        done += count
    }
}

/*
 * Reads to the end, refusing to exceed `maxBytes`. Each request stays within
 * the remaining allowance plus one probe byte, so a source larger than the
 * limit consumes exactly `maxBytes + 1` bytes and reports that count. The
 * probe byte is consumed, not handed back.
 */
public func readToEnd(maxBytes!: Int64, from!: Reader): Array<Byte> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    let out = ByteBuffer()
    /* Room for one probe byte past the limit, without overflowing Int64. */
    let chunk = Array<Byte>(8192, repeat: 0)
    while (true) {
        let remaining = maxBytes - out.length
        let want = if (remaining >= chunk.size) { chunk.size } else { remaining + 1 }
        /* A shared descriptor, so the reader writes into the work buffer. */
        let target = chunk.slice(0, want)
        let count = try {
            from.read(target)
        } catch (e: IOException) {
            throw IOException(e.kind, "", transferred: out.length + e.transferred, causes: [e])
        }
        if (count == 0) { break }
        if (count > remaining) {
            /*
             * Decide before growing: the excess proves the limit is exceeded, so
             * the already-collected bytes plus this whole read are reported and
             * nothing is appended. A failed allocation must not replace the
             * expected LimitExceeded.
             */
            throw IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
                transferred: out.length + count)
        }
        out.append(ByteView(chunk).slice(0, count))
    }
    out.toArray()
}

/*
 * Copies until the source ends. `buffer` is the only working memory; bytes read
 * but not accepted on failure are preserved in the exception, including a
 * partial prefix reported by a failing source read.
 */
public func copy(buffer!: Array<Byte>, from!: Reader, to!: Writer): Int64 {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    let pending = ByteBuffer()
    var total: Int64 = 0
    while (true) {
        let count = try {
            from.read(buffer)
        } catch (e: IOException) {
            /*
             * The reader may have produced a valid prefix before failing. Those
             * bytes belong to `pending`; copy does not write them itself.
             */
            pending.clear()
            if (e.transferred > 0 && e.transferred <= buffer.size) {
                pending.append(ByteView(buffer).slice(0, e.transferred))
            }
            throw CopyException(e.kind, "", readBytes: total + e.transferred, writtenBytes: total,
                pending: pending.view(), causes: [e])
        }
        if (count == 0) { break }
        var offset: Int64 = 0
        while (offset < count) {
            let accepted = try {
                to.write(ByteView(buffer).slice(offset, count - offset))
            } catch (e: IOException) {
                pending.clear()
                let produced = offset + e.transferred
                if (produced < count) { pending.append(ByteView(buffer).slice(produced, count - produced)) }
                throw CopyException(e.kind, "", readBytes: total + count, writtenBytes: total + produced,
                    pending: pending.view(), causes: [e])
            }
            if (accepted == 0) {
                pending.clear()
                pending.append(ByteView(buffer).slice(offset, count - offset))
                throw CopyException(IOErrorKind.WriteZero, "", readBytes: total + count,
                    writtenBytes: total + offset, pending: pending.view(), causes: [])
            }
            offset += accepted
        }
        total += count
    }
    total
}
