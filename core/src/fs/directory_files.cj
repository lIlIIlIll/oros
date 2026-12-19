package oros.fs

import oros.bytes.ByteView
import oros.io.IOOptions

/** Reads one bounded regular file through an already trusted parent directory.
 * `name` is a single child component; no path walk is implied. */
public interface FileSnapshotSource {
    func readFileBytes(name: String, maxBytes: Int64, options!: IOOptions): Array<Byte>
}

/** Whether a publish may replace an existing regular file. */
public enum FilePublishMode {
    | CreateOnly
    | Replace
}

/** Publishes one complete byte view as a single same-directory replacement. */
public interface AtomicFilePublisher {
    func writeAtomically(name: String, source: ByteView, mode: FilePublishMode,
        beforePublish: () -> Unit, options!: IOOptions): Unit
}
