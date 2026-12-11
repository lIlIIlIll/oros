// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_native
import oros.bytes.ByteView
import oros.io.{BytesReader, MemoryStream}
import oros.json.*
import oros_json_native.*
import oros_json_native_accel.*
import oros_json_backends.*
func nativeRejects(text: String): Bool {
    try {
        try (document = NativeBackends.customNative.parseDocument(text)) {
            let _ = document.materialize()
        }
        false
    } catch (_: JsonException) { true }
}
main(): Unit {
    YJsonNativeAccel.initialize()
    let managed = YJson.parseDocument("{\"n\":42}")
    if (managed.root().member("n").getOrThrow().asInt64() != 42) { throw Exception("native accel") }
    let json = NativeBackends.customNative
    try (document = json.parseDocument("{\"n\":42}")) {
        if (document.root().member("n").getOrThrow().asInt64() != 42) {
            throw Exception("native advanced")
        }
    }
    let codec = JsonCodecs.array(JsonCodecs.int64)
    let streamOutput = MemoryStream()
    json.writeJson([1, 2, 3], streamOutput, codec: codec)
    let streamed = json.fromJson(
        BytesReader(ByteView(streamOutput.takeBytes())), codec: codec)
    if (streamed.size != 3 || streamed[2] != 3) { throw Exception("native stream") }
    for (vector in ["null", " true \r\n", "-0.125e+2", "\"\\u4E2D\\uD83D\\uDE42\"",
        "[null,true,false,-9223372036854775808,18446744073709551615,1.25e-3]",
        "{\"nested\":[{\"x\":1},[]]}"]) {
        try (advanced = json.parseDocument(vector)) {
            let expected = JsonNode.parse(vector).toJson()
            if (advanced.materialize().toJson() != expected) { throw Exception("native semantic") }
        }
    }
    for (vector in ["\"unterminated", "\"bad\\xescape\"", "\"\\uD83Dvalue\"", "01",
        "[1,]", "{\"a\" 1}", "{\"a\":true} trailing"]) {
        if (!nativeRejects(vector)) { throw Exception("native invalid semantic") }
    }
    let text = YJson.toJson([1, 2, 3], codec: codec, options: JsonWriteOptions.pretty())
    let bytes = String.fromUtf8(
        YJson.toJsonBytes([1, 2, 3], codec: codec, options: JsonWriteOptions.pretty()))
    let target = MemoryStream()
    YJson.writeJson([1, 2, 3], target, codec: codec, options: JsonWriteOptions.pretty())
    if (bytes != text || String.fromUtf8(target.takeBytes()) != text) { throw Exception("native writer targets") }
    let html = YJson.toJson("<tag>", codec: JsonCodecs.string,
        options: JsonWriteOptions(htmlSafe: true))
    if (html != "\"\\u003ctag\\u003e\"") { throw Exception("native html safe") }
    try {
        let _ = YJson.toJsonBytes("long", codec: JsonCodecs.string,
            options: JsonWriteOptions(maxOutputBytes: 3))
        throw Exception("native max bytes accepted")
    } catch (error: JsonException) {
        if (error.code != "output_too_large") { throw error }
    }
    println("native consumer passed")
}
