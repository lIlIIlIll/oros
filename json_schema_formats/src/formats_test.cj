/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_schema_formats

import oros_json_algorithms.*

import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*

private func formatAccepts(name: String, value: String): Bool {
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    formats.install(StandardInternationalFormats())
    let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
    JsonSchema.parse("{\"format\":\"${name}\"}", config: config)
        .validator().isValid(JsonNode.string(value))
}

@Test
class InternationalSchemaFormatsTest {
    @TestCase
    func idnaUsesContextAndBidiRules(): Unit {
        @Expect(formatAccepts("idn-hostname", "실례.테스트"))
        @Expect(formatAccepts("hostname", "xn--9n2bp8q.xn--9t4b11yi5a"))
        @Expect(!formatAccepts("idn-hostname", "a·l"))
        @Expect(!formatAccepts("idn-hostname", "0a.א"))
    }

    @TestCase
    func uriIriAndTemplateAreRegistered(): Unit {
        @Expect(formatAccepts("uri", "https://example.com/a?b=c#d"))
        @Expect(formatAccepts("iri", "https://例え.テスト/路径"))
        @Expect(formatAccepts("uri-template", "https://example.com{/segments*}{?query}"))
        @Expect(!formatAccepts("uri", "https://[@example.org/test.txt"))
    }

    @TestCase
    func uriComponentsUseSeparateDelimiterRules(): Unit {
        @Expect(formatAccepts("uri-reference", "a?q=b:c"))
        @Expect(formatAccepts("uri-reference", "a#b:c"))
        @Expect(formatAccepts("iri-reference", "路径?q=b:c#片段"))
        @Expect(formatAccepts("uri", "https://[::1]/a?b=c:d#e%23f"))
        @Expect(!formatAccepts("uri", "https://example.test/a#b#c"))
        @Expect(!formatAccepts("iri-reference", "路径#片段#第二段"))
        @Expect(!formatAccepts("uri-reference", "1a:b?valid=query"))
        @Expect(!formatAccepts("uri", "https://example.test/a[1]"))
    }

    @TestCase
    func uriRegisteredNamesAcceptEverySubDelimiterAndValidEscapes(): Unit {
        let host = "a!\u{24}&'()*+,;=b%2F"
        @Expect(formatAccepts("uri", "foo://${host}:80/"), true)
        @Expect(formatAccepts("uri-reference", "//${host}/path"), true)
        @Expect(formatAccepts("uri", "foo://a+b/"), true)
        @Expect(formatAccepts("uri", "foo://a%2G/"), false)
        @Expect(formatAccepts("uri-reference", "//a%/path"), false)
        @Expect(formatAccepts("uri", "foo://a[b]/"), false)
        @Expect(formatAccepts("uri", "foo://a+b:not-a-port/"), false)
    }

    @TestCase
    func iriAllowsPrivateUseOnlyInTheQuery(): Unit {
        for (privateUse in ["\u{E000}", "\u{F0000}", "\u{100000}"]) {
            @Expect(formatAccepts("iri-reference", "a?q=b:c${privateUse}#片段"))
            @Expect(!formatAccepts("iri-reference", "a#b:c${privateUse}"))
            @Expect(!formatAccepts("iri-reference", "a#?q=${privateUse}"))
            @Expect(!formatAccepts("iri-reference", "a/${privateUse}"))
        }
        @Expect(!formatAccepts("iri-reference", "a?q=\u{0085}"))
        @Expect(formatAccepts("iri-reference", "a#b:c\u{20000}"))
    }

    @TestCase
    func uriTemplateLiteralGrammarIsIndependentFromExpansion(): Unit {
        @Expect(formatAccepts("uri-template", "https://example.test/a[1]/{name}"))
        @Expect(formatAccepts("uri-template", "[draft]#part#item/{name}"))
        @Expect(formatAccepts("uri-template", "https://example.test/%27/\u{20000}/{name}"))
        @Expect(formatAccepts("uri-template", "https://example.test/'/{name}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/%2{tail}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/a\u{0085}{name}"))
    }

    @TestCase
    func uriTemplateRejectsNonAsciiVariablesWithoutThrowing(): Unit {
        // Reject non-ASCII variable syntax without slicing a partial UTF-8 character.
        for (invalid in ["{中}", "{+中}", "{?q,中}"]) {
            @Expect(formatAccepts("uri-template", invalid), false)
        }
    }

    @TestCase
    func uriTemplateKeepsUnicodeLiteralBytesAndAsciiControls(): Unit {
        // Literal UTF-8 text must survive the template scan, so an IRI host
        // plus an ASCII variable name stays valid.
        @Expect(formatAccepts("uri-template", "https://例え.テスト/{name}"))
        @Expect(formatAccepts("uri-template", "https://例え.テスト/路径/{name}"))
        @Expect(formatAccepts("uri-template", "{name}"))
        @Expect(formatAccepts("uri-template", "https://example.test/a?b={x}#{y}"))
        for (expression in ["{+path}", "{#frag}", "{.ext}", "{/seg*}", "{;p}", "{?q,lang}",
            "{&x}", "{name:3}", "{a,b}"]) {
            @Expect(formatAccepts("uri-template", "https://example.test/${expression}"), true)
        }
        // ASCII control characters stay rejected in literals and expressions.
        @Expect(!formatAccepts("uri-template", "https://example.test/a\u{0001}{x}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/a\t{x}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/{na\u{0001}me}"))
        // Structural template errors still fail.
        @Expect(!formatAccepts("uri-template", "https://example.test/{unclosed"))
        @Expect(!formatAccepts("uri-template", "https://example.test/}{x}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/{}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/{na me}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/{name:}"))
        @Expect(!formatAccepts("uri-template", "https://example.test/{name:12345}"))
    }
}
