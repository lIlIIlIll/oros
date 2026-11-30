package oros.path

import std.collection.ArrayList

/*
 * A lexical path value. It retains the exact spelling it was constructed with:
 * normalization is explicit, so passing a path to an operating system never
 * silently drops a trailing separator or rewrites ".." components.
 *
 * Linux/POSIX profile: '/' is the only separator, a leading '/' is the only
 * root, and '\', ':', '~' or wildcard characters are ordinary filename bytes.
 * This type performs no filesystem access and does not resolve symlinks.
 */
public struct Path <: Equatable<Path> & Hashable & ToString {
    private let text: String

    public init(text: String) {
        /* A C string boundary would truncate here; refuse instead. */
        if (text.contains("\u{0}")) {
            throw IllegalArgumentException("Path must not contain a NUL character")
        }
        this.text = text
    }

    public func toString(): String { text }

    public operator func ==(other: Path): Bool { text == other.text }

    public func hashCode(): Int64 { text.hashCode() }

    public func isAbsolute(): Bool { text.startsWith("/") }

    /*
     * Composition, not containment. An absolute right operand replaces the
     * base; a relative one is appended with one separator where needed. Neither
     * operand is normalized, so ".." may escape the base lexically.
     */
    public func join(other: Path): Path {
        if (other.isAbsolute()) { return other }
        if (other.text.isEmpty()) { return this }
        if (text.isEmpty()) { return other }
        if (text.endsWith("/")) { return Path(text + other.text) }
        Path(text + "/" + other.text)
    }

    /*
     * Removes the final component and its immediately preceding separator run.
     * The empty path and a root-only path have no parent. A single relative
     * component has the empty path as parent. No "." or ".." resolution.
     */
    public prop parent: Option<Path> {
        get() {
            if (text.isEmpty() || isAllSeparators(text)) { return None }
            let trimmed = trimEndSlash(text)
            if (trimmed.isEmpty()) { return None }
            let cut = match (trimmed.lastIndexOf("/")) {
                case Some(index) => index
                case None => -1
            }
            if (cut < 0) { return Some(Path("")) }
            var end = cut
            while (end > 0 && trimmed[end - 1] == 0x2f) { end-- }
            if (end == 0) {
                /* Absolute: keep the original all-leading-slash root prefix. */
                var root: Int64 = 0
                while (root < text.size && text[root] == 0x2f) { root++ }
                return Some(Path(text[0..root]))
            }
            Some(Path(trimmed[0..end]))
        }
    }

    /* Last ordinary component; "." and ".." are not filenames. */
    public prop fileName: Option<String> {
        get() {
            if (text.isEmpty() || isAllSeparators(text)) { return None }
            let trimmed = trimEndSlash(text)
            if (trimmed.isEmpty()) { return None }
            let cut = match (trimmed.lastIndexOf("/")) {
                case Some(index) => index
                case None => -1
            }
            let name = if (cut < 0) { trimmed } else { trimmed[(cut + 1)..] }
            if (name == "." || name == "..") { None } else { Some(name) }
        }
    }

    /*
     * Explicit lexical normalization. It removes "." components, collapses
     * separators and trailing separators, and cancels ".." against a preceding
     * ordinary component. Unresolved ".." survives in a relative path and is
     * discarded above an absolute root. This is not a filesystem guarantee.
     */
    public func normalize(): Path {
        if (text.isEmpty()) { return this }
        let absolute = isAbsolute()
        let parts = ArrayList<String>()
        var start: Int64 = 0
        while (start <= text.size) {
            var stop = start
            while (stop < text.size && text[stop] != 0x2f) { stop++ }
            let part = text[start..stop]
            if (part == "..") {
                if (!parts.isEmpty() && parts[parts.size - 1] != "..") {
                    parts.remove(at: parts.size - 1)
                } else if (!absolute) {
                    parts.add(part)
                }
            } else if (!part.isEmpty() && part != ".") {
                parts.add(part)
            }
            start = stop + 1
        }
        if (absolute) {
            if (parts.isEmpty()) { return Path("/") }
            var out = "/"
            for (i in 0..parts.size) {
                if (i > 0) { out += "/" }
                out += parts[i]
            }
            return Path(out)
        }
        if (parts.isEmpty()) { return Path(".") }
        var out = ""
        for (i in 0..parts.size) {
            if (i > 0) { out += "/" }
            out += parts[i]
        }
        Path(out)
    }

    private static func isAllSeparators(value: String): Bool {
        if (value.isEmpty()) { return false }
        for (i in 0..value.size) {
            if (value[i] != 0x2f) { return false }
        }
        true
    }

    private static func trimEndSlash(value: String): String {
        var end = value.size
        while (end > 0 && value[end - 1] == 0x2f) { end-- }
        value[0..end]
    }
}
