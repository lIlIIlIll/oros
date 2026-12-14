package oros.net

import oros.bytes.ByteView
import oros.io.StreamViews

/* Address forms adapted from Wirestack src/network_error.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). Oros uses its
 * own read-only byte view and keeps an immutable copy of mutable inputs. */
public enum UnixEndpointKind {
    | Pathname
    | Abstract
    | Unnamed
}

/** Unix-domain address for the Linux profile. Construction does no I/O.
 * Path spelling and the exact length of an abstract name are significant. */
public struct UnixEndpoint <: Equatable<UnixEndpoint> {
    private static let MaximumNameBytes: Int64 = 107
    public let kind: UnixEndpointKind
    public let name: ByteView

    private init(kind: UnixEndpointKind, name: ByteView) {
        this.kind = kind
        this.name = name
    }

    /** The original UTF-8 path, 1–107 bytes, excluding the kernel's terminator. */
    public static func pathname(path: String): UnixEndpoint {
        let name = ByteView(path)
        checkNamedSize(name.size)
        if (path.contains("\u{0}")) { throw IllegalArgumentException("Unix pathname cannot contain NUL") }
        UnixEndpoint(UnixEndpointKind.Pathname, name)
    }

    /** Snapshots the exact path bytes without normalizing or decoding UTF-8. */
    public static func pathname(path: ByteView): UnixEndpoint {
        checkNamedSize(path.size)
        for (index in 0..path.size) {
            if (path[index] == 0) { throw IllegalArgumentException("Unix pathname cannot contain NUL") }
        }
        UnixEndpoint(UnixEndpointKind.Pathname, ByteView(path.toArray()))
    }

    /** Snapshots 1–107 arbitrary bytes, excluding the kernel's leading namespace NUL. */
    public static func abstractName(name: ByteView): UnixEndpoint {
        checkNamedSize(name.size)
        UnixEndpoint(UnixEndpointKind.Abstract, ByteView(name.toArray()))
    }

    /** An observed endpoint without a name; not a listen, bind or send target. */
    public static func unnamed(): UnixEndpoint { UnixEndpoint(UnixEndpointKind.Unnamed, ByteView.empty) }

    private static func checkNamedSize(size: Int64): Unit {
        if (size < 1 || size > MaximumNameBytes) {
            throw IllegalArgumentException("Unix address name must contain 1..107 bytes")
        }
    }

    public operator func ==(other: UnixEndpoint): Bool {
        let sameKind = match ((kind, other.kind)) {
            case (UnixEndpointKind.Pathname, UnixEndpointKind.Pathname) |
                 (UnixEndpointKind.Abstract, UnixEndpointKind.Abstract) |
                 (UnixEndpointKind.Unnamed, UnixEndpointKind.Unnamed) => true
            case _ => false
        }
        if (!sameKind || name.size != other.name.size) { return false }
        for (i in 0..name.size) {
            if (name[i] != other.name[i]) { return false }
        }
        true
    }
}

/** A Unix stream transferred to one duplex binding. */
public struct UnixConnection {
    public let localAddress: UnixEndpoint
    public let remoteAddress: UnixEndpoint
    public let views: StreamViews

    public init(localAddress: UnixEndpoint, remoteAddress: UnixEndpoint, views: StreamViews) {
        this.localAddress = localAddress
        this.remoteAddress = remoteAddress
        this.views = views
    }
}
