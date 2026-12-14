/* Selected Linux staging bridge. The upload owner originates in the optional
 * Oros HTTP file service adapted from Wirestack (see THIRD_PARTY_NOTICES.md). */
package oros_linux

@When[orosHttpFiles == "enabled"]
import oros.bytes.ByteView
@When[orosHttpFiles == "enabled"]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[orosHttpFiles == "enabled"]
import oros.time.Clock
@When[orosHttpFiles == "enabled"]
import std.sync.Monitor

@When[orosHttpFiles == "enabled"]
foreign {
    func oros_http_files_classify_errno(value: Int32): Int32
    func oros_http_files_upload_begin(root: CPointer<Unit>, name: CPointer<UInt8>, nameSize: UInt64,
        maximumBytes: UInt64, outHandle: CPointer<UInt64>, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_write(handle: UInt64, input: CPointer<UInt8>, inputSize: UInt64,
        outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_prepare(handle: UInt64, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_publish(handle: UInt64, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_abort(handle: UInt64): Unit
}

/** Provider-side staging for the explicitly selected HTTP file service.
 * This still performs staging VFS calls synchronously, not on the download worker. */
@When[orosHttpFiles == "enabled"]
public func stageRootedFile(root: LinuxDirectory, filename: String, maximumBytes: Int64,
    options!: IOOptions = IOOptions()): LinuxStagedFile {
    if (maximumBytes < 0) { throw LinuxStageException(LinuxFileFailure.UnsafeName) }
    let clock = root.clock
    // Clock callbacks may reenter the directory. No root lease exists yet.
    options.checkActive(clock)
    let upload = LinuxStagedFile(clock)
    let handle = Array<UInt64>(1, repeat: 0)
    let nativeCode = Array<Int64>(1, repeat: 0)
    let status = unsafe {
        let source = acquireArrayRawData(filename.rawData())
        let handlePin = acquireArrayRawData(handle)
        let errnoPin = acquireArrayRawData(nativeCode)
        try {
            let lease = root.acquireStageLease()
            // No managed callbacks between taking the lease and handing it to C.
            oros_http_files_upload_begin(lease, source.pointer, UInt64(filename.size), UInt64(maximumBytes),
                handlePin.pointer, errnoPin.pointer)
        } finally {
            releaseArrayRawData(errnoPin)
            releaseArrayRawData(handlePin)
            releaseArrayRawData(source)
        }
    }
    if (status != HttpFilesStatus.ok) { throw failStatus(status, nativeCode[0]) }
    upload.installNative(handle[0])
    upload
}

/** Typed Linux filesystem outcomes for the selected provider bridge. */
@When[orosHttpFiles == "enabled"]
public enum LinuxFileFailure {
    | UnsafeName | NotFound | Forbidden | NotRegular | TooLarge | AlreadyExists | Closed | Storage
}

@When[orosHttpFiles == "enabled"]
public class LinuxStageException <: Exception {
    public let failure: LinuxFileFailure
    public let nativeStatus: Int32

    init(failure: LinuxFileFailure, nativeStatus!: Int32 = 0) {
        super("Linux staging failed; native status ${nativeStatus}")
        this.failure = failure
        this.nativeStatus = nativeStatus
    }

    public static func classifyErrno(nativeStatus: Int32): LinuxFileFailure {
        fileFailure(unsafe { oros_http_files_classify_errno(nativeStatus) })
    }
}

@When[orosHttpFiles == "enabled"]
private func failStatus(status: Int32, nativeCode: Int64): LinuxStageException {
    LinuxStageException(fileFailure(status), nativeStatus: Int32(nativeCode))
}

@When[orosHttpFiles == "enabled"]
private func fileFailure(status: Int32): LinuxFileFailure {
    match (status) {
        case 1 | 5 => LinuxFileFailure.UnsafeName
        case 3 => LinuxFileFailure.NotFound
        case 4 => LinuxFileFailure.Forbidden
        case 6 => LinuxFileFailure.NotRegular
        case 7 => LinuxFileFailure.TooLarge
        case 8 => LinuxFileFailure.AlreadyExists
        case 9 => LinuxFileFailure.Closed
        case _ => LinuxFileFailure.Storage
    }
}

@When[orosHttpFiles == "enabled"]
private class HttpFilesStatus {
    static let ok: Int32 = 0
}

/* A native handle is held either in the open/ready state or by its sole
 * active caller. Retired is published only after publish or cleanup returns. */
@When[orosHttpFiles == "enabled"]
private enum UploadPhase {
    | Open(UInt64)
    | Claimed(Thread)
    | SealedClaim(Thread)
    | ReleaseReady(UInt64)
    | Retiring
    | Retired
}

@When[orosHttpFiles == "enabled"]
public class LinuxStagedFile {
    private let mutex = Monitor()
    private let clock: Clock
    private var phase = UploadPhase.Retired

    init(clock: Clock) { this.clock = clock }
    func installNative(handle: UInt64): Unit { phase = UploadPhase.Open(handle) }

    private func claim(): UInt64 {
        synchronized(mutex) {
            match (phase) {
                case UploadPhase.Open(handle) =>
                    phase = UploadPhase.Claimed(Thread.currentThread)
                    handle
                case UploadPhase.Claimed(_) => throw IOException(IOErrorKind.Busy, 0)
                case _ => throw LinuxStageException(LinuxFileFailure.Closed)
            }
        }
    }

    private func returnClaim(handle: UInt64, consumed: Bool): Unit {
        synchronized(mutex) {
            phase = if (consumed) { UploadPhase.Retired }
                else if (let UploadPhase.SealedClaim(_) <- phase) { UploadPhase.ReleaseReady(handle) }
                else { UploadPhase.Open(handle) }
            mutex.notifyAll()
        }
    }

    public func write(bytes: ByteView, options!: IOOptions = IOOptions()): Unit {
        let live = claim()
        try {
            options.checkActive(clock)
            let nativeCode = Array<Int64>(1, repeat: 0)
            let status = unsafe {
                let source = acquireArrayRawData(bytes.toArray())
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_write(live, source.pointer, UInt64(bytes.size),
                        nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                    releaseArrayRawData(source)
                }
            }
            if (status != HttpFilesStatus.ok) { throw failStatus(status, nativeCode[0]) }
        } finally { returnClaim(live, false) }
    }

    /*
     * Prepares, checks the exchange again, then publishes the staged file.
     * Stops before publication retire the owned staging file. A publication
     * failure leaves the handle available for the caller's abort.
     */
    public func commit(options!: IOOptions = IOOptions()): Unit {
        let live = claim()
        var consumed = false
        try {
            options.checkActive(clock)
            let nativeCode = Array<Int64>(1, repeat: 0)
            let prepared = unsafe {
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_prepare(live, nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                }
            }
            if (prepared != HttpFilesStatus.ok) {
                throw failStatus(prepared, nativeCode[0])
            }
            options.checkActive(clock)
            let publishedCode = unsafe {
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_publish(live, nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                }
            }
            if (publishedCode != HttpFilesStatus.ok) {
                throw failStatus(publishedCode, nativeCode[0])
            }
            consumed = true
        } catch (failure: IOException) {
            if (failure.kind == IOErrorKind.Cancelled || failure.kind == IOErrorKind.TimedOut) {
                // The claim remains exclusive until native abort has returned.
                unsafe { oros_http_files_upload_abort(live) }
                consumed = true
            }
            throw failure
        } finally { returnClaim(live, consumed) }
    }

    public func abort(): Unit {
        if (let Some(handle) <- takeForAbort()) {
            try { unsafe { oros_http_files_upload_abort(handle) } }
            finally {
                synchronized(mutex) {
                    phase = UploadPhase.Retired
                    mutex.notifyAll()
                }
            }
        }
    }

    private func takeForAbort(): ?UInt64 {
        synchronized(mutex) {
            while (true) {
                match (phase) {
                    case UploadPhase.Open(handle) =>
                        phase = UploadPhase.Retiring
                        return Some(handle)
                    case UploadPhase.ReleaseReady(handle) =>
                        phase = UploadPhase.Retiring
                        return Some(handle)
                    case UploadPhase.Claimed(owner) =>
                        rejectSelfWait(owner)
                        phase = UploadPhase.SealedClaim(owner)
                        if (ObserveUploadWait) { observeUploadSealWait() }
                        mutex.wait()
                    case UploadPhase.SealedClaim(owner) =>
                        rejectSelfWait(owner)
                        mutex.wait()
                    case UploadPhase.Retiring =>
                        if (ObserveUploadWait) { observeUploadFollowerWait() }
                        mutex.wait()
                    case UploadPhase.Retired => return None
                }
            }
        }
        throw IllegalStateException("unreachable upload retirement")
    }

    private func rejectSelfWait(owner: Thread): Unit {
        if (owner.id == Thread.currentThread.id) {
            throw IllegalStateException("A staging claimant cannot join its own close")
        }
    }
}
