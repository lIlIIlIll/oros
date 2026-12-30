package oros.compress

import oros.io.{Reader, Writer}

/**
 * 选择单个压缩流的封装方式，不自动探测格式。
 */
public enum CompressionFormat {
    /**
     * 处理一个裸 RFC 1951 DEFLATE 流。
     */
    | RawDeflate
    /**
     * 处理一个 RFC 1950 zlib 封装。
     */
    | Zlib
    /**
     * 处理一个 RFC 1952 gzip 成员。
     */
    | Gzip
}

/**
 * 限制一次传输的输入和输出字节数，包含端点，不要求预分配。
 */
public struct CompressionLimits {
    /**
     * 限制允许消耗的输入量。
     *
     * @return 输入上限，单位为字节。
     */
    public let maxInputBytes: Int64
    /**
     * 限制允许写出的数据量。
     *
     * @return 输出上限，单位为字节。
     */
    public let maxOutputBytes: Int64

    /**
     * 分别设置输入与输出预算。
     *
     * @param maxInputBytes 非负输入字节上限。
     * @param maxOutputBytes 非负输出字节上限。
     * @throws IllegalArgumentException 任一上限为负。
     */
    public init(maxInputBytes: Int64, maxOutputBytes: Int64) {
        if (maxInputBytes < 0 || maxOutputBytes < 0) {
            throw IllegalArgumentException("Negative compression limit")
        }
        this.maxInputBytes = maxInputBytes
        this.maxOutputBytes = maxOutputBytes
    }
}

/**
 * 同步压缩提供方。调用期间独占借用分离的输入输出流，不刷新或关闭。读取至 EOF，判断超限最多多读一个字节。失败时 IOException.transferred 始终按目标已接受的字节计，不应发布部分输出。
 */
public interface DeflateCodec {
    /**
     * 将完整输入压缩为单个流，空输入也生成有效编码。
     *
     * @param format 指定的封装格式。
     * @param source 读取原始字节的输入流。
     * @param target 接收压缩结果的独立输出流。
     * @param limits 原始输入和压缩输出的字节预算。
     * @return 目标已接受的压缩字节数。
     * @throws IOException 读写或压缩失败，或输入输出超限。
     */
    func compress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64

    /**
     * 解压并校验单个流，不接收额外成员或尾随数据；失败前的输出可能未经校验。
     *
     * @param format 输入使用的封装格式。
     * @param source 提供压缩数据的输入流。
     * @param target 接收解压结果的独立输出流。
     * @param limits 压缩输入和解压输出的字节预算。
     * @return 目标已接受的解压字节数。
     * @throws IOException 截断为 UnexpectedEof，坏校验、字典请求或尾随数据为 InvalidData，超限为 LimitExceeded，也可能读写失败。
     */
    func decompress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64
}
