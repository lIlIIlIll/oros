package oros_linux_http_files

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{HttpFileErrorCode, HttpFileException, HttpFileUpload}
import oros.io.{EngineLimits, IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros_linux.{LinuxEngine, LinuxEngineEvent}
import std.env.getVariable
import std.fs.{Directory, FileInfo, removeIfExists}
import std.sync.{AtomicBool, Monitor}
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func ol_http_upload_reset(op: Int32): Unit
    func ol_http_upload_await(event: Int32): Int32
    func ol_http_upload_count(event: Int32): Int32
    func ol_http_upload_release(): Unit
}

private let WriteCall: Int32 = 1
private let PrepareCall: Int32 = 2
private let PublishCall: Int32 = 3
private let AbortCall: Int32 = 4
private let SealWait: Int32 = 5
private let FollowerWait: Int32 = 6
private let AbortCompleted: Int32 = 7
private let PrepareCompleted: Int32 = 8
private let BeginCall: Int32 = 9

private func requireBusy(action: () -> Unit): Unit {
    let e = @AssertThrows[IOException](action())
    @Assert(e.kind == IOErrorKind.Busy && e.transferred == 0)
}

private func requireCount(event: Int32, count: Int32): Unit {
    @Assert(unsafe { ol_http_upload_count(event) }, count)
}

private func awaitCall(event: Int32): Unit {
    @Assert(unsafe { ol_http_upload_await(event) }, 0)
}

private func requireNoStage(work: String): Unit {
    Directory.walk(work, { entry: FileInfo =>
        @Assert(!entry.name.startsWith(".wirestack-upload-"))
        true
    })
}

private func rejectSealed(upload: HttpFileUpload): Unit {
    let blocked = @AssertThrows[HttpFileException](upload.write(ByteView("new"), options: IOOptions()))
    @Assert(blocked.code == HttpFileErrorCode.StorageFailure)
    let commit = @AssertThrows[HttpFileException](upload.commit(options: IOOptions()))
    @Assert(commit.code == HttpFileErrorCode.StorageFailure)
}

private func duringWrite(root: LinuxHttpFileRoot, work: String): Unit {
    let upload = root.beginUpload("written-but-aborted", 8)
    unsafe { ol_http_upload_reset(WriteCall) }
    let writer = spawnScoped { => upload.write(ByteView("abc"), options: IOOptions()) }
    try {
        awaitCall(WriteCall)
        requireBusy({ => upload.write(ByteView("overlap"), options: IOOptions()) })
        requireBusy({ => upload.commit(options: IOOptions()) })
        requireCount(WriteCall, 1)
        requireCount(PrepareCall, 0)
        let aborter = spawnScoped { => upload.abort() }
        try {
            awaitCall(SealWait)
            rejectSealed(upload)
            requireCount(AbortCall, 0)
            requireCount(WriteCall, 1)
        } finally { unsafe { ol_http_upload_release() } }
        writer.await()
        aborter.await()
        requireCount(AbortCompleted, 1)
        requireCount(AbortCall, 1)
        requireCount(0, 0)
        let absent = @AssertThrows[HttpFileException](root.openRead("written-but-aborted", 8))
        @Assert(absent.code == HttpFileErrorCode.NotFound)
        requireNoStage(work)
        upload.abort()
        requireCount(AbortCall, 1)
        requireCount(AbortCompleted, 1)
    } finally {
        unsafe { ol_http_upload_release() }
        try { writer.await() } finally { upload.abort() }
    }
}

private func publishConflict(root: LinuxHttpFileRoot, filename: String): Unit {
    let prior = root.beginUpload(filename, 8)
    try { prior.write(ByteView("old"), options: IOOptions()); prior.commit(options: IOOptions()) } finally { prior.abort() }
}

private func duringPublish(root: LinuxHttpFileRoot, work: String, conflict: Bool): Unit {
    let filename = if (conflict) { "conflict" } else { "published" }
    let upload = root.beginUpload(filename, 8)
    upload.write(ByteView("new"), options: IOOptions())
    // Publish the competing target after the primary staging acquisition.
    if (conflict) { publishConflict(root, filename) }
    unsafe { ol_http_upload_reset(PublishCall) }
    let committer = spawnScoped { =>
        try { upload.commit(options: IOOptions()); None<HttpFileErrorCode> }
        catch (e: HttpFileException) { Some(e.code) }
    }
    try {
        awaitCall(PublishCall)
        let aborter = spawnScoped { => upload.abort() }
        try {
            awaitCall(SealWait)
            rejectSealed(upload)
            requireCount(AbortCall, 0)
        } finally { unsafe { ol_http_upload_release() } }
        @Assert(committer.await() == (if (conflict) { Some(HttpFileErrorCode.AlreadyExists) }
            else { None<HttpFileErrorCode> }))
        aborter.await()
        requireCount(AbortCompleted, if (conflict) { 1 } else { 0 })
        requireCount(AbortCall, if (conflict) { 1 } else { 0 })
        requireCount(PrepareCall, 1)
        requireCount(PublishCall, 1)
        requireCount(0, 0)
        let file = root.openRead(filename, 8)
        try {
            @Assert(file.length, 3)
            let expected = if (conflict) { "old".toArray() } else { "new".toArray() }
            let actual = Array<Byte>(3, repeat: 0)
            @Assert(file.content.read(actual, options: IOOptions()), 3)
            @Assert(actual, expected)
        } finally { file.content.close(options: IOOptions()) }
        requireNoStage(work)
    } finally {
        unsafe { ol_http_upload_release() }
        try { let _ = committer.await() } finally { upload.abort() }
    }
}

private func abortFollower(root: LinuxHttpFileRoot, work: String): Unit {
    let upload = root.beginUpload("follower", 8)
    unsafe { ol_http_upload_reset(AbortCall) }
    let owner = spawnScoped { => upload.abort() }
    let returned = AtomicBool(false)
    try {
        awaitCall(AbortCall)
        let follower = spawnScoped {
            upload.abort()
            let cleanupAtReturn = unsafe { ol_http_upload_count(AbortCompleted) }
            returned.store(true)
            cleanupAtReturn
        }
        try {
            awaitCall(FollowerWait)
            @Assert(!returned.load())
            requireCount(AbortCall, 1)
            requireCount(AbortCompleted, 0)
        } finally { unsafe { ol_http_upload_release() } }
        owner.await()
        @Assert(follower.await(), 1)
        requireCount(AbortCall, 1)
        requireCount(0, 0)
        requireNoStage(work)
    } finally {
        unsafe { ol_http_upload_release() }
        try { owner.await() } finally { upload.abort() }
    }
}

@Test
func stagedUploadAbortWaitsForExactlyOneNativeOwner(): Unit {
    let work = Directory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
    try {
        let provider = LinuxEngine(EngineLimits(32768, 2, 3), 4096, 8192)
        try {
            spawnScoped {
                let root = LinuxHttpFileRoot(provider.openDirectory(work))
                try {
                    duringWrite(root, work)
                    duringPublish(root, work, false)
                    duringPublish(root, work, true)
                    abortFollower(root, work)
                    println("PASS optional native upload write, success/conflict publication and joined abort")
                } finally { root.close() }
            }.await()
        } finally { provider.shutdown() }
    } finally { removeIfExists(work, recursive: true) }
}

private enum DurabilityStop {
    | Cancellation
    | Deadline
    | CancellationWithExisting
}

private func verifyStopAfterDurability(root: LinuxHttpFileRoot, work: String, clock: ManualClock,
    scenario: DurabilityStop): Unit {
    let filename = match (scenario) {
        case Cancellation => "abort-durable"
        case Deadline => "expire-durable"
        case CancellationWithExisting => "competing-durable"
    }
    let upload = root.beginUpload(filename, 16)
    upload.write(ByteView("replacement"), options: IOOptions())
    if (let DurabilityStop.CancellationWithExisting <- scenario) { publishConflict(root, filename) }
    let stop = CancellationSource()
    let (options, expected) = match (scenario) {
        case Deadline => (IOOptions(deadline: Some(clock.now() + Duration.second)), IOErrorKind.TimedOut)
        case _ => (IOOptions(token: stop.token), IOErrorKind.Cancelled)
    }
    unsafe { ol_http_upload_reset(PrepareCompleted) }
    let committing = spawnScoped { upload.commit(options: options) }
    try {
        try {
            awaitCall(PrepareCompleted)
            requireCount(PublishCall, 0)
            if (let DurabilityStop.Deadline <- scenario) { clock.advance(Duration.second) } else { stop.cancel() }
        } finally { unsafe { ol_http_upload_release() } }
        let failure = @AssertThrows[IOException](committing.await())
        @Assert(failure.kind == expected && failure.transferred == 0)
        requireCount(PrepareCall, 1)
        requireCount(PrepareCompleted, 1)
        requireCount(PublishCall, 0)
        requireCount(AbortCompleted, 1)
        rejectSealed(upload)
        if (let DurabilityStop.CancellationWithExisting <- scenario) {
            let file = root.openRead(filename, 16)
            try {
                let original = Array<Byte>(3, repeat: 0)
                @Assert(file.length, 3)
                @Assert(file.content.read(original, options: IOOptions()), 3)
                @Assert(original, "old".toArray())
            } finally { file.content.close(options: IOOptions()) }
        } else {
            let absent = @AssertThrows[HttpFileException](root.openRead(filename, 16))
            @Assert(absent.code == HttpFileErrorCode.NotFound)
        }
        requireNoStage(work)
    } finally {
        unsafe { ol_http_upload_release() }
        upload.abort()
    }
}

@Test
func stagedUploadChecksStopAfterDurabilityBeforePublication(): Unit {
    let work = Directory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
    let clock = ManualClock()
    try {
        let provider = LinuxEngine(EngineLimits(32768, 2, 3), 4096, 8192, clock: clock)
        try {
            spawnScoped {
                let root = LinuxHttpFileRoot(provider.openDirectory(work))
                try {
                    for (scenario in [DurabilityStop.Cancellation, DurabilityStop.Deadline,
                        DurabilityStop.CancellationWithExisting]) {
                        verifyStopAfterDurability(root, work, clock, scenario)
                    }
                    println("PASS optional upload checks cancellation and deadline after real durability")
                } finally { root.close() }
            }.await()
        } finally { provider.shutdown() }
    } finally { removeIfExists(work, recursive: true) }
}

private class ProbeLatch {
    private let gate = Monitor()
    private var opened = false

    func open(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }

    func wait(): Unit {
        synchronized(gate) {
            while (!opened) {
                if (!gate.wait(timeout: Duration.second * 4)) { throw IllegalStateException("Probe handoff timed out") }
            }
        }
    }
}

private class CallbackWake <: WakeToken {
    private let wrapped: WakeToken
    private let callback: () -> Unit

    init(wrapped: WakeToken, callback: () -> Unit) {
        this.wrapped = wrapped
        this.callback = callback
    }

    public func cancelWake(): Unit {
        wrapped.cancelWake()
        callback()
    }
}

private class CallbackClock <: Clock {
    private let manual = ManualClock()
    private let gate = Monitor()
    private var sample: ?() -> Unit = None
    private var register: ?() -> Unit = None
    private var cancel: ?() -> Unit = None

    func onNextSample(callback: () -> Unit): Unit { synchronized(gate) { sample = Some(callback) } }
    func onNextRegistration(callback: () -> Unit): Unit { synchronized(gate) { register = Some(callback) } }
    func onNextRetirement(callback: () -> Unit): Unit { synchronized(gate) { cancel = Some(callback) } }

    public func now(): MonotonicInstant {
        let action = synchronized(gate) { let before = sample; sample = None; before }
        if (let Some(callback) <- action) { callback() }
        manual.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let (before, retirement) = synchronized(gate) {
            let previous = (register, cancel)
            register = None
            cancel = None
            previous
        }
        if (let Some(callback) <- before) { callback() }
        let token = manual.scheduleWake(at, onDue)
        if (let Some(callback) <- retirement) { return CallbackWake(token, callback) }
        token
    }
}

private func stageClockMayCloseRoot(provider: LinuxEngine, work: String, clock: CallbackClock): Unit {
    let root = LinuxHttpFileRoot(provider.openDirectory(work))
    try {
        let options = IOOptions(deadline: Some(clock.now() + Duration.second))
        let original = IOException(IOErrorKind.Other, 0, nativeStatus: 13)
        clock.onNextSample({ => throw original })
        let thrown = @AssertThrows[IOException](root.beginUpload("no-preflight", 16, options: options))
        @Assert(refEq(thrown, original))
        clock.onNextSample({ => root.close() })
        let closed = @AssertThrows[HttpFileException](root.beginUpload("no-reentry", 16, options: options))
        @Assert(closed.code == HttpFileErrorCode.StorageFailure)
        @Assert(root.isClosed())
        requireCount(BeginCall, 0)
        requireNoStage(work)
    } finally { root.close() }
}

private func closeFencesBeforeClockRegistrationReturns(provider: LinuxEngine, work: String,
    clock: CallbackClock): Unit {
    let directory = provider.openDirectory(work)
    let root = LinuxHttpFileRoot(directory)
    let registration = ProbeLatch()
    let release = ProbeLatch()
    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
    clock.onNextRegistration({ => registration.open(); release.wait() })
    let closing = spawnScoped { directory.close(options: options) }
    try {
        registration.wait()
        @Assert(!root.isClosed())
        let read = @AssertThrows[IOException](directory.openRead("absent", 16))
        @Assert(read.kind == IOErrorKind.Closed && read.transferred == 0)
        let stage = @AssertThrows[HttpFileException](root.beginUpload("not-admitted", 16))
        @Assert(stage.code == HttpFileErrorCode.StorageFailure)
        requireCount(BeginCall, 0)
    } finally {
        release.open()
        closing.await()
    }
    @Assert(root.isClosed())
}

private func uploadClockDoesNotJoinItself(provider: LinuxEngine, work: String, clock: CallbackClock): Unit {
    let root = LinuxHttpFileRoot(provider.openDirectory(work))
    try {
        let upload = root.beginUpload("clock-reentry", 16)
        try {
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            clock.onNextSample({ => upload.abort() })
            let _ = @AssertThrows[IllegalStateException](upload.commit(options: options))
            requireCount(PrepareCall, 0)
            requireCount(AbortCall, 0)
            upload.write(ByteView("survived"), options: IOOptions())
        } finally { upload.abort() }
        requireCount(AbortCompleted, 1)
        requireNoStage(work)
    } finally { root.close() }
}

@Test
func rootFencePrecedesCloseDispatchAndStageClockCallbacks(): Unit {
    let work = Directory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
    let clock = CallbackClock()
    try {
        let provider = LinuxEngine(EngineLimits(32768, 2, 3), 4096, 8192, clock: clock)
        try {
            // Only reset the counters here. No participant in this scenario
            // releases a parked prepare, including during the next case's setup.
            unsafe {
                ol_http_upload_reset(PrepareCompleted)
                ol_http_upload_release()
            }
            spawnScoped {
                stageClockMayCloseRoot(provider, work, clock)
                closeFencesBeforeClockRegistrationReturns(provider, work, clock)
                uploadClockDoesNotJoinItself(provider, work, clock)
            }.await()
            println("PASS rooted file checks callbacks before leases and seals before native close dispatch")
        } finally { provider.shutdown() }
    } finally { removeIfExists(work, recursive: true) }
}

@Test
func downloadPreservesClockRegistrationFailureWithoutLookup(): Unit {
    let work = Directory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
    let clock = CallbackClock()
    try {
        let provider = LinuxEngine(EngineLimits(32768, 2, 3), 4096, 8192, clock: clock)
        try {
            spawnScoped {
                let root = LinuxHttpFileRoot(provider.openDirectory(work))
                try {
                    publishConflict(root, "owned")
                    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                    let original = IOException(IOErrorKind.Other, 0, nativeStatus: 13)
                    let before = provider.counter(LinuxEngineEvent.Syscalls)
                    clock.onNextRegistration({ => throw original })
                    let actual = @AssertThrows[IOException](root.openRead("owned", 16, options: options))
                    @Assert(refEq(actual, original))
                    @Assert(provider.counter(LinuxEngineEvent.Syscalls), before)
                    let file = root.openRead("owned", 16)
                    @Assert(file.length, 3)
                    file.content.close(options: IOOptions())
                    let missing = @AssertThrows[HttpFileException](root.openRead("absent", 16))
                    @Assert(missing.code == HttpFileErrorCode.NotFound)
                } finally { root.close() }
            }.await()
        } finally { provider.shutdown() }
    } finally { removeIfExists(work, recursive: true) }
    println("PASS download clock registration preserves exception identity with zero lookup")
}

@Test
func downloadWakeRetirementCannotJoinItsDispatcher(): Unit {
    let work = Directory.createTemp(getVariable("TMPDIR").getOrThrow()).toString()
    let clock = CallbackClock()
    try {
        let provider = LinuxEngine(EngineLimits(32768, 2, 3), 4096, 8192, clock: clock)
        try {
            spawnScoped {
                let root = LinuxHttpFileRoot(provider.openDirectory(work))
                try {
                    publishConflict(root, "owned")
                    let rejected = AtomicBool(false)
                    let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                    clock.onNextRetirement({ =>
                        try { root.close() }
                        catch (_: IllegalStateException) { rejected.store(true) }
                    })
                    let file = root.openRead("owned", 16, options: options)
                    try { @Assert(rejected.load() && !root.isClosed() && file.length == 3) }
                    finally { file.content.close(options: IOOptions()) }
                } finally { root.close() }
                @Assert(root.isClosed())
            }.await()
        } finally { provider.shutdown() }
    } finally { removeIfExists(work, recursive: true) }
    println("PASS download dispatcher rejects reentrant joined root close before side effects")
}
