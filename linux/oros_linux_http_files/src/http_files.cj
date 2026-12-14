/* Optional HTTP facade for descriptor-relative service from the Linux file
 * provider. Adapted from Wirestack `src/internal/http_files/` at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; THIRD_PARTY_NOTICES.md). */
package oros_linux_http_files

import oros.bytes.ByteView
import oros.http.{HttpFileErrorCode, HttpFileException, HttpFileReader, HttpFileRoot, HttpFileStream, HttpFileUpload}
import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions, ProviderReadOnlyFile}
import oros.time.Clock
import oros_linux.{LinuxDirectory, LinuxFileFailure, LinuxStageException, LinuxStagedFile, stageRootedFile}

foreign { func oros_http_files_abi_version(): UInt32 }

public func httpFilesAbiVersion(): UInt32 { unsafe { oros_http_files_abi_version() } }

private class RootedHttpStream <: HttpFileStream {
    private let file: ProviderReadOnlyFile
    init(file: ProviderReadOnlyFile) { this.file = file }
    public prop clock: Clock { get() { file.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        file.read(destination, options: options)
    }
    public func close(options!: IOOptions = IOOptions()): Unit { file.close(options: options) }
    public func abort(): Unit { file.abort() }
    public func isClosed(): Bool { file.isClosed() }
}

private func filesystemCode(failure: LinuxFileFailure): HttpFileErrorCode {
    match (failure) {
        case UnsafeName => HttpFileErrorCode.UnsafeName
        case NotFound => HttpFileErrorCode.NotFound
        case Forbidden => HttpFileErrorCode.Forbidden
        case NotRegular => HttpFileErrorCode.NotRegular
        case TooLarge => HttpFileErrorCode.TooLarge
        case AlreadyExists => HttpFileErrorCode.AlreadyExists
        case Closed | Storage => HttpFileErrorCode.StorageFailure
    }
}

private func downloadFailure(failure: IOException): Exception {
    let code = match (failure.kind) {
        case IOErrorKind.Closed => HttpFileErrorCode.StorageFailure
        case IOErrorKind.LimitExceeded => HttpFileErrorCode.TooLarge
        case IOErrorKind.InvalidData => HttpFileErrorCode.NotRegular
        case IOErrorKind.Other => filesystemCode(LinuxStageException.classifyErrno(failure.nativeStatus))
        case _ => return failure
    }
    return HttpFileException(code, "Linux file download failed", cause: Some(failure))
}

private func stageFailure(failure: LinuxStageException): HttpFileException {
    HttpFileException(filesystemCode(failure.failure), "Linux file staging failed", cause: Some(failure))
}

private class RootedHttpUpload <: HttpFileUpload {
    private let staged: LinuxStagedFile
    init(staged: LinuxStagedFile) { this.staged = staged }
    public func write(bytes: ByteView, options!: IOOptions = IOOptions()): Unit {
        try { staged.write(bytes, options: options) }
        catch (failure: LinuxStageException) { throw stageFailure(failure) }
    }
    public func commit(options!: IOOptions = IOOptions()): Unit {
        try { staged.commit(options: options) }
        catch (failure: LinuxStageException) { throw stageFailure(failure) }
    }
    public func abort(): Unit { staged.abort() }
}

/** Owns an already configured Linux directory. Closing the directory does
 * not close handed-out readers or terminate independently staged uploads. */
public class LinuxHttpFileRoot <: HttpFileRoot {
    private let directory: LinuxDirectory

    public init(directory: LinuxDirectory) { this.directory = directory }

    public func openRead(relativePath: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): HttpFileReader {
        let (file, length) = try { directory.openRead(relativePath, maximumBytes, options: options) }
            catch (e: IOException) {
                if (e.failureReason == Some(IOFailureReason.FileAcquisition)) { throw downloadFailure(e) }
                throw e
            }
        var handedOff = false
        try {
            let reader = HttpFileReader(RootedHttpStream(file), length)
            handedOff = true
            return reader
        } finally {
            if (!handedOff) {
                // Constructor failure stays primary, but the opened file is owned.
                try { file.abort() } catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }

    public func beginUpload(filename: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): HttpFileUpload {
        let staged = try { stageRootedFile(directory, filename, maximumBytes, options: options) }
            catch (failure: LinuxStageException) { throw stageFailure(failure) }
        var handedOff = false
        try {
            let upload = RootedHttpUpload(staged)
            handedOff = true
            return upload
        } finally {
            if (!handedOff) { staged.abort() }
        }
    }

    public func close(): Unit { directory.close() }

    public func isClosed(): Bool { directory.isClosed() }
}
