import oros.os.{FileSystem, LockMode, OsException}
import oros.path.Path
import oros_linux_os.LinuxFileSystem

private func check(ok: Bool, label: String): Unit {
    if (!ok) { throw IllegalStateException(label) }
}

main(args: Array<String>) {
    let fs: FileSystem = LinuxFileSystem()
    let root = Path(args[0])
    let file = root.join(Path("owner.lock"))
    let info = fs.space(root)
    check(info.totalBytes > 0 && info.availableBytes <= info.freeBytes, "Capacity")
    try {
        fs.tryLock(root.join(Path("absent/lock")), LockMode.Exclusive)
        throw IllegalStateException("Missing parent was treated as contention")
    } catch (failure: OsException) { check(failure.nativeStatus == 2, "Expected ENOENT") }
    let held = fs.tryLock(file, LockMode.Shared) ?? throw IllegalStateException("First lock")
    let first = spawn { held.close() }
    let second = spawn { held.close() }
    first.get()
    second.get()
    let replacement = fs.tryLock(file, LockMode.Exclusive) ?? throw IllegalStateException("Replacement")
    try {
        held.close()
        check(held.isClosed() && fs.tryLock(file, LockMode.Shared).isNone(), "Stale close")
    } finally { replacement.close() }
    println("PASS OS ENOENT, concurrent close and replacement lock")
}
