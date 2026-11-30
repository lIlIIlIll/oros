package oros_url_example

import oros.encoding.percentDecode
import oros.url.{parse, render, UrlError}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectUrlError(body: () -> Unit, label: String): Unit {
    try { body() } catch (_: UrlError) { return }
    throw IllegalStateException("expected a UrlError: ${label}")
}

func optionText(value: Option<String>): String {
    match (value) {
        case Some(text) => text
        case None => "<none>"
    }
}

/*
 * Each row is a reference, then the components the grammar assigns to it.
 * Rows are written out rather than derived so a wrong split is visible.
 */
func components(): Unit {
    let rows: Array<(String, String, String, String, Int64, String, String, String)> = [
        ("http://example.test/a/b?x=1#frag", "http", "<none>", "example.test", 0, "/a/b", "x=1", "frag"),
        ("https://user:pw@example.test:8443/p", "https", "user:pw", "example.test", 8443, "/p", "<none>", "<none>"),
        ("//example.test/path", "<none>", "<none>", "example.test", 0, "/path", "<none>", "<none>"),
        ("/absolute/path", "<none>", "<none>", "<none>", 0, "/absolute/path", "<none>", "<none>"),
        ("relative/path", "<none>", "<none>", "<none>", 0, "relative/path", "<none>", "<none>"),
        ("?only-query", "<none>", "<none>", "<none>", 0, "", "only-query", "<none>"),
        ("#only-fragment", "<none>", "<none>", "<none>", 0, "", "<none>", "only-fragment"),
        ("", "<none>", "<none>", "<none>", 0, "", "<none>", "<none>"),
        ("http://[::1]:8080/x", "http", "<none>", "[::1]", 8080, "/x", "<none>", "<none>"),
        ("mailto:a@b.test", "mailto", "<none>", "<none>", 0, "a@b.test", "<none>", "<none>"),
        ("http://example.test:", "http", "<none>", "example.test", 0, "", "<none>", "<none>"),
    ]
    for ((text, scheme, user, host, port, path, query, fragment) in rows) {
        let url = parse(text)
        require(optionText(url.scheme) == scheme, "scheme mismatch for '${text}'")
        require(optionText(url.userInfo) == user, "userinfo mismatch for '${text}'")
        require(optionText(url.host) == host, "host mismatch for '${text}'")
        require((if (let Some(value) <- url.port) { value } else { 0 }) == port, "port mismatch for '${text}'")
        require(url.path == path, "path mismatch for '${text}': got '${url.path}'")
        require(optionText(url.query) == query, "query mismatch for '${text}'")
        require(optionText(url.fragment) == fragment, "fragment mismatch for '${text}'")
        /* Rendering must reproduce the same components, not necessarily the bytes. */
        let again = parse(render(url))
        require(render(again) == render(url), "render did not round-trip for '${text}'")
    }
    println("[url] components rows=11")
}

/* A leading '?' or '#' is not a query or fragment of nothing; it is empty. */
func emptyVersusAbsent(): Unit {
    let bare = parse("http://example.test/p")
    require(bare.query.isNone() && bare.fragment.isNone(), "absent query or fragment reported as empty")
    let empty = parse("http://example.test/p?#")
    require(empty.query == Some(""), "an empty query was dropped")
    require(empty.fragment == Some(""), "an empty fragment was dropped")
    println("[url] empty-vs-absent distinguished")
}

func rejections(): Unit {
    expectUrlError({ => parse("http://example.test:99999/x"); () }, "port above 65535")
    expectUrlError({ => parse("http://example.test:8a/x"); () }, "non-decimal port")
    expectUrlError({ => parse("http://[::1/x"); () }, "unterminated IPv6 literal")
    expectUrlError({ => parse("http://[::1]x/y"); () }, "text after an IPv6 literal")
    /* A scheme requires a leading ALPHA; '1abc:' is a path, not a scheme. */
    let numeric = parse("1abc:def")
    require(numeric.scheme.isNone(), "a digit-leading scheme was accepted")
    println("[url] rejections=4 numeric-scheme-refused")
}

/*
 * Percent decoding is a separate, explicit step. The parser keeps the encoded
 * spelling so a caller can decide whether it is safe to decode.
 */
func decodingIsExplicit(): Unit {
    let url = parse("http://example.test/a%20b?q=a%2Fb")
    require(url.path == "/a%20b", "the parser decoded the path implicitly")
    let decoded = String.fromUtf8(percentDecode(url.path))
    require(decoded == "/a b", "path percent decoding produced the wrong bytes")
    println("[url] decode explicit path=${decoded}")
}

main(): Int64 {
    components()
    emptyVersusAbsent()
    rejections()
    decodingIsExplicit()
    println("PASS url")
    0
}
