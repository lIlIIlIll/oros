package oros_fs_example

import oros.fs.*
import oros.io.{IOErrorKind, IOException}
import oros.path.Path

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectIllegal(body: () -> Unit): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("Expected IllegalArgumentException")
}

func expectMissingBackend(body: () -> Unit): Unit {
    try {
        body()
    } catch (e: IOException) {
        /*
         * The failure must name the backend, not the file: a packaging mistake
         * that reads as "no such file" sends the caller hunting for the wrong
         * problem.
         */
        require(e.kind == IOErrorKind.Other, "wrong kind for a missing backend")
        require(e.transferred == 0, "a missing backend reported progress")
        require(e.message.contains("backend"), "the message does not mention the backend")
        return
    }
    throw IllegalStateException("A missing backend was not reported")
}

/*
 * A backend that records what it was asked to open. Its `open` would have to
 * produce `FileViews`, which only a provider can, so every case here is a
 * refusal: the interesting property is that `open` is never reached.
 */
class RecordedBackend <: FileBackend {
    private var opens: Int64 = 0
    private var lastMode: Option<OpenMode> = None

    public prop supportedModes: Array<OpenMode> {
        get() { [OpenMode.ReadWrite] }
    }

    public func open(path: Path, mode: OpenMode): FileResource {
        opens++
        lastMode = Some(mode)
        throw IllegalStateException("the library should have refused this mode before open")
    }

    prop openCount: Int64 { get() { opens } }

    prop sawAnyMode: Bool { get() { lastMode.isSome() } }
}

/* FS-ABSENT: no backend is a backend outcome, not a caller convention. */
func missingBackend(): Unit {
    expectMissingBackend({ => openWith(None, Path("/tmp/oros-fs-absent"), OpenMode.ReadWrite); () })
    expectMissingBackend({ => openWith(None, Path(""), OpenMode.ReadOnly); () })
    println("[fs] absent backend=reported kind=other opens=0")
}

/*
 * FS-OPEN refusal half: every mode the backend did not declare is refused by
 * the library, before `open`, so no resource is touched and no partial side
 * effect can exist.
 */
func refusedModes(): Unit {
    let backend = RecordedBackend()
    let path = Path("/tmp/oros-fs-refused")
    var refused: Int64 = 0
    for (mode in [OpenMode.ReadOnly, OpenMode.Create, OpenMode.CreateNew, OpenMode.Append, OpenMode.Truncate]) {
        expectIllegal({ => openWith(Some(backend), path, mode); () })
        refused++
    }
    require(refused == 5, "not every undeclared mode was refused")
    require(backend.openCount == 0, "a refused mode still reached the backend")
    require(!backend.sawAnyMode, "a refused mode was passed to open")
    println("[fs] refused modes=5 opens=0 side-effects=0")
}

/*
 * The declared mode still passes the library's check and reaches the backend.
 * It fails in `open` only because this fixture has no provider to bind, which
 * is exactly the boundary being asserted: the library stops at the backend.
 */
func declaredModeReachesBackend(): Unit {
    let backend = RecordedBackend()
    let reached = try {
        openWith(Some(backend), Path("/tmp/oros-fs-declared"), OpenMode.ReadWrite)
        false
    } catch (e: IllegalStateException) {
        e.message.contains("should have refused")
    }
    require(reached, "the declared mode never reached the backend")
    require(backend.openCount == 1, "the declared mode reached the backend more than once")
    println("[fs] declared mode=readwrite reached-backend=1")
}

main(): Int64 {
    missingBackend()
    refusedModes()
    declaredModeReachesBackend()
    println("PASS fs")
    0
}
