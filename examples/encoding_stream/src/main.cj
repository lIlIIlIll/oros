package oros_encoding_stream_consumer

import oros.bytes.ByteView
import oros.encoding.Utf8ReplacementDecoder
import oros.encoding.{EncodingError, base64DecodeStream, base64EncodeStream, formDecodeStream, formEncodeStream,
    hexDecodeStream, hexEncodeStream, percentDecodeStream, percentEncodeStream}
import oros.io.{BytesReader, Flusher, IOErrorKind, IOException, MemoryStream, Reader, Writer}

private type Transform = (Reader, Writer) -> Int64

private func require(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}

private class ShortReader <: Reader & Resource {
    private let input: ByteView
    private let chunk: Int64
    private let failure: Option<IOException>
    var consumed: Int64 = 0
    var calls: Int64 = 0
    private var closed = false

    init(input: ByteView, chunk: Int64, failure!: Option<IOException> = None) {
        this.input = input
        this.chunk = chunk
        this.failure = failure
    }

    public func read(destination: Array<Byte>): Int64 {
        require(!closed && destination.size > 0, "invalid reader request")
        calls++
        var count = min(chunk, min(destination.size, input.size - consumed))
        if (calls == 2) {
            if (let Some(error) <- failure) { count = error.transferred }
        }
        input.slice(consumed, count).copyTo(destination)
        consumed += count
        if (calls == 2) {
            if (let Some(error) <- failure) { throw error }
        }
        count
    }

    public func close(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

private class ShortWriter <: Writer & Flusher & Resource {
    private let bytes = Array<Byte>(64, repeat: 0)
    private let chunk: Int64
    private let failure: Option<IOException>
    var accepted: Int64 = 0
    var calls: Int64 = 0
    var flushes: Int64 = 0
    private var closed = false

    init(chunk: Int64, failure!: Option<IOException> = None) {
        this.chunk = chunk
        this.failure = failure
    }

    public func write(source: ByteView): Int64 {
        require(!closed && source.size > 0, "invalid writer request")
        calls++
        var count = min(chunk, source.size)
        if (calls == 2) {
            if (let Some(error) <- failure) { count = error.transferred }
        }
        source.slice(0, count).copyTo(bytes, destinationOffset: accepted)
        accepted += count
        if (calls == 2) {
            if (let Some(error) <- failure) { throw error }
        }
        count
    }

    func expect(expected: ByteView, label: String): Unit {
        require(accepted == expected.size, "${label}: wrong accepted length ${accepted}")
        for (i in 0..accepted) {
            require(bytes[i] == expected[i], "${label}: wrong output byte at ${i}")
        }
        require(!closed && flushes == 0, "${label}: target closed or flushed")
    }

    public func flush(): Unit { flushes++ }
    public func close(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

private func verify(transform: Transform, input: ByteView, expected: ByteView, label: String): Unit {
    for (split in 1..5) {
        let reader = ShortReader(input, split)
        let writer = ShortWriter(2)
        let count = transform(reader, writer)
        require(count == expected.size && reader.consumed == input.size && !reader.isClosed(), label)
        writer.expect(expected, label)
    }
}

private func vectors(): Unit {
    let raw = ByteView([0xFFu8, 0x00u8, 0x2Bu8])
    let uriRaw = ByteView([0xC3u8, 0xA9u8, 0x20u8, 0x2Bu8, 0x2Fu8, 0x7Eu8, 0xFFu8])
    verify({ r, w => hexEncodeStream(r, w) }, raw, ByteView("ff002b"), "hex encode")
    verify({ r, w => hexDecodeStream(r, w) }, ByteView("fF002B"), raw, "hex decode")
    verify({ r, w => base64EncodeStream(r, w) }, raw, ByteView("/wAr"), "base64 full group encode")
    verify({ r, w => base64DecodeStream(r, w) }, ByteView("/wAr"), raw, "base64 full group decode")
    verify({ r, w => base64EncodeStream(r, w) }, ByteView("food"), ByteView("Zm9vZA=="), "base64 == encode")
    verify({ r, w => base64DecodeStream(r, w) }, ByteView("Zm9vZA=="), ByteView("food"), "base64 == decode")
    verify({ r, w => base64EncodeStream(r, w) }, ByteView("fooba"), ByteView("Zm9vYmE="), "base64 = encode")
    verify({ r, w => base64DecodeStream(r, w) }, ByteView("Zm9vYmE="), ByteView("fooba"), "base64 = decode")
    verify({ r, w => percentEncodeStream(r, w) }, uriRaw, ByteView("%C3%A9%20%2B%2F~%FF"), "percent encode")
    verify({ r, w => percentDecodeStream(r, w) }, ByteView("%c3%a9%20+%2f~%FF"), uriRaw, "percent decode")
    verify({ r, w => formEncodeStream(r, w) }, uriRaw, ByteView("%C3%A9+%2B%2F~%FF"), "form encode")
    verify({ r, w => formDecodeStream(r, w) }, ByteView("%C3%a9+%2b%2F~%fF"), uriRaw, "form decode")
}

private func invalid(transform: Transform, text: String, position: Int64, prefix: String): Unit {
    // Check both splits through a token and a single read of the same malformed input.
    for (split in [1, text.size]) {
        let reader = ShortReader(ByteView(text), split)
        let writer = ShortWriter(2)
        try {
            transform(reader, writer)
            throw IllegalStateException("accepted invalid input ${text}")
        } catch (error: EncodingError) {
            require(error.position == position, "bad position for '${text}': ${error.position}")
        }
        writer.expect(ByteView(prefix), "before '${text}'")
        require(!reader.isClosed(), "decoder closed source on syntax failure")
    }
}

private func positions(): Unit {
    let hex: Transform = { r, w => hexDecodeStream(r, w) }
    let b64: Transform = { r, w => base64DecodeStream(r, w) }
    let percent: Transform = { r, w => percentDecodeStream(r, w) }
    let form: Transform = { r, w => formDecodeStream(r, w) }
    invalid(hex, "616", 2, "a")
    invalid(hex, "61g0", 2, "a")
    invalid(hex, "610g", 3, "a")
    invalid(b64, "Zm9vZg=", 7, "foo")
    invalid(b64, "Zm9vZg==A", 6, "foo")
    invalid(b64, "Zm9vZm8=AAAA", 7, "foo")
    invalid(b64, "Zm9vZh==", 5, "foo")
    invalid(b64, "Zm9vZm9=", 6, "foo")
    invalid(b64, "Zm9vZg=A", 6, "foo")
    invalid(b64, "Zm9v=gAA", 4, "foo")
    invalid(b64, "Zm9vAA A", 6, "foo")
    invalid(percent, "中%", 3, "中")
    invalid(percent, "中%4", 3, "中")
    invalid(percent, "中%X0", 4, "中")
    invalid(percent, "中%0X", 5, "中")
    invalid(form, "a+%X0", 3, "a ")
}

private func expectIO(action: () -> Int64, kind: IOErrorKind, transferred: Int64): Unit {
    try {
        action()
        throw IllegalStateException("expected I/O error ${kind}")
    } catch (error: IOException) {
        require(error.kind == kind && error.transferred == transferred, "wrong I/O kind or prefix: ${error.message}")
    }
}

private func limits(): Unit {
    let empty = ShortReader(ByteView.empty, 1)
    let emptyOutput = ShortWriter(1)
    require(base64EncodeStream(empty, emptyOutput, maxInputBytes: 0, maxOutputBytes: 0) == 0 &&
        emptyOutput.calls == 0 && !empty.isClosed(), "empty stream at zero limits")

    let exact = ShortReader(ByteView("fo"), 4)
    let exactOutput = ShortWriter(1)
    require(base64EncodeStream(exact, exactOutput, maxInputBytes: 2, maxOutputBytes: 4) == 4, "exact limits")
    exactOutput.expect(ByteView("Zm8="), "exact padded output")

    let source = ShortReader(ByteView("abcde"), 10)
    let target = ShortWriter(2)
    expectIO({ => hexEncodeStream(source, target, maxInputBytes: 3) }, IOErrorKind.LimitExceeded, 6)
    require(source.consumed == 4 && source.calls == 2, "input limit read ahead of the one-byte probe")
    target.expect(ByteView("616263"), "input limit prefix")

    let noInput = ShortReader(ByteView("AB"), 2)
    let noOutput = ShortWriter(1)
    expectIO({ => formEncodeStream(noInput, noOutput, maxInputBytes: 0) }, IOErrorKind.LimitExceeded, 0)
    require(noInput.consumed == 1 && noOutput.calls == 0, "zero input budget transformed a probe byte")

    let limited = ShortWriter(1)
    expectIO({ => percentEncodeStream(ShortReader(ByteView("A/"), 2), limited, maxOutputBytes: 3) },
        IOErrorKind.LimitExceeded, 1)
    limited.expect(ByteView("A"), "output limit split a percent escape")

    let padded = ShortWriter(1)
    expectIO({ => base64EncodeStream(ShortReader(ByteView("f"), 1), padded, maxOutputBytes: 3) },
        IOErrorKind.LimitExceeded, 0)
    require(padded.calls == 0, "output limit split a base64 quantum")

    for (pair in [(-1, 0), (0, -1)]) {
        let untouched = ShortReader(ByteView("a"), 1)
        let untouchedTarget = ShortWriter(1)
        try {
            hexEncodeStream(untouched, untouchedTarget, maxInputBytes: pair[0], maxOutputBytes: pair[1])
            throw IllegalStateException("accepted a negative limit")
        } catch (_: IllegalArgumentException) {
            require(untouched.calls == 0 && untouchedTarget.calls == 0, "negative limit caused I/O")
        }
    }
}

private func failures(): Unit {
    let sourceFailure = IOException(IOErrorKind.Interrupted, 1, nativeStatus: 44,
        causes: [IllegalStateException("source cause")])
    let source = ShortReader(ByteView("ab"), 1, failure: Some(sourceFailure))
    let writer = ShortWriter(1)
    try {
        hexEncodeStream(source, writer)
        throw IllegalStateException("lost source failure")
    } catch (error: IOException) {
        require(refEq(sourceFailure, error) && error.transferred == 1 && error.nativeStatus == 44,
            "source failure was replaced")
    }
    require(source.consumed == 2 && source.calls == 2 && !source.isClosed(), "wrong progress after source failure")
    writer.expect(ByteView("61"), "failed read must not transform its own prefix")

    let probeFailure = IOException(IOErrorKind.Cancelled, 0)
    let atPaddedEnd = ShortReader(ByteView("Zg=="), 4, failure: Some(probeFailure))
    let unconfirmed = ShortWriter(1)
    try {
        base64DecodeStream(atPaddedEnd, unconfirmed, maxInputBytes: 4)
        throw IllegalStateException("treated a failed probe as EOF")
    } catch (error: IOException) {
        require(refEq(probeFailure, error) && unconfirmed.calls == 0 && atPaddedEnd.calls == 2,
            "padded data escaped before a successful EOF observation or the original failure was lost")
    }

    let targetFailure = IOException(IOErrorKind.BrokenPipe, 1, nativeStatus: 32,
        causes: [IllegalStateException("target cause")])
    let unread = ShortReader(ByteView("abcdef"), 2)
    let rejecting = ShortWriter(1, failure: Some(targetFailure))
    try {
        hexEncodeStream(unread, rejecting)
        throw IllegalStateException("lost target failure")
    } catch (error: IOException) {
        require(refEq(targetFailure, error) && error.transferred == 1 && error.nativeStatus == 32,
            "target failure was replaced")
    }
    require(unread.consumed == 2 && unread.calls == 1 && !unread.isClosed() && rejecting.calls == 2,
        "retried after write failure or advanced source")
    rejecting.expect(ByteView("61"), "writer failure prefix")

    let stoppedAt = ShortReader(ByteView("ab"), 1)
    let stopped = ShortWriter(0)
    expectIO({ => hexEncodeStream(stoppedAt, stopped) }, IOErrorKind.WriteZero, 0)
    require(stoppedAt.calls == 1 && stopped.calls == 1, "zero write retried or read more input")
}

private class InvalidCountSource <: Reader {
    InvalidCountSource(let negative: Bool) {}
    public func read(target: Array<Byte>): Int64 { if (negative) { -1 } else { target.size + 1 } }
}

private class InvalidCountTarget <: Writer {
    InvalidCountTarget(let negative: Bool) {}
    public func write(source: ByteView): Int64 { if (negative) { -1 } else { source.size + 1 } }
}

private func invalidCounts(): Unit {
    for (negative in [true, false]) {
        let untouched = ShortWriter(1)
        var invalidRead = false
        try { hexEncodeStream(InvalidCountSource(negative), untouched) }
        catch (_: IllegalStateException) { invalidRead = true }
        require(invalidRead && untouched.calls == 0, "invalid read counts are rejected before output")
        let reader = ShortReader(ByteView("ab"), 1)
        var invalidWrite = false
        try { hexEncodeStream(reader, InvalidCountTarget(negative)) }
        catch (_: IllegalStateException) { invalidWrite = true }
        require(invalidWrite && reader.calls == 1, "invalid write counts do not cause further reads")
    }
}

private func competingWriterFailures(): Unit {
    let error = IOException(IOErrorKind.BrokenPipe, 1, nativeStatus: 32)
    for (syntax in [true, false]) {
        let source = ShortReader(ByteView(if (syntax) { "AB%XX" } else { "AB/" }), 5)
        let target = ShortWriter(1, failure: Some(error))
        var unchanged = false
        try {
            if (syntax) { percentDecodeStream(source, target) }
            else { percentEncodeStream(source, target, maxOutputBytes: 2) }
        } catch (observed: IOException) { unchanged = refEq(observed, error) }
        require(unchanged && source.calls == 1 && target.calls == 2,
            "a failure delivering valid prefix beats syntax and output quota failures")
        target.expect(ByteView("AB"), "partially accepted winner prefix")
    }
}

private class PatternSink <: Writer {
    var seen: Int64 = 0
    private let token: ByteView

    init(pattern!: String = "%FF") { token = ByteView(pattern) }

    public func write(source: ByteView): Int64 {
        require(source.size > 0 && source.size <= 4096, "non-incremental output request")
        let accepted = min(255, source.size)
        for (i in 0..accepted) {
            require(source[i] == token[(seen + i) % token.size], "lost or reordered escaped bytes")
        }
        seen += accepted
        accepted
    }
}

private class GatedSource <: Reader {
    private let sink: PatternSink
    private let total: Int64
    private var generated: Int64 = 0

    init(sink: PatternSink, total: Int64) {
        this.sink = sink
        this.total = total
    }

    public func read(destination: Array<Byte>): Int64 {
        require(destination.size > 0 && destination.size <= 4096, "non-incremental input request")
        require(sink.seen == 3 * generated, "read ahead before delivering prior output")
        let count = min(3001, min(destination.size, total - generated))
        for (i in 0..count) { destination[i] = 0xFF }
        generated += count
        count
    }
}

private func incremental(): Unit {
    let sink = PatternSink()
    let inputBytes: Int64 = 11003
    let count = percentEncodeStream(GatedSource(sink, inputBytes), sink,
        maxInputBytes: inputBytes, maxOutputBytes: inputBytes * 3)
    require(count == inputBytes * 3 && sink.seen == count, "incomplete incremental transform")
}

private func absolutePositions(): Unit {
    let input = Array<Byte>(4100, repeat: 0x61)
    input[4095] = 0x25
    input[4096] = 0x36
    input[4097] = 0x31
    input[4098] = 0x25
    input[4099] = 0x30
    let sink = PatternSink(pattern: "a")
    try {
        percentDecodeStream(ShortReader(ByteView(input), 5000), sink)
        throw IllegalStateException("accepted truncated percent escape across buffers")
    } catch (error: EncodingError) {
        require(error.position == 4098 && sink.seen == 4096, "lost absolute offset or prefix at buffer edge")
    }
}

private func documentedExample(): Unit {
    let from = BytesReader(ByteView("a+b%2B"))
    let to = MemoryStream()
    let written = formDecodeStream(from, to, maxInputBytes: 32, maxOutputBytes: 32)
    require(written == 4 && String.fromUtf8(to.toArray()) == "a b+", "API example")
}

main(): Int64 {
    let decoder = Utf8ReplacementDecoder()
    require(decoder.feed(ByteView([0xe1u8, 0x80])) == "", "premature replacement")
    require(decoder.feed(ByteView("a")) == "\u{fffd}\u{fffd}a", "invalid prefix recovery")
    require(decoder.feed(ByteView("中").slice(0, 2)) == "", "incomplete scalar")
    require(decoder.finish() == "\u{fffd}" && decoder.finish() == "", "segment end")
    vectors()
    positions()
    limits()
    failures()
    invalidCounts()
    competingWriterFailures()
    incremental()
    absolutePositions()
    documentedExample()
    println("PASS encoding-stream")
    0
}
