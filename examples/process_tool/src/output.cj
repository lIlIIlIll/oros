package oros_process_tool

import oros.bytes.ByteView
import oros.encoding.hexEncode
import oros.io.IOException
import std.env.getStdOut

func say(line: String): Unit {
    let out = getStdOut()
    out.writeln(line)
    out.flush()
}

func sayHex(header: String, bytes: ByteView): Unit {
    let out = getStdOut()
    out.write(header)
    var offset: Int64 = 0
    while (offset < bytes.size) {
        let left = bytes.size - offset
        let count = if (left < 4096) { left } else { 4096 }
        out.write(hexEncode(bytes.slice(offset, count)))
        offset += count
    }
    out.write("\n")
    out.flush()
}

func reportException(label: String, error: Exception): Unit {
    if (let Some(io) <- (error as IOException)) { reportIo(label, io) }
    else { eprintln("${label}: ${error.message}") }
}

func reportIo(label: String, error: IOException): Unit {
    eprintln("${label}: kind=${error.kind.statusCode} transferred=${error.transferred} native=${error.nativeStatus}")
    for (cause in error.causes) { reportException("${label} cause", cause) }
}

func cleanup(label: String, action: () -> Unit): Bool {
    try {
        action()
        true
    } catch (error: Exception) {
        reportException(label, error)
        false
    } catch (error: Error) {
        eprintln("${label}: ${error.message}")
        false
    }
}
