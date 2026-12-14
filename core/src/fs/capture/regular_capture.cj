// Capture bounded system configuration, not a general filesystem backend.
// DNS and TLS assign different meanings to an unavailable or changing file.
protected package oros.fs.capture

import std.fs.{File, FileInfo, FSException, OpenMode, Path}

/* The outcome of one bounded capture; only `Captured` carries bytes. */
public enum RegularFileCapture {
    /* The observed byte count matched metadata; contents need not be atomic. */
    | Captured(Array<Byte>)
    /* Not a regular file: directories, devices and FIFOs land here. */
    | NotRegular
    /* The verified size is below the caller's minimum. */
    | TooSmall
    /* The verified size exceeds the caller's remaining byte budget. */
    | TooLarge
    /* The file ended before the verified size was read. */
    | Truncated
    /* The file still had at least one byte after the verified size. */
    | Grew
    /* Metadata, open, read, probe or close raised an `FSException`. */
    | Unreadable
}

// Complete short reads up to the inclusive size limit, then probe one byte for growth.
public func captureRegularFile(path: Path, minimumBytes: Int64, maximumBytes: Int64): RegularFileCapture {
    try {
        let info = FileInfo(path)
        if (!info.isRegular()) { return RegularFileCapture.NotRegular }
        let size = info.size
        if (size < minimumBytes) { return RegularFileCapture.TooSmall }
        if (size > maximumBytes) { return RegularFileCapture.TooLarge }
        let file = File(path, OpenMode.Read)
        try {
            let bytes = Array<Byte>(size, repeat: 0)
            var used: Int64 = 0
            while (used < size) {
                /*
                 * A short read is normal here, not an end of file: only a zero
                 * count means the file no longer holds the verified size.
                 */
                let count = file.read(bytes.slice(used, size - used))
                if (count <= 0) { return RegularFileCapture.Truncated }
                used += count
            }
            if (file.read(Array<Byte>(1, repeat: 0)) != 0) { return RegularFileCapture.Grew }
            RegularFileCapture.Captured(bytes)
        } finally {
            file.close()
        }
    } catch (_: FSException) {
        RegularFileCapture.Unreadable
    }
}
