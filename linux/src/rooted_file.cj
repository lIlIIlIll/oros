package oros_linux

import oros.io.{Admission, AdmittedRequest, AttachedOpeningFile, AttachedProvider, CallContext,
    Completion, DirectResource, IOErrorKind, IOFailureReason, IOException, IOOptions, ProviderBinding, ProviderFileTerminal,
    ProviderHost, ProviderReadOnlyFile}
import oros.concurrent.{TaskScope, spawnScoped}
import oros.fs.FileSnapshotSource
import oros.io.readExactDirect
import oros.time.Clock
import std.env.getWorkingDirectory
import std.sync.Monitor

foreign {
    func ol_directory_open_status(path: CString, status: CPointer<Int32>): CPointer<Unit>
    func ol_file_prepare_rooted(): CPointer<Unit>
    func ol_request_rooted_attach(request: CPointer<Unit>, directory: CPointer<Unit>): Int32
    func ol_request_rooted_detach(request: CPointer<Unit>): Unit
    func ol_request_close_key(request: CPointer<Unit>, sequence: Int64): Int32
    func ol_rooted_request_block_bytes(): Int64
}

foreign {
    func ol_directory_lease(directory: CPointer<Unit>, borrowed: CPointer<Int32>): Int32
    func ol_directory_verify(directory: CPointer<Unit>): Int32
}

private let MaxRootedNameBytes: Int64 = 4096
let OpenBeneathOpcode: Int32 = 12
let FileCloseOpcode: Int32 = 11

/* An already opened directory. The pointer may be borrowed only under gate
 * until the native request has taken its own lease. No fd escapes this type. */
public class LinuxDirectory <: DirectResource & FileSnapshotSource {
    private var publishing = false
    private let engine: LinuxEngine
    private let gate = Monitor()
    private var root: ?CPointer<Unit>
    private var terminal: ?ProviderFileTerminal = None

    init(engine: LinuxEngine, directory: CPointer<Unit>) {
        this.engine = engine
        this.root = Some(directory)
    }

    func installTerminal(owner: ProviderFileTerminal): Unit { terminal = Some(owner) }
    private func owner(): ProviderFileTerminal { terminal.getOrThrow() }
    public prop clock: Clock { get() { owner().clock } }

    public func openRead(relativePath: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): (ProviderReadOnlyFile, Int64) {
        if (maximumBytes < 0 || relativePath.size == 0 || relativePath.size > MaxRootedNameBytes) {
            throw IllegalArgumentException("Invalid rooted file name length or byte bound")
        }
        engine.requireOutsideFileDispatcher()
        options.checkClock(clock)
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
        if (!owner().admitsDependents()) { throw IOException(IOErrorKind.Closed, 0, IOFailureReason.FileAcquisition) }
        return engine.openBeneath(RootedOpening(this, relativePath, maximumBytes), options)
    }

    func acquire(request: CPointer<Unit>): Int32 {
        synchronized(gate) {
            if (!owner().admitsDependents()) { return IOErrorKind.Closed.statusCode }
            if (let Some(directory) <- root) { return unsafe { ol_request_rooted_attach(request, directory) } }
            return IOErrorKind.Closed.statusCode
        }
    }

    // A successful lease is consumed by exactly one native verify/begin call.
    func acquireDirectoryLease(): CPointer<Unit> {
        synchronized(gate) {
            if (owner().admitsDependents() && let Some(directory) <- root) {
                let status = unsafe { ol_directory_lease(directory, CPointer<Int32>()) }
                if (status == 0) { return directory }
                throw IOException(IOErrorKind.Other, 0, nativeStatus: status)
            }
            throw IOException(IOErrorKind.Closed, 0)
        }
    }

    @When[orosHttpFiles == "enabled"]
    func acquireStageLease(): CPointer<Unit> {
        try { acquireDirectoryLease() } catch (error: IOException) {
            if (error.kind == IOErrorKind.Closed) { throw LinuxStageException(LinuxFileFailure.Closed) }
            throw LinuxStageException(LinuxFileFailure.Storage, nativeStatus: error.nativeStatus)
        }
    }

    func checkChild(name: String, options: IOOptions): Unit {
        if (name.isEmpty() || name.size > MaxRootedNameBytes || name == "." || name == "..") {
            throw IllegalArgumentException("Expected a single child name")
        }
        for (i in 0..name.size) {
            let b = name[i]
            if (b < 0x20 || b == 0x7f || b == b'/' || b == b'\\') {
                throw IllegalArgumentException("Invalid child name byte")
            }
        }
        engine.requireOutsideFileDispatcher()
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
        options.checkActive(clock)
    }

    private func verifyRoot(progress: Int64): Unit {
        let lease = try { acquireDirectoryLease() } catch (error: IOException) {
            throw error.rebasedTransfer(progress)
        }
        let status = unsafe { ol_directory_verify(lease) }
        if (status < 0) { throw IOException(IOErrorKind.Other, progress, nativeStatus: -status) }
    }

    /// Reads the regular file's opening extent exactly. Growth is ignored;
    /// premature EOF fails. This does not freeze concurrent content changes.
    public func readFileBytes(name: String, maxBytes: Int64, options!: IOOptions): Array<Byte> {
        if (maxBytes < 0) { throw IllegalArgumentException("Negative snapshot bound") }
        checkChild(name, options)
        verifyRoot(0)
        let (file, length) = openRead(name, maxBytes, options: options)
        var complete = false
        try {
            let bytes = Array<Byte>(length, repeat: 0)
            readExactDirect(file, bytes, options: options)
            verifyRoot(length)
            complete = true
            bytes
        } finally {
            if (complete) {
                try { file.close() } catch (error: IOException) { throw error.rebasedTransfer(length) }
            } else {
                try { file.close() } catch (_: Exception) { () } catch (_: Error) { () }
            }
        }
    }

    func claimPublish(): LinuxEngine {
        synchronized(gate) {
            if (publishing) { throw IOException(IOErrorKind.Busy, 0) }
            publishing = true
        }
        engine
    }

    func finishPublish(): Unit { synchronized(gate) { publishing = false } }

    func seal(): Unit { synchronized(gate) { root = None } }
    public func close(options!: IOOptions = IOOptions()): Unit {
        engine.requireOutsideFileDispatcher()
        if (TaskScope.current().isSome()) { owner().close(options: options) }
        else { spawnScoped { owner().close(options: options) }.await() }
    }
    public func abort(): Unit {
        engine.requireOutsideFileDispatcher()
        owner().abort()
    }
    public func isClosed(): Bool { owner().isClosed() }

    static func provision(path: String): CPointer<Unit> {
        if (path.size == 0 || path.size > MaxRootedNameBytes || path.contains("\u{0}")) {
            throw IOException(IOErrorKind.InvalidData, 0)
        }
        // Bind the spelling to the caller's cwd without normalizing symlinks
        // or '..'. A later cwd change must not redirect identity verification.
        let absolute = if (path.startsWith("/")) { path } else { getWorkingDirectory().join(path).toString() }
        let status = Array<Int32>(1, repeat: 0)
        let directory = unsafe {
            let c = LibC.mallocCString(absolute)
            try {
                let pin = acquireArrayRawData(status)
                try { ol_directory_open_status(c, CPointer<Int32>(pin.pointer)) }
                finally { releaseArrayRawData(pin) }
            } finally { LibC.free(c.getChars()) }
        }
        if (unsafe { directory.isNull() }) { throw IOException(IOErrorKind.Other, 0, nativeStatus: status[0]) }
        directory
    }
}

class RootedOpening {
    let directory: LinuxDirectory
    let relativePath: String
    let maximumBytes: Int64

    init(directory: LinuxDirectory, relativePath: String, maximumBytes: Int64) {
        this.directory = directory
        this.relativePath = relativePath
        this.maximumBytes = maximumBytes
    }

    func submission(nativeBytes: Int64): ?Submission {
        let nameBytes = relativePath.size + 1
        if (nameBytes > nativeBytes - unsafe { ol_rooted_request_block_bytes() }) { return None }
        Some(Submission(OpenBeneathOpcode, argument: maximumBytes, size: nameBytes))
    }

    func fillName(destination: CPointer<UInt8>): Unit {
        // The native request owns the exact-sized destination. The managed
        // string is read by indexed access and its storage never escapes.
        unsafe {
            let name = relativePath.rawData()
            for (i in 0..name.size) { destination.write(i, name[i]) }
            destination.write(name.size, 0u8)
        }
    }
}

/* The root and its read children each use one already allocated Close node.
 * ProviderHost orders close after its own admitted ordinary operations. A root
 * close has the additional native lease fence across other File bindings. */
enum RootedFileFacet {
    | Directory(LinuxDirectory)
    | Opening(RootedOpening)
}

class RootedFileBinding <: ProviderBinding & AttachedOpeningFile {
    private let engine: LinuxEngine
    private let file: CPointer<Unit>
    private let closeNode: CPointer<Unit>
    private let facet: RootedFileFacet
    private var reserved: ?Pending = None

    init(engine: LinuxEngine, file: CPointer<Unit>, closeNode: CPointer<Unit>, facet: RootedFileFacet) {
        this.engine = engine
        this.file = file
        this.closeNode = closeNode
        this.facet = facet
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (reserved.isSome()) { throw IllegalStateException("Rooted binding already attached") }
        reserved = Some(Pending(engine, host, None, closeNode, file, Submission(FileCloseOpcode)))
        return this
    }

    public func invokeOpen(admission: Admission, context: CallContext, nativeBytes: Int64): Unit {
        if (let RootedFileFacet.Opening(source) <- facet) {
            let port = reserved.getOrThrow().host
            if (let Some(submission) <- source.submission(nativeBytes)) {
                engine.submitNative(port, admission, context, file, submission, opening: Some(source))
            } else {
                let failure = Completion(IOErrorKind.LimitExceeded.statusCode)
                port.publish(admission, port.decideBeforeDelegation(admission, failure), true)
            }
            return
        }
        throw IllegalStateException("A directory binding cannot acquire a data descriptor")
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        let ending = reserved.getOrThrow()
        match (admitted.request) {
            case Close =>
                if (let RootedFileFacet.Directory(root) <- facet) { root.seal() }
                engine.submitReservedClose(ending, admitted.admission)
            case ReadSeq(_, _) =>
                engine.submit(ending.host, admitted, file)
            case _ => throw IllegalStateException("A rooted file permits sequential read and close only")
        }
    }

    // The host joins this adapter only after its native Close record returns.
    // There is no per-binding dispatcher or independent reference to release.
    public func shutdown(): Unit { () }
}
