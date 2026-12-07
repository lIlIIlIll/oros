/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_native

import oros.io.{Reader, Writer}
import oros_json_backends.WholeDocumentTransport
import oros.json.*

private class NativeStreamDecodeSession {
    private let readerValue: BackendTapeReaderV1
    private var closed: Bool = false

    init(input: Reader, config: JsonReadOptions) {
        // YJT3 source offsets and lengths are UInt32; cap transport before buffering.
        let bytes = WholeDocumentTransport.read(input, min(config.maxInputBytes, Int64(UInt32.Max)))
        let document = NativeCompactJsonDocument.parse(bytes, config: config, trackSourceSpans: true)
        let tape = try { document.exportSpanStreamTape() } finally { document.close() }
        // The YJT3 tape carries each value's original source span, so every
        // capture is budgeted by the bytes it actually came from. The legacy
        // YJT1 prevalidation flag must not be set here.
        readerValue = BackendTapeReaderV1(tape, config: config)
    }

    public func reader(): JsonReader {
        requireOpen()
        readerValue
    }

    public func close(): Unit { closed = true }

    private func requireOpen(): Unit {
        if (closed) { throw IllegalStateException("Native JSON stream decode session is closed") }
    }
}

private class NativeStreamEncodeSession {
    private let output: Writer
    private let config: JsonWriteOptions
    private let writerValue: BackendTapeWriterV1
    private var closed: Bool = false
    private var finished: Bool = false

    init(output: Writer, config: JsonWriteOptions) {
        this.output = output
        this.config = config
        writerValue = BackendTapeWriterV1(config: config)
    }

    public func writer(): JsonWriter {
        requireOpen()
        if (finished) { throw IllegalStateException("Native JSON stream encode session is finished") }
        writerValue
    }

    public func finish(): Unit {
        requireOpen()
        if (finished) { throw IllegalStateException("Native JSON stream encode session is already finished") }
        let encoded = encodeNativeStreamTape(writerValue.finishTape(), config)
        WholeDocumentTransport.write(encoded, output)
        finished = true
    }

    public func close(): Unit { closed = true }

    private func requireOpen(): Unit {
        if (closed) { throw IllegalStateException("Native JSON stream encode session is closed") }
    }
}

func decodeNativeBackend<T>(codec: JsonCodec<T>, input: Reader,
    options: JsonReadOptions): T {
    GeneratedSupportV1.requireProtocolVersion(1)
    let session = NativeStreamDecodeSession(input, options)
    try {
        let reader = session.reader()
        let value = codec.read(reader)
        GeneratedSupportV1.finishReader(reader)
        value
    } finally {
        session.close()
    }
}

func encodeNativeBackend<T>(codec: JsonCodec<T>, value: T, output: Writer,
    options: JsonWriteOptions): Unit {
    GeneratedSupportV1.requireProtocolVersion(1)
    let session = NativeStreamEncodeSession(output, options)
    try {
        codec.write(value, session.writer())
        session.finish()
    } finally {
        session.close()
    }
}

func encodeNativeView(value: JsonValueView, output: Writer,
    options: JsonWriteOptions): Unit {
    match (value) {
        case native: NativeCompactJsonValue =>
            match (native.exportRootStreamTape()) {
                case Some(tape) =>
                    WholeDocumentTransport.write(encodeNativeStreamTape(tape, options), output)
                    return
                case None => ()
            }
        case _ => ()
    }
    let session = NativeStreamEncodeSession(output, options)
    try {
        GeneratedSupportV1.writeView(value, session.writer())
        session.finish()
    } finally {
        session.close()
    }
}
