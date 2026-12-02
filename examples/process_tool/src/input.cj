package oros_process_tool

import oros.fs.{OpenMode, openWith}
import oros.io.{EngineLimits, IOErrorKind, IOException, readToEndDirect}
import oros.json.{JsonError, parse as parseJson}
import oros.path.Path
import oros.serialization.{LimitError, Limits, TypeError}
import oros_linux.{LinuxEngine, LinuxFileBackend}

func loadFile(path: Path, maxBytes: Int64): (Option<Array<Byte>>, Bool) {
    let engine = LinuxEngine(EngineLimits(16384, 1, 1), 8192, 16384)
    var cleanupFailed = false
    let bytes = try {
        // The shipping backend only opens existing files read-write. Never write to the file.
        let file = openWith(Some(LinuxFileBackend(engine)), path, OpenMode.ReadWrite).views.direct
        try {
            // The caller owns a spawnScoped scope; the helper grows with actual input and
            // reads at most maxBytes + 1.
            Some(readToEndDirect(file, maxBytes))
        } finally {
            cleanupFailed = !cleanup("file close", { => file.close() })
        }
    } catch (error: IOException) {
        if (error.kind == IOErrorKind.LimitExceeded) {
            eprintln("file: exceeds FILE_MAX=${maxBytes} probed=${error.transferred}")
        } else {
            reportIo("file", error)
        }
        Option<Array<Byte>>.None
    } finally {
        if (!cleanup("file shutdown", { => engine.shutdown() })) { cleanupFailed = true }
    }
    (bytes, cleanupFailed)
}

func extractText(bytes: Array<Byte>, jsonDepth: Int64): Option<String> {
    if (bytes.size > Int64(UInt32.Max)) {
        eprintln("json: source exceeds the maximum string length")
        return None
    }
    let document = try {
        String.fromUtf8(bytes)
    } catch (_: IllegalArgumentException) {
        eprintln("json: invalid UTF-8")
        return None
    }
    // The decoded string cannot be longer than the JSON source bytes.
    let textLimit = if (bytes.size == 0) { 1 } else { bytes.size }
    try {
        Some(parseJson(document, limits: Limits(maxDepth: jsonDepth, maxTextBytes: textLimit)).asText())
    } catch (error: LimitError) {
        eprintln("json: exceeds ${error.limit} limit")
        None
    } catch (error: JsonError) {
        eprintln("json: ${error.message}")
        None
    } catch (_: TypeError) {
        eprintln("json: root must be a string")
        None
    }
}
