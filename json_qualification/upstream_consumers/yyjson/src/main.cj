// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_yyjson
import oros.bytes.ByteView
import oros.io.{BytesReader, MemoryStream}
import oros.json.*
import oros_json_yyjson.*
import oros_json_backends.*
func yyjsonRejects(text: String): Bool {
    try {
        try (document = YyjsonBackends.yyjson.parseDocument(text)) {
            let _ = document.materialize()
        }
        false
    } catch (_: JsonException) { true }
}
main(): Unit {
    let json = YyjsonBackends.yyjson
    try (document = json.parseDocument("{\"n\":42}")) {
        if (document.root().member("n").getOrThrow().asInt64() != 42) {
            throw Exception("yyjson")
        }
    }
    let codec = JsonCodecs.array(JsonCodecs.int64)
    let streamOutput = MemoryStream()
    json.writeJson([1, 2, 3], streamOutput, codec: codec)
    let streamed = json.fromJson(
        BytesReader(ByteView(streamOutput.takeBytes())), codec: codec)
    if (streamed.size != 3 || streamed[2] != 3) { throw Exception("yyjson stream") }
    for (vector in ["null", " true \r\n", "-0.125e+2", "\"\\u4E2D\\uD83D\\uDE42\"",
        "[null,true,false,-9223372036854775808,18446744073709551615,1.25e-3]",
        "{\"nested\":[{\"x\":1},[]]}"]) {
        try (advanced = json.parseDocument(vector)) {
            let expected = JsonNode.parse(vector).toJson()
            if (advanced.materialize().toJson() != expected) { throw Exception("yyjson semantic") }
        }
    }
    for (vector in ["\"unterminated", "\"bad\\xescape\"", "\"\\uD83Dvalue\"", "01",
        "[1,]", "{\"a\" 1}", "{\"a\":true} trailing"]) {
        if (!yyjsonRejects(vector)) { throw Exception("yyjson invalid semantic") }
    }
    println("yyjson consumer passed")
}
