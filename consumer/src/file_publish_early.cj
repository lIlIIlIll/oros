package oros_consumer

import oros.bytes.ByteView
import oros.fs.FilePublishMode
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxDirectory
import std.fs.{Directory, File, remove}

foreign func ol_test_arm_stage(fault: Int32): Unit

private func checkEarlyFailure(error: IOException, expected: Array<Int32>): Unit {
    require(error.kind == IOErrorKind.Other && error.nativeStatus == expected[0] && error.transferred == 0,
        "early publish lost the primary error or reported progress")
    let causes = error.causes
    let count = if (expected.size == 1) { 0 } else { expected.size }
    require(causes.size == count, "unexpected number of stage cleanup errors")
    for (i in 0..count) {
        match (causes[i] as IOException) {
            case Some(cause) => require(cause.nativeStatus == expected[i] && cause.transferred == 0,
                "stage cleanup error out of order")
            case None => throw IllegalStateException("missing stage I/O cause")
        }
    }
}

private func checkEarlyNames(dir: String, target: ?String, residual: ?String): ?String {
    var foundTarget: ?String = None
    var foundExtra: ?String = None
    for (entry in Directory.readFrom(dir)) {
        let content = String.fromUtf8(File.readFrom(dir + "/" + entry.name))
        if (entry.name == "note") {
            foundTarget = Some(content)
        } else {
            require(foundExtra.isNone(), "multiple leftover stage names")
            foundExtra = Some(content)
        }
    }
    require(foundTarget == target && foundExtra == residual, "wrong publish target or stage residue")
    foundExtra
}

private func earlyAttempt(root: LinuxDirectory, dir: String, replace: Bool, fault: Int32,
    errors: Array<Int32>, residual: ?String): (Bool, Bool) {
    let mode = if (replace) { FilePublishMode.Replace } else { FilePublishMode.CreateOnly }
    if (replace) { File.writeTo(dir + "/note", "old".toArray()) }
    let calls = [0]
    let before = { => calls[0]++ }
    unsafe { ol_test_arm_stage(fault) }
    let failure = try {
        root.writeAtomically("note", ByteView("new"), mode, before, options: IOOptions())
        throw IllegalStateException("early failure unexpectedly published")
    } catch (error: IOException) { error }
    checkEarlyFailure(failure, errors)
    require(calls[0] == 0, "early failure reached recheck")
    let extra = checkEarlyNames(dir, if (replace) { Some("old") } else { None }, residual)
    // Retry with any residual still present; only the fixture removes it afterwards.
    root.writeAtomically("note", ByteView("retry"), mode, before, options: IOOptions())
    require(calls[0] == 1, "same-root retry did not commit once")
    _ = checkEarlyNames(dir, Some("retry"), residual)
    for (entry in Directory.readFrom(dir)) { remove(dir + "/" + entry.name) }
    (extra == Some("other"), failure.causes.size > 0)
}

func earlyPublishChecks(root: LinuxDirectory, dir: String): Unit {
    // Linux errno sequence: primary, then only the cleanup calls that failed.
    // The first ten IDs preserve the original C1 experiment's fault positions.
    let cases: Array<(Int32, Array<Int32>, ?String)> = [
        (1, [12], None),                 // stage allocation
        (2, [24], None),                 // directory duplicate
        (3, [5], None),                  // directory identity
        (4, [28], None),                 // exclusive create
        (5, [5], None),                  // recovered fd identity, removed
        (6, [5, 116], Some("other")),    // replaced before recovery
        (7, [24], None),                 // inode pin
        (8, [24, 116], Some("other")),   // replaced before pin
        (9, [12], None),                 // file allocation
        (10, [12, 13], Some("")),        // denied unlink
        (11, [5, 75], Some("")),         // neither fd identity query succeeds
        (12, [24, 5], Some("")),         // directory entry cannot be verified
        (13, [5, 13], Some("")),         // recovery succeeds, unlink denied
        (14, [12, 13, 5, 28, 122], Some("")) // unlink and three late close errors
    ]
    for (replace in [false, true]) {
        var retries: Int64 = 0
        var foreignKept: Int64 = 0
        var reported: Int64 = 0
        for ((fault, errors, residual) in cases) {
            let (kept, chained) = earlyAttempt(root, dir, replace, fault, errors, residual)
            retries++
            if (kept) { foreignKept++ }
            if (chained) { reported++ }
        }
        println("[publish] early replace=${replace} retries=${retries} foreign=${foreignKept} chains=${reported}")
    }
}
