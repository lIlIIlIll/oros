package oros_url_example

import oros.encoding.percentDecode
import oros.url.{Url, UrlError, normalize, parse, render, resolve, validatePathAndQuery}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

func expectUrlError(body: () -> Unit, label: String): Unit {
    try { body() } catch (_: UrlError) { return }
    throw IllegalStateException("expected a UrlError: ${label}")
}

func expectIllegal(body: () -> Unit, label: String): Unit {
    try { body() } catch (_: IllegalArgumentException) { return }
    throw IllegalStateException("expected an IllegalArgumentException: ${label}")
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

/*
 * An authority may be written and empty. `file:///etc` and `file:/etc` differ
 * in exactly that fact, and rendering has to keep them apart.
 */
func emptyAuthorityVersusAbsent(): Unit {
    let written = parse("file:///etc/hosts")
    require(written.hasAuthority, "an empty authority was reported as absent")
    require(written.host.isNone(), "an empty authority invented a host")
    require(render(written) == "file:///etc/hosts", "an empty authority was not rendered")
    let absent = parse("file:/etc/hosts")
    require(!absent.hasAuthority, "a path without '//' claimed an authority")
    require(render(absent) == "file:/etc/hosts", "a path without authority changed spelling")
    /* The distinction survives a round trip in both directions. */
    require(render(parse(render(written))) == "file:///etc/hosts", "empty authority did not round-trip")
    println("[url] empty-authority rows=2")
}

func rejections(): Unit {
    expectUrlError({ => parse("http://example.test:99999/x"); () }, "port above 65535")
    expectUrlError({ => parse("http://example.test:8a/x"); () }, "non-decimal port")
    expectUrlError({ => parse("http://[::1/x"); () }, "unterminated IPv6 literal")
    expectUrlError({ => parse("http://[::1]x/y"); () }, "text after an IPv6 literal")
    /* A colon in the first path segment needs a scheme or an explicit prefix. */
    expectUrlError({ => parse("1abc:def"); () }, "digit-leading scheme or path-noscheme colon")
    require(parse("./1abc:def").scheme.isNone(), "a colon after a slash is allowed in a relative path")
    println("[url] rejections=4 numeric-scheme-refused")
}

func referenceSyntaxAndSpelling(): Unit {
    let invalid: Array<(String, Int64)> = [
        ("/a b", 2), ("/a%", 2), ("/a%Y0", 3), ("/?p=[a]", 4), ("/#f#g", 3),
        ("//a@b@c/", 5), ("//h]", 3), ("//[garbage]/", 3), ("//[]/", 3),
        ("//[192.0.2.1]/", 3)
    ]
    for ((value, offset) in invalid) {
        var actual: Int64 = -1
        try { parse(value) }
        catch (error: UrlError) { actual = error.position }
        require(actual == offset, "malformed URI reference must point at byte ${offset}: ${value}")
    }
    for (value in ["g:root/a:b", "//name%2Fname:/p?#", "http://example.test:0080/p",
        "//[2001:db8::1]/a:b?x=/y?z#f", "//[::ffff:192.0.2.1]/", "//[vA.future:part]/"]) {
        require(render(parse(value)) == value, "validation must not rewrite a legal spelling: ${value}")
    }
    require(parse("http://example.test:0080").port == Some(80), "the numeric port is still usable")
    require(render(resolve(parse("http://example.test:0080/a"), parse("b"))) == "http://example.test:0080/b",
        "resolution inherits the spelled port")
    require(render(normalize(parse("HTTP://Example.TEST:0080/a"))) == "http://example.test:0080/a",
        "syntax normalization does not apply port policy")
    validatePathAndQuery("//looks-like-authority/path?x=/y?z")
    var badTarget: Int64 = -1
    try { validatePathAndQuery("//path?x=[bad]") }
    catch (error: UrlError) { badTarget = error.position }
    require(badTarget == 9, "path/query validator must not reroot or accept query brackets")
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

/*
 * RFC 3986 §5.4.1 and §5.4.2: the normal and abnormal examples, written out
 * with the base they name. The strict reading of §5.2.2 is used, so `http:g`
 * keeps its own scheme and does not inherit the base authority.
 */
func resolutionMatrix(): Unit {
    let base = parse("http://a/b/c/d;p?q")
    let rows: Array<(String, String)> = [
        /* §5.4.1 normal examples */
        ("g:h", "g:h"),
        ("g", "http://a/b/c/g"),
        ("./g", "http://a/b/c/g"),
        ("g/", "http://a/b/c/g/"),
        ("/g", "http://a/g"),
        ("//g", "http://g"),
        ("?y", "http://a/b/c/d;p?y"),
        ("g?y", "http://a/b/c/g?y"),
        ("#s", "http://a/b/c/d;p?q#s"),
        ("g#s", "http://a/b/c/g#s"),
        ("g?y#s", "http://a/b/c/g?y#s"),
        (";x", "http://a/b/c/;x"),
        ("g;x", "http://a/b/c/g;x"),
        ("g;x?y#s", "http://a/b/c/g;x?y#s"),
        ("", "http://a/b/c/d;p?q"),
        (".", "http://a/b/c/"),
        ("./", "http://a/b/c/"),
        ("..", "http://a/b/"),
        ("../", "http://a/b/"),
        ("../g", "http://a/b/g"),
        ("../..", "http://a/"),
        ("../../", "http://a/"),
        ("../../g", "http://a/g"),
        /* §5.4.2 abnormal examples */
        ("../../../g", "http://a/g"),
        ("../../../../g", "http://a/g"),
        ("/./g", "http://a/g"),
        ("/../g", "http://a/g"),
        ("g.", "http://a/b/c/g."),
        (".g", "http://a/b/c/.g"),
        ("g..", "http://a/b/c/g.."),
        ("..g", "http://a/b/c/..g"),
        ("./../g", "http://a/b/g"),
        ("./g/.", "http://a/b/c/g/"),
        ("g/./h", "http://a/b/c/g/h"),
        ("g/../h", "http://a/b/c/h"),
        ("g;x=1/./y", "http://a/b/c/g;x=1/y"),
        ("g;x=1/../y", "http://a/b/c/y"),
        ("g?y/./x", "http://a/b/c/g?y/./x"),
        ("g?y/../x", "http://a/b/c/g?y/../x"),
        ("g#s/./x", "http://a/b/c/g#s/./x"),
        ("g#s/../x", "http://a/b/c/g#s/../x"),
        ("http:g", "http:g"),
    ]
    for ((reference, expected) in rows) {
        let actual = render(resolve(base, parse(reference)))
        require(actual == expected, "resolved '${reference}' to '${actual}', expected '${expected}'")
    }
    println("[url] resolve rows=${rows.size}")
}

/*
 * The base side of §5.2: an empty base path with an authority means "/", a
 * base without an authority leaves a relative reference relative, and a base
 * that itself has no scheme is refused instead of guessed.
 */
func resolutionEdges(): Unit {
    require(render(resolve(parse("http://a"), parse("g"))) == "http://a/g",
        "an empty base path did not merge to the root")
    require(render(resolve(parse("file:"), parse("#f"))) == "file:#f",
        "a fragment-only reference invented a path")
    require(render(resolve(parse("mailto:a@b.test"), parse("c"))) == "mailto:c",
        "a non-hierarchical base did not merge by its own path")
    require(resolve(parse("http://a/"), parse("//b:81/x")).port == Some(81), "the reference authority was ignored")
    let kept = resolve(parse("http://a/p%20q"), parse("r%2Fs"))
    require(kept.path == "/r%2Fs", "resolution decoded an escaped delimiter: ${kept.path}")
    expectIllegal({ => resolve(parse("../relative"), parse("g")); () }, "a base without a scheme")
    println("[url] resolve edges=6")
}

/*
 * §6.2.2 syntax-based normalization, plus the §6.2.3 forms that are
 * deliberately NOT applied: no default port is dropped and an empty path after
 * an authority is not rewritten to "/".
 */
func normalizationMatrix(): Unit {
    let rows: Array<(String, String)> = [
        ("HTTP://Example.TEST/a", "http://example.test/a"),
        ("http://example.test/%7euser", "http://example.test/~user"),
        ("http://example.test/a%2fb", "http://example.test/a%2Fb"),
        ("http://example.test/a/./b/../c", "http://example.test/a/c"),
        ("http://example.test", "http://example.test"),
        ("http://example.test:80/a", "http://example.test:80/a"),
        ("http://[FE80::1]/x", "http://[FE80::1]/x"),
        ("file:///tmp/%2e%2e/x", "file:///x"),
        ("a/./b/../c", "a/./b/../c"),
        ("scheme:a/./b", "scheme:a/b"),
        ("", ""),
        ("?q=%41", "?q=A"),
        ("#%2f", "#%2F"),
    ]
    for ((text, expected) in rows) {
        let actual = render(normalize(parse(text)))
        require(actual == expected, "normalized '${text}' to '${actual}', expected '${expected}'")
    }
    /* Applying it twice must not keep changing the value. */
    for ((text, _) in rows) {
        let once = normalize(parse(text))
        require(render(normalize(once)) == render(once), "normalization is not idempotent for '${text}'")
    }
    println("[url] normalize rows=${rows.size}")
}

/*
 * Normalization is where an escaped dot becomes a dot, so it must then be able
 * to remove the segment; a reserved escape must survive that pass untouched.
 */
func normalizationAndResolutionAgree(): Unit {
    let base = parse("http://a/b/c/d")
    let escaped = parse("%2e%2e/g")
    require(render(resolve(base, escaped)) == "http://a/b/c/%2e%2e/g",
        "resolution decoded an escaped dot before removing segments")
    require(render(resolve(normalize(base), normalize(escaped))) == "http://a/b/g",
        "normalizing before resolving did not remove the escaped dot segment")
    println("[url] normalize-then-resolve=2")
}

/*
 * RFC 3986 §3.3: without an authority the path may not begin with "//", or the
 * rendered text reparses as `scheme://host`. Dot-segment removal produces that
 * shape from `/a/..//x`, so both producers respell the leading empty segment as
 * `/.`. These rows check the invariant by reparsing the rendered text.
 */
func noAuthorityPathInvariant(): Unit {
    let produced: Array<(String, Url)> = [
        ("normalize", normalize(parse("file:/a/..//x"))),
        ("normalize", normalize(parse("file:/..//x"))),
        ("normalize", normalize(parse("file:/a/..//"))),
        ("resolve", resolve(parse("file:/a/b"), parse("..//x"))),
        ("resolve", resolve(parse("file:/a/b"), parse("/a/..//x"))),
        ("resolve", resolve(parse("file:/a/b"), parse("../..//x"))),
    ]
    for ((label, url) in produced) {
        require(!url.hasAuthority, "${label} invented an authority")
        require(url.host.isNone(), "${label} invented a host")
        let text = render(url)
        require(text.startsWith("file:"), "${label} lost the scheme: ${text}")
        require(!text.startsWith("file://"), "${label} rendered an authority: ${text}")
        let again = parse(text)
        require(!again.hasAuthority, "${label} re-parsed as an authority: ${text}")
        require(again.host.isNone(), "${label} re-parsed with a host: ${text}")
        require(render(again) == text, "${label} did not round-trip: ${text}")
        /* Respelling must not accumulate: a second pass is a fixed point. */
        require(render(normalize(again)) == text, "${label} is not idempotent: ${text}")
    }
    /* The component list of the produced value is the one dot removal computed. */
    require(normalize(parse("file:/a/..//x")).path == "/.//x",
        "normalize changed the segment list of a no-authority path")
    require(resolve(parse("file:/a/b"), parse("..//x")).path == "/.//x",
        "resolve changed the segment list of a no-authority path")
    println("[url] no-authority-path rows=${produced.size}")
}

/*
 * A real authority keeps its "//": the same dot removal is legitimate there and
 * must not be respelled, because that would move bytes from the path to the
 * authority or back.
 */
func authorityKeepsDoubleSlash(): Unit {
    let base = parse("http://h/a/b")
    let resolved = resolve(base, parse("..//x"))
    require(resolved.hasAuthority, "an authority-bearing resolution lost its authority")
    require(resolved.host == Some("h"), "an authority-bearing resolution lost its host")
    require(resolved.path == "//x", "an authority-bearing path was respelled: ${resolved.path}")
    require(render(resolved) == "http://h//x", "an authority-bearing result rendered wrongly")
    let again = parse(render(resolved))
    require(again.hasAuthority && again.host == Some("h"), "the authority did not survive a re-parse")
    require(again.path == "//x", "the authority-bearing path changed on re-parse")
    /* The same value normalizes to itself; no "//" was added or removed. */
    require(render(normalize(resolved)) == "http://h//x", "normalize moved an authority byte")
    println("[url] authority-keeps-double-slash=2")
}

/*
 * Canonical components are returned unchanged, so a second pass is a no-op.
 * Identity, not just equality: a canonical component must come back as the very
 * same storage, which is only possible when the rewriter found nothing to fix.
 */
func sameStorage(left: String, right: String): Bool {
    unsafe {
        let mine = acquireArrayRawData(left.rawData())
        let theirs = acquireArrayRawData(right.rawData())
        let same = mine.pointer.toUIntNative() == theirs.pointer.toUIntNative()
        releaseArrayRawData(mine)
        releaseArrayRawData(theirs)
        same
    }
}

func canonicalTextIsStable(): Unit {
    let rows: Array<String> = [
        "http://example.test/a%2Fb?q=%2F#%2F",
        "HTTP://Example.TEST/%7Euser",
        "file:/a/./b/../c",
        "file:/.//x",
        "http://already.lower/a%2Fb",
    ]
    for (text in rows) {
        let once = render(normalize(parse(text)))
        require(render(normalize(parse(once))) == once, "a canonical value changed on a second pass: ${text}")
    }
    /* Already-canonical spelling keeps its component storage. */
    let stable = parse("http://example.test/a%2Fb?q=%2F#%2F")
    let fixed = normalize(stable)
    require(sameStorage(fixed.path, stable.path), "a canonical path was rebuilt")
    require(sameStorage(fixed.query.getOrThrow(), stable.query.getOrThrow()), "a canonical query was rebuilt")
    require(sameStorage(fixed.fragment.getOrThrow(), stable.fragment.getOrThrow()),
        "a canonical fragment was rebuilt")
    require(sameStorage(fixed.host.getOrThrow(), stable.host.getOrThrow()), "a canonical host was rebuilt")
    let escapedHost = parse("http://name%2Fname/")
    require(sameStorage(normalize(escapedHost).host.getOrThrow(), escapedHost.host.getOrThrow()),
        "upper-case hex in a canonical host does not require rebuilding it")
    require(sameStorage(fixed.scheme.getOrThrow(), stable.scheme.getOrThrow()), "a canonical scheme was rebuilt")
    /* A component that does change must not report the old storage. Both
     * values are alive at once, so the comparison cannot see a reused address. */
    let edited = normalize(parse("HTTP://Example.TEST/a%7e"))
    require(!sameStorage(edited.path, stable.path), "a rewritten path reports the old storage")
    require(!sameStorage(edited.host.getOrThrow(), stable.host.getOrThrow()),
        "a rewritten host reports the old storage")
    require(!sameStorage(edited.scheme.getOrThrow(), stable.scheme.getOrThrow()),
        "a rewritten scheme reports the old storage")
    println("[url] canonical-stable rows=${rows.size}")
}

main(): Int64 {
    components()
    emptyVersusAbsent()
    emptyAuthorityVersusAbsent()
    rejections()
    referenceSyntaxAndSpelling()
    decodingIsExplicit()
    resolutionMatrix()
    resolutionEdges()
    normalizationMatrix()
    normalizationAndResolutionAgree()
    noAuthorityPathInvariant()
    authorityKeepsDoubleSlash()
    canonicalTextIsStable()
    println("PASS url")
    0
}
