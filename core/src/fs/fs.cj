/*
 * The filesystem surface for Oros.
 *
 * This package deliberately does not mirror `std.fs`. Directory creation and
 * enumeration, `FileInfo`, canonical paths, temporary resources and symbolic
 * links stay with `std.fs`, which already defines them. What `std.fs` cannot
 * express is the Oros I/O contract: exact progress, the Async/Direct pair, and
 * the scope/stop/retirement accounting. `oros.fs` is only that bridge.
 *
 * Design: docs/oros/fs.md
 */
package oros.fs

import oros.io.{FileViews, IOErrorKind, IOException}
import oros.path.Path

/*
 * How a resource is opened.
 *
 * These are not `std.fs.OpenMode` values and are not converted to them: the
 * standard enum maps combinations to `open(2)` flags, while these also decide
 * the initial position and when truncation happens. A backend that needs the
 * standard enum converts explicitly, before `attach`.
 */
public enum OpenMode {
    | ReadOnly
    | ReadWrite
    | Create
    | CreateNew
    | Append
    | Truncate
}

/*
 * The result of one open: the views, plus the spelling the caller asked for.
 *
 * There is no `close()` here on purpose. Closing has exactly one path,
 * `views.async.close()` or `views.direct.close()`, and both reach the same
 * terminal call; a second entry point would give "who releases this" two
 * answers.
 */
public struct FileResource {
    public let views: FileViews
    public let path: Path

    public init(views: FileViews, path: Path) {
        this.views = views
        this.path = path
    }
}

/*
 * A qualified backend supplies the open primitive and declares what it can
 * actually do.
 *
 * `supportedModes` is a declaration, not a suggestion: `openWith` checks it
 * before calling `open`, so a backend never receives a mode it cannot honour
 * and never has to implement a refusal itself.
 */
public interface FileBackend {
    prop supportedModes: Array<OpenMode>

    func open(path: Path, mode: OpenMode): FileResource
}

/*
 * True when `mode` appears in `supportedModes` by discriminant.
 *
 * `OpenMode` is an enum, so `==` does not exist on it and values cannot be
 * compared by `equals` without an implementation; matching is the only exact
 * comparison the language offers.
 */
func supports(modes: Array<OpenMode>, mode: OpenMode): Bool {
    for (candidate in modes) {
        let same = match ((candidate, mode)) {
            case (ReadOnly, ReadOnly) => true
            case (ReadWrite, ReadWrite) => true
            case (Create, Create) => true
            case (CreateNew, CreateNew) => true
            case (Append, Append) => true
            case (Truncate, Truncate) => true
            case _ => false
        }
        if (same) { return true }
    }
    false
}

/*
 * The selection point.
 *
 * Importing this package loads no provider and starts no thread: the backend
 * arrives as an argument, and `None` is a first-class, assertable outcome
 * rather than a convention callers must remember.
 */
public func openWith(backend: Option<FileBackend>, path: Path, mode: OpenMode): FileResource {
    let selected = match (backend) {
        case Some(found) => found
        case None =>
            /*
             * Reported as a missing backend, not as a missing file: conflating
             * the two would make a packaging mistake look like a data problem.
             */
            throw IOException(IOErrorKind.Other, "No file backend is selected")
    }
    /*
     * Checked here, before `open`, so that "refused before the resource was
     * touched" is a property of this package rather than a backend's promise.
     */
    if (!supports(selected.supportedModes, mode)) {
        throw IllegalArgumentException("The selected backend does not support this open mode")
    }
    selected.open(path, mode)
}
