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

/**
 * 查询随模块链接的 `liboros_http_files_native.a` 原生归档 ABI 版本号。
 *
 * @return 原生归档声明的无符号 32 位 ABI 版本号。
 */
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

/**
 * 基于已配置 `LinuxDirectory` 的 `oros.http.HttpFileRoot` 实现。须显式选配 `orosHttpFiles=enabled` 并链接 ABI 2 原生归档；关闭根目录不会终止已交付的读流或独立暂存的上传。
 */
public class LinuxHttpFileRoot <: HttpFileRoot {
    private let directory: LinuxDirectory

    /**
     * 封装已打开的可信目录根，接管其关闭委托。
     *
     * @param directory 通过 `LinuxEngine.openDirectory` 或 `LinuxCombined.openDirectory` 配置的目录根。
     */
    public init(directory: LinuxDirectory) { this.directory = directory }

    /**
     * 在当前任务作用域内打开根下指定普通文件用于 HTTP 下载，不跟随符号链接；将文件获取阶段的系统错误映射为 `HttpFileException`。
     *
     * @param relativePath 安全相对路径，长度为 1 至 4096 字节。
     * @param maximumBytes 允许打开的最大文件字节数，须非负。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 包含调用方须关闭的顺序读流及打开时字节长度的读取器。
     * @throws IllegalArgumentException 路径长度越界、上限为负或期限时钟域不匹配。
     * @throws IllegalStateException 不在任务作用域内或调用来自文件完成分发线程。
     * @throws HttpFileException 文件名不安全、不存在、无权限、非普通文件、超出大小上限或目录已关闭。
     * @throws IOException 操作被取消、超时或非获取阶段 I/O 失败。
     */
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

    /**
     * 在根目录下同步创建独立的 HTTP 上传暂存句柄，提交前不发布目标文件；创建失败时将暂存错误映射为 `HttpFileException`。
     *
     * @param filename 单个文件名，1 至 1024 字节，不能为 `.`、`..`，不能含路径分隔符或 ASCII 控制字符。
     * @param maximumBytes 累计写入上限，单位为字节，须非负。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 由调用方写入、提交或中止的上传句柄。
     * @throws IllegalArgumentException 期限时钟域不匹配。
     * @throws HttpFileException 文件名不安全、上限为负、根已关闭或底层暂存失败。
     * @throws IOException 创建前已取消或超时。
     */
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

    /**
     * 关闭底层 `LinuxDirectory`，拒绝后续读取与上传获取，不影响已交付的读流或已暂存的上传。
     *
     * @throws IllegalStateException 文件完成分发线程试图等待自身退役。
     * @throws IOException 关闭过程被取消、超时或失败。
     */
    public func close(): Unit { directory.close() }

    /**
     * 检查底层目录根是否已关闭。
     *
     * @return 底层目录根已标记关闭时为 `true`。
     */
    public func isClosed(): Bool { directory.isClosed() }
}
