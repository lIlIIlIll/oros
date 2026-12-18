package oros.text

import std.unicode.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
func matchesTheSdkLowercaseContainsExpression(): Unit {
    let texts = ["", "abc", "Open File", "Éclair", "ÉCLAIR", "中文夹 English", "Σ", "σ", "ς",
        "İstanbul", "i", "ß", "SS", "e\u{0301}", "\u{00e9}", "Kelvin K"]
    let needles = ["", "a", "OPEN", "éclair", "ÉCLAIR", "ENGLISH", "σ", "Σ", "i", "I", "ß", "ss",
        "SS", "e\u{0301}", "\u{00e9}", "k", "K", "K"]
    for (text in texts) {
        for (needle in needles) {
            let query = CaseInsensitiveQuery(needle)
            @Expect(query.matches(text), text.toLower().contains(needle.toLower()))
        }
    }
}

@Test
func matchesAsciiRepeatedlyAndHandlesEdges(): Unit {
    let query = CaseInsensitiveQuery("abc")
    @Expect(query.matches("xxAbCyy"))
    @Expect(query.matches("ABC"))
    @Expect(!query.matches("ab"))
    @Expect(!query.matches("abx"))
    @Expect(CaseInsensitiveQuery("").matches(""))
    @Expect(CaseInsensitiveQuery("").matches("anything"))
    @Expect(CaseInsensitiveQuery("É").matches("é"))
    @Expect(!CaseInsensitiveQuery("É").matches("E"))
    @Expect(!CaseInsensitiveQuery("e\u{0301}").matches("\u{00e9}"))
    @Expect(!CaseInsensitiveQuery("ss").matches("ß"))
}
