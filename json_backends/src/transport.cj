package oros_json_backends

import oros.bytes.{ByteBuffer, ByteView}
import oros.io.{IOException, IOErrorKind, Reader, Writer}
import oros.json.{JsonException, JsonLocation}

/// Transport for explicitly selected whole-document backends. Endpoints are borrowed.
public class WholeDocumentTransport {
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
