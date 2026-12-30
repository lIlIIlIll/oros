package oros_json_backends

import oros.bytes.{ByteBuffer, ByteView}
import oros.io.{IOException, IOErrorKind, Reader, Writer}
import oros.json.{JsonException, JsonLocation}

/**
 * 为显式选用的整文档后端在字节数组和流之间传输数据。只搬运字节，不检查 JSON 语法或 UTF-8。
 * 输入和输出端点均由调用方管理。
 *
 * @group 10-application 应用 API
 * @tag stream
 */
public class WholeDocumentTransport {
    /**
     * 从当前位置反复读取，直到输入返回 0。恰好读满限额时再探读一个字节以区分 EOF 与超限。
     *
     * @param input 借用的输入流；不关闭，失败时不回退已读取的字节。
     * @param maxBytes 允许的文档字节数上限，必须为正，含端点。
     * @return 本次读取的完整字节数组，立即遇到 EOF 时为空数组。
     * @throws IllegalArgumentException 上限不为正。
     * @throws JsonException 读到首个超限字节，错误码为 `document_too_large`，位置指向该字节。
     * @throws IllegalStateException 输入流报告的字节数为负或超过本次请求量。
     * @throws IOException 输入流读取失败，异常原样传播。
     * @group 10-application 应用 API
     * @tag stream
     */
    public static func read(input: Reader, maxBytes: Int64): Array<Byte> {
        if (maxBytes <= 0) { throw IllegalArgumentException("maxBytes must be positive") }
        let result = ByteBuffer()
        let chunk = Array<Byte>(4096, repeat: 0)
        let view = ByteView(chunk)
        while (true) {
            let remaining = maxBytes - result.length
            let request = if (remaining >= chunk.size) { chunk }
                else { chunk.slice(0, if (remaining == 0) { 1 } else { remaining }) }
            let count = input.read(request)
            if (count < 0 || count > request.size) { throw IllegalStateException("Reader returned an invalid byte count") }
            if (count == 0) { return result.takeArray() }
            if (count > remaining) {
                var line: Int64 = 1
                var column: Int64 = 1
                let read = result.view()
                for (i in 0..read.size) {
                    if (read[i] == b'\n') { line++; column = 1 } else { column++ }
                }
                throw JsonException("JSON document exceeds ${maxBytes} bytes", code: "document_too_large",
                    location: Some(JsonLocation(maxBytes, line, column)))
            }
            result.append(view.slice(0, count))
        }
        throw IllegalStateException("unreachable document transport")
    }

    /**
     * 依次写入全部字节，短写后继续发送未接受的后缀。失败不会撤销已接受的前缀。
     *
     * @param bytes 待写字节，调用期间不得修改；空数组不触发写入。
     * @param output 借用的目标，不刷新也不关闭。
     * @throws IOException 尚有数据但目标返回 0 时，种类为 `WriteZero`，`transferred` 为本次累计已写字节数；底层抛出的异常原样传播。
     * @throws IllegalStateException 目标报告的字节数为负或超过本次提交量。
     * @group 10-application 应用 API
     * @tag stream
     */
    public static func write(bytes: Array<Byte>, output: Writer): Unit {
        let data = ByteView(bytes)
        var written: Int64 = 0
        while (written < data.size) {
            let rest = data.slice(written, data.size - written)
            let count = output.write(rest)
            if (count < 0 || count > rest.size) { throw IllegalStateException("Writer returned an invalid byte count") }
            if (count == 0) {
                throw IOException(IOErrorKind.WriteZero, "JSON target accepted no bytes", transferred: written)
            }
            written += count
        }
    }
}
