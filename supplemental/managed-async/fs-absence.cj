package fs_surface_probe

import oros.fs.{FileResource, FileBackend, openWith}
import oros.path.Path
import std.fs.OpenMode as StdOpenMode

func thirdClose(file: FileResource): Unit { file.close() }
func wrongMode(backend: FileBackend, path: Path, mode: StdOpenMode): FileResource {
    openWith(Some(backend), path, mode)
}
