package oros_linux_os

import oros.os.{FileSystem, LockMode, OsException}
import oros.path.Path
import std.env.getTempDirectory
import std.fs.{Directory, SymbolicLink, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private func withTemporary(body: (String) -> Unit): Unit {
    let base = Directory.createTemp(getTempDirectory()).toString()
    try { body(base) } finally { removeIfExists(base, recursive: true) }
}

@Test
func spaceReportsBytesAndMissingPathErrno(): Unit {
    let fs: FileSystem = LinuxFileSystem()
    withTemporary { base =>
        let snapshot = fs.space(Path(base))
        @Expect(snapshot.totalBytes > 0)
        @Expect(snapshot.freeBytes <= snapshot.totalBytes)
        @Expect(snapshot.availableBytes <= snapshot.freeBytes)
        let missing = @AssertThrows[OsException](fs.space(Path(base + "/absent")))
        @Expect(missing.nativeStatus, 2)
    }
    @ExpectThrows[IllegalArgumentException](OsException(0))
    @ExpectThrows[IllegalArgumentException](OsException(-1))
}

@Test
func sharedAndExclusiveLocksFollowOwnershipAndContendWithoutError(): Unit {
    let fs = LinuxFileSystem()
    withTemporary { base =>
        let path = Path(base + "/index.lock")
        let unsupported = @AssertThrows[OsException](fs.tryLock(Path(base), LockMode.Exclusive))
        @Expect(unsupported.nativeStatus > 0)
        let first = fs.tryLock(path, LockMode.Shared) ?? throw IllegalStateException("Missing shared lock")
        let second = fs.tryLock(path, LockMode.Shared) ?? throw IllegalStateException("Missing shared lock")
        @Expect(fs.tryLock(path, LockMode.Exclusive).isNone())
        second.close()
        second.close()
        @Expect(second.isClosed())
        @Expect(fs.tryLock(path, LockMode.Exclusive).isNone())
        first.close()
        let exclusive = fs.tryLock(path, LockMode.Exclusive) ?? throw IllegalStateException("Missing exclusive lock")
        // Reclosing a stale owner must not close a newly reused descriptor.
        first.close()
        second.close()
        @Expect(fs.tryLock(path, LockMode.Shared).isNone())
        @Expect(fs.tryLock(path, LockMode.Exclusive).isNone())
        exclusive.close()
        @Expect(exclusive.isClosed())
        @Expect(exists(path.toString()))
        let reused = fs.tryLock(path, LockMode.Exclusive) ?? throw IllegalStateException("Missing released lock")
        reused.close()
        @Expect(exists(path.toString()))
    }
}

@Test
func symlinkLockFilesAreRejected(): Unit {
    let fs = LinuxFileSystem()
    withTemporary { base =>
        let target = base + "/target"
        let link = base + "/link.lock"
        SymbolicLink.create(link, to: target)
        let rejected = @AssertThrows[OsException](fs.tryLock(Path(link), LockMode.Shared))
        @Expect(rejected.nativeStatus, 40)
        @Expect(!exists(target))
    }
}
