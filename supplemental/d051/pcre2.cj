import oros.regex.{RegexEngine, RegexException, RegexFailure, RegexLimits}
import oros_linux_pcre2.Pcre2Engine

private func check(ok: Bool, label: String): Unit {
    if (!ok) { throw IllegalStateException(label) }
}

private func rejected(engine: RegexEngine, pattern: String): Unit {
    try {
        engine.compile(pattern, limits: RegexLimits(maxGroups: 256)).close()
        throw IllegalStateException("Expected compile refusal")
    } catch (failure: RegexException) {
        check(failure.reason == RegexFailure.LimitExceeded, "Expected limit, got ${failure.reason}")
    }
}

main() {
    let engine: RegexEngine = Pcre2Engine()
    let text = StringBuilder()
    for (_ in 0..256) { text.append("()") }
    let pattern = text.toString()
    // Isolate capture-count admission from runtime frame limits.
    let program = engine.compile(pattern, limits: RegexLimits(maxGroups: 256, depthLimit: 2048, heapKiB: 16384))
    let result = try {
        program.fullMatch("") ?? throw IllegalStateException("Missing empty match")
    } finally { program.close() }
    check(result.groupCount == 256 && result.group(256) == Some(""), "Capture boundary")
    rejected(engine, pattern + "()")
    let left = String.fromUtf8(Array<Byte>(128, repeat: b'('))
    let right = String.fromUtf8(Array<Byte>(128, repeat: b')'))
    engine.compile(left + right, limits: RegexLimits(maxGroups: 128)).close()
    rejected(engine, "(" + left + right + ")")
    let unicode = engine.compile("(\\w+)-(x)?", limits: RegexLimits())
    let hit = try {
        unicode.search("!猫-") ?? throw IllegalStateException("Expected UCP search")
    } finally { unicode.close() }
    let span = hit.span(1) ?? throw IllegalStateException("Lost group one")
    check(span.start == 1 && span.end == 4 && hit.group(2).isNone(), "UTF-8 or missing group")
    println("PASS PCRE2 256/257 groups, 128/129 levels, UCP and retained spans")
    // With two-byte links the engine's own code limit is lower than the provider ceiling.
    try {
        engine.compile("(?:ab){20000}", limits: RegexLimits()).close()
        throw IllegalStateException("Expected engine code size refusal")
    } catch (failure: RegexException) {
        check(failure.reason == RegexFailure.LimitExceeded, "Code size misclassified")
        println("PASS PCRE2 compiled-size status=${failure.nativeStatus}")
    }
    let closed = engine.compile("", limits: RegexLimits(maxInputBytes: 0))
    closed.close()
    var refused: Int64 = 0
    for (whole in [false, true]) {
        try {
            if (whole) { closed.fullMatch("x") } else { closed.search("x") }
        } catch (_: IllegalStateException) {
            refused++
        } catch (failure: RegexException) {
            println("Unexpected whole=${whole} reason=${failure.reason}")
        }
    }
    check(refused == 2, "Closed program must precede input limit")
    println("PASS closed before input limit search=1 full=1")
}
