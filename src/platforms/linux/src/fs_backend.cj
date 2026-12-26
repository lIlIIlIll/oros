/*
 * The `oros.fs` backend for the Linux leaf file provider.
 *
 * `oros.fs` itself never imports this package: selection is explicit, so a
 * consumer that only wants the pure surface never links a provider. This file
 * is the assembly point for the one qualified backend.
 */
package oros_linux

import oros.fs.{FileBackend, FileResource, OpenMode}
import oros.io.FileViews
import oros.path.Path

/*
 * Adapts one opened file to the `oros.fs` selection surface.
 *
 * The provider opens `O_RDWR | O_CLOEXEC` on an existing path and does not
 * create, truncate or narrow to read-only. Declaring that honestly here is what
 * makes the library's pre-open refusal meaningful: a mode outside
 * `supportedModes` is rejected by `openWith` before this type is reached.
 */
public class LinuxFileBackend <: FileBackend {
    private let engine: LinuxEngine

    public init(engine: LinuxEngine) {
        this.engine = engine
    }

    /*
     * `ReadWrite` only. Adding a mode means adding the native flag first; until
     * then an unsupported mode must be refused, never approximated, because
     * approximating `CreateNew` as a read-write open would overwrite data.
     */
    public prop supportedModes: Array<OpenMode> {
        get() { [OpenMode.ReadWrite] }
    }

    public func open(path: Path, mode: OpenMode): FileResource {
        /*
         * `openWith` already filtered the mode. This guard exists because
         * `open` is public: a caller reaching it directly must not get a
         * silently different open than the one it asked for.
         */
        let allowed = match (mode) {
            case ReadWrite => true
            case _ => false
        }
        if (!allowed) {
            throw IllegalArgumentException("The Linux file backend opens existing files read-write only")
        }
        let views: FileViews = engine.openExisting(path.toString())
        FileResource(views, path)
    }
}
