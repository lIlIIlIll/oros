// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_core
import oros.json.*
func rejects(text: String): Bool {
    try { let _ = JsonNode.parse(text); false } catch (_: JsonException) { true }
}
main(): Unit {
    let value = JsonNode.parse("{\"ok\":true}").asObject()
    if (!value.get("ok").getOrThrow().asBool()) { throw Exception("core") }
    let compact = YJson.parseDocument(unsafe { "[1,2,3]".rawData() })
    if (compact.root().element(2).getOrThrow().asInt64() != 3) { throw Exception("compact") }
    for (text in ["null", " true \r\n", "-0.125e+2", "\"\\u4E2D\\uD83D\\uDE42\"",
        "[null,true,false,-9223372036854775808,18446744073709551615,1.25e-3]",
        "{\"nested\":[{\"x\":1},[]]}"]) {
        let canonical = JsonNode.parse(text).toJson()
        if (YJson.parseDocument(text).root().materialize().toJson() != canonical) {
            throw Exception("core semantic")
        }
    }
    for (text in ["\"unterminated", "\"bad\\xescape\"", "\"\\uD83Dvalue\"", "01",
        "[1,]", "{\"a\" 1}", "{\"a\":true} trailing"]) {
        if (!rejects(text)) { throw Exception("core invalid semantic") }
    }
    println("core consumer passed")
}
