package oros_text_example

import oros.text.*

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectRange(body: () -> Unit): Unit {
    try { body() } catch (_: IndexOutOfBoundsException) { return }
    throw IllegalStateException("Expected IndexOutOfBoundsException")
}

func expectIllegal(body: () -> Unit): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("Expected IllegalArgumentException")
}

func runes(): Unit {
    require(runeCount("") == 0, "empty count")
    require(runeCount("abc") == 3, "ASCII count")
    require(runeCount("你好") == 2, "CJK count")
    require(runeCount("a你b") == 3, "mixed count")
    require(runeCount("👋🏽") == 2, "astral plus modifier counts code points")
    require(isAscii("abc\t") && !isAscii("caf\u{00e9}"), "ASCII detection wrong")

    require(sliceRunes("a你b", 1, count: 1) == "你", "rune slice wrong")
    require(sliceRunes("a你b", 1) == "你b", "open-ended slice wrong")
    require(sliceRunes("a你b", 0, count: 0) == "", "empty slice wrong")
    require(sliceRunes("a你b", 3) == "", "slice at end wrong")
    require(sliceRunes("👋🏽x", 1, count: 1) == "🏽", "astral slice wrong")
    expectRange({ => sliceRunes("abc", 4); () })
    expectRange({ => sliceRunes("abc", -1); () })
    expectRange({ => sliceRunes("abc", 2, count: 2); () })
    expectRange({ => sliceRunes("a", 1, count: Int64.Max); () })
    expectRange({ => sliceRunes("a", Int64.Max, count: 1); () })

    require(byteOffsetOfRune("a你b", 0) == 0, "offset 0")
    require(byteOffsetOfRune("a你b", 1) == 1, "offset 1")
    require(byteOffsetOfRune("a你b", 2) == 4, "offset 2")
    require(byteOffsetOfRune("a你b", 3) == 5, "offset end")
    expectRange({ => byteOffsetOfRune("a你b", 4); () })
}

func escaping(): Unit {
    let raw = "a\tb\r\nc\\d"
    let escaped = escapeAscii(raw)
    require(escaped == "a\\tb\\r\\nc\\\\d", "escape output wrong: ${escaped}")
    require(unescapeAscii(escaped) == raw, "roundtrip lost bytes")
    require(unescapeAscii(escapeAscii("你好")) == "你好", "non-ASCII roundtrip lost bytes")
    require(escapeAscii("你好") == "你好", "escape must pass UTF-8 through")
    expectIllegal({ => unescapeAscii("abc\\"); () })
    expectIllegal({ => unescapeAscii("a\\qb"); () })
    require(isTrimmed("abc") && !isTrimmed(" a") && !isTrimmed("a\t") && isTrimmed(""), "trim check wrong")
    require(!isTrimmed("\u{000b}a") && !isTrimmed("a\u{000c}") && !isTrimmed("a\r") && !isTrimmed("a\n"),
        "trim check must cover every ASCII whitespace byte")
}

main() {
    runes()
    escaping()
    println("PASS text")
}
