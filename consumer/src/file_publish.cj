package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.fs.FilePublishMode
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.{LinuxDirectory, LinuxEngine, LinuxProbe}
import std.fs.{Directory, File, Path, remove}
import std.posix.symlink

foreign func mkfifo(path: CString, mode: UInt32): Int32
foreign func ol_p1_await_commit(): Int32
foreign func ol_test_stage_aborts(): Int32

private func snapshotChecks(root: LinuxDirectory, path: String, probe: LinuxProbe): Unit {
    let options = IOOptions()
    for (name in ["", ".", "..", "a/b", "x\\y", "a\u{0}b", "a\u{7f}"]) {
        try {
            root.readFileBytes(name, 10, options: options)
            throw IllegalStateException("invalid name accepted")
        } catch (_: IllegalArgumentException) { () }
    }
    let file = path + "/note"
    File.writeTo(file, "abc".toArray())
    expectIO(IOErrorKind.LimitExceeded, 0, { => root.readFileBytes("note", 2, options: options); () })
    for (replacement in ["abcdef", "a"]) {
        File.writeTo(file, "abc".toArray())
        probe.arm(LinuxProbe.AfterIO)
        let task = spawnScoped { root.readFileBytes("note", 3, options: options) }
        probe.waitHit()
        try { File.writeTo(file, replacement.toArray()) } finally { probe.release() }
        if (replacement.size > 3) {
            require(String.fromUtf8(task.await()) == "abc", "growth crossed opening extent")
        } else { expectIO(IOErrorKind.UnexpectedEof, 1, { => task.await(); () }) }
    }
    Directory.create(path + "/dir")
    require(symlink(file, path + "/link") == 0 && symlink(path + "/absent", path + "/dangling") == 0, "symlinks")
    // The libc name is owned only until synchronous mkfifo returns.
    let fifo = unsafe { LibC.mallocCString(path + "/fifo") }
    try { require(unsafe { mkfifo(fifo, 0x180) } == 0, "fifo") } finally { unsafe { LibC.free(fifo.getChars()) } }
    for (name in ["dir", "fifo", "link", "dangling"]) {
        try {
            root.readFileBytes(name, 3, options: options)
            throw IllegalStateException("non-regular input accepted")
        } catch (_: IOException) { () }
        try {
            root.writeAtomically(name, ByteView.empty, FilePublishMode.Replace, { => () }, options: options)
            throw IllegalStateException("non-regular target replaced")
        } catch (_: IOException) { () }
        remove(path + "/" + name)
    }
}

private func partialStage(root: LinuxDirectory, path: String, probe: LinuxProbe): Unit {
    let file = path + "/note"
    File.writeTo(file, "old".toArray())
    let checks = [0]
    let committed = [0]
    probe.arm(LinuxProbe.AfterIO)
    let task = spawnScoped {
        try {
            root.writeAtomically("note", ByteView("new"), FilePublishMode.Replace, { => checks[0]++ }, options: IOOptions())
            committed[0]++
            throw IllegalStateException("partial stage was published")
        } catch (error: IOException) { error.transferred }
    }
    probe.waitHit()
    try { probe.injectFailure(5) } finally { probe.release() }
    let partial = task.await()
    let temporary = Directory.readFrom(path).size - 1
    let original = if (String.fromUtf8(File.readFrom(file)) == "old") { "kept" } else { "lost" }
    require(partial == 2 && checks[0] == 0 && temporary == 0 && original == "kept", "partial stage cleanup")
    println("[publish] partial=${partial} committed=${committed[0]} original=${original} temporary=${temporary}")
}

private func replaceStage(path: String): String {
    for (entry in Directory.readFrom(path)) {
        if (entry.name == "note") { continue }
        let temporary = path + "/" + entry.name
        remove(temporary)
        File.writeTo(temporary, "other".toArray())
        return temporary
    }
    throw IllegalStateException("missing staged file")
}

private func stageIdentity(root: LinuxDirectory, path: String): Unit {
    let foreignName = [""]
    try {
        root.writeAtomically("note", ByteView("new"), FilePublishMode.Replace, { =>
            foreignName[0] = replaceStage(path)
        }, options: IOOptions())
        throw IllegalStateException("replacement stage was published")
    } catch (error: IOException) {
        require(error.transferred == 3 && error.causes.size == 2, "publish and cleanup identity errors")
    }
    require(String.fromUtf8(File.readFrom(foreignName[0])) == "other", "foreign replacement removed")
    remove(foreignName[0])
    require(String.fromUtf8(File.readFrom(path + "/note")) == "old", "foreign replacement published")
}

private func callbackAbort(root: LinuxDirectory, path: String, mode: FilePublishMode,
    refuse: () -> Unit): Unit {
    let before = unsafe { ol_test_stage_aborts() }
    let foreignName = [""]
    try {
        root.writeAtomically("note", ByteView("new"), mode, { =>
            foreignName[0] = replaceStage(path)
            refuse()
        }, options: IOOptions())
        throw IllegalStateException("published after callback failure")
    } finally {
        require(unsafe { ol_test_stage_aborts() } == before + 1, "callback did not abort exactly once")
        require(String.fromUtf8(File.readFrom(foreignName[0])) == "other", "abort removed replacement")
        remove(foreignName[0])
    }
}

private func callbackFailures(root: LinuxDirectory, path: String): Unit {
    let before = unsafe { ol_test_stage_aborts() }
    var attached: Int64 = 0
    for (mode in [FilePublishMode.CreateOnly, FilePublishMode.Replace]) {
        let replace = if (let FilePublishMode.Replace <- mode) { true } else { false }
        if (replace) { File.writeTo(path + "/note", "old".toArray()) }
        let prior = IllegalStateException("prior cause")
        let io = IOException(IOErrorKind.InvalidData, 7, nativeStatus: 22, causes: [prior])
        io.causedBy = Some(prior)
        let refusals: Array<Exception> = [IllegalArgumentException("conflict"), io]
        for (primary in refusals) {
            let old = primary.causedBy
            try {
                callbackAbort(root, path, mode, { => throw primary })
            } catch (error: Exception) {
                require(refEq(error, primary), "callback exception replaced")
                let cleanup = (error.causedBy.getOrThrow() as IOException).getOrThrow()
                require(cleanup.kind == IOErrorKind.Other && cleanup.nativeStatus == 116 &&
                    cleanup.transferred == 0, "missing abort ESTALE")
                if (let Some(cause) <- old) {
                    require(refEq(cleanup.causedBy.getOrThrow(), cause), "lost prior callback cause")
                } else { require(cleanup.causedBy.isNone(), "unexpected extra cause") }
                attached++
            }
        }
        require(io.kind == IOErrorKind.InvalidData && io.transferred == 7 && io.nativeStatus == 22 &&
            io.causes.size == 1 && refEq(io.causes[0], prior), "callback I/O details changed")
        let fatal = p1AllocationError()
        try {
            callbackAbort(root, path, mode, { => throw fatal })
        } catch (error: Error) { require(refEq(error, fatal), "callback Error replaced") }
        if (replace) {
            require(String.fromUtf8(File.readFrom(path + "/note")) == "old", "abort changed original")
        } else { require(Directory.readFrom(path).size == 0, "abort created target") }
        root.writeAtomically("note", ByteView("retry"), mode, { => () }, options: IOOptions())
        require(String.fromUtf8(File.readFrom(path + "/note")) == "retry", "retry after abort failed")
        remove(path + "/note")
    }
    let aborts = unsafe { ol_test_stage_aborts() } - before
    require(attached == 4 && aborts == 6, "missing callback failures")
    println("[publish] callback aborts=${aborts} attached=${attached}")
}

private func stageFailures(root: LinuxDirectory, path: String, probe: LinuxProbe): Unit {
    // Empty writes have no data request. The first worker barrier is flush.
    probe.arm(LinuxProbe.AfterIO)
    let flushing = spawnScoped {
        try {
            root.writeAtomically("note", ByteView.empty, FilePublishMode.Replace, { => () }, options: IOOptions())
            throw IllegalStateException("published after flush failure")
        } catch (error: IOException) { error }
    }
    probe.waitHit()
    try {
        unsafe { ol_p1_arm(3) }
        probe.injectFailure(28)
    } finally { probe.release() }
    let failure = flushing.await()
    require(failure.nativeStatus == 28 && failure.transferred == 0 && failure.causes.size == 2,
        "flush and close error chain lost")
    let causes = failure.causes
    match ((causes[0] as IOException, causes[1] as IOException)) {
        case (Some(primary), Some(cleanup)) =>
            require(primary.nativeStatus == 28 && cleanup.nativeStatus == 5, "close displaced flush failure")
        case _ => throw IllegalStateException("missing native errors")
    }
    unsafe { ol_p1_arm(3) }
    try {
        root.writeAtomically("note", ByteView("bad"), FilePublishMode.Replace, { => () }, options: IOOptions())
        throw IllegalStateException("published after close failure")
    } catch (error: IOException) {
        require(error.nativeStatus == 5 && error.transferred == 3, "close lost accepted progress")
    }
    require(String.fromUtf8(File.readFrom(path + "/note")) == "old" && Directory.readFrom(path).size == 1,
        "failed stage changed target or leaked")
}

private func publishChecks(root: LinuxDirectory, path: String): Unit {
    let file = path + "/race"
    let source = CancellationSource()
    let options = IOOptions(token: source.token)
    let cause = IllegalStateException("application refused publication")
    let prior = IllegalArgumentException("application input")
    cause.causedBy = Some(prior)
    try {
        root.writeAtomically("race", ByteView.empty, FilePublishMode.CreateOnly, { => throw cause }, options: options)
        throw IllegalStateException("callback refusal ignored")
    } catch (error: IllegalStateException) {
        require(refEq(error, cause) && refEq(error.causedBy.getOrThrow(), prior), "recheck failure identity")
    }
    let race = try {
        root.writeAtomically("race", ByteView.empty, FilePublishMode.CreateOnly,
            { => File.writeTo(file, "other".toArray()) }, options: options)
        "overwritten"
    } catch (error: IOException) {
        require(error.nativeStatus == 17, "expected EEXIST")
        "refused"
    }
    expectIO(IOErrorKind.Cancelled, 3, { =>
        root.writeAtomically("race", ByteView("new"), FilePublishMode.Replace, { => source.cancel(); () }, options: options)
    })
    require(String.fromUtf8(File.readFrom(file)) == "other", "lost external creation")
    let checks = [0]
    let late = CancellationSource()
    unsafe { ol_p1_arm(5) }
    let saving = spawnScoped {
        root.writeAtomically("race", ByteView("new"), FilePublishMode.Replace, { =>
            checks[0]++
            expectIO(IOErrorKind.Busy, 0, { =>
                root.writeAtomically("race", ByteView.empty, FilePublishMode.Replace, { => () }, options: IOOptions())
            })
        }, options: IOOptions(token: late.token))
    }
    try {
        require(unsafe { ol_p1_await_commit() } == 1, "rename did not commit")
        late.cancel()
    } finally { unsafe { ol_p1_release() } }
    saving.await()
    let replaced = if (String.fromUtf8(File.readFrom(file)) == "new") { 1 } else { 0 }
    require(race == "refused" && replaced == 1 && checks[0] == 1 && Directory.readFrom(path).size == 2,
        "replacement or staging cleanup failed")
    println("[publish] create-race=${race} replace=${replaced} rechecked=${checks[0]}")
}

func fsPublish(engine: LinuxEngine, probe: LinuxProbe, fixture: String): Unit {
    let path = Directory.createTemp(Path(fixture).parent).toString()
    try {
        let root = engine.openDirectory(path)
        try {
            spawnScoped {
                let cancelled = CancellationSource()
                cancelled.cancel()
                expectIO(IOErrorKind.Cancelled, 0, { =>
                    root.writeAtomically("note", ByteView.empty, FilePublishMode.CreateOnly, { => () },
                        options: IOOptions(token: cancelled.token))
                })
                try {
                    root.writeAtomically("note", ByteView.empty, FilePublishMode.CreateOnly, { => () },
                        options: IOOptions(deadline: Some(ManualClock().now())))
                    throw IllegalStateException("foreign deadline accepted")
                } catch (_: IllegalArgumentException) { () }
                require(Directory.readFrom(path).size == 0, "rejected publication created a file")
                earlyPublishChecks(root, path)
                callbackFailures(root, path)
                snapshotChecks(root, path, probe)
                partialStage(root, path, probe)
                stageFailures(root, path, probe)
                stageIdentity(root, path)
                publishChecks(root, path)
            }.await()
        } finally { root.close() }
        spawnScoped { expectIO(IOErrorKind.Closed, 0, { => root.readFileBytes("note", 3, options: IOOptions()); () }) }.await()
    } finally { remove(path, recursive: true) }
}
