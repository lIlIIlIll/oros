package oros_json_installed_native

import oros.json.{JsonNode, YJson}
import oros_json_algorithms.{JsonPatch, JsonSchema, JsonSchemaConfig, JsonSchemaFormatMode, JsonSchemaFormatRegistry}
import oros_json_backends.BackendJsonDocument
import oros_json_native.NativeBackends
import oros_json_native_accel.YJsonNativeAccel
import oros_json_schema_formats.StandardInternationalFormats
import oros_json_yyjson.YyjsonBackends

private func check(document: BackendJsonDocument, backend: String): Unit {
    try {
        if (document.metadata().name != backend || !document.metadata().native) { throw Exception("wrong backend") }
        let n = document.root().member("number").getOrThrow()
        if (n.asNumberText() != "18446744073709551616.00e1000000000") { throw Exception("number changed") }
        let recovered = document.materialize()["number"]
        if (recovered.asNumberText() != n.asNumberText()) { throw Exception("materialization changed number") }
    } finally {
        document.close()
    }
}

main(): Unit {
    YJsonNativeAccel.initialize()
    YJsonNativeAccel.initialize()
    if (YJson.fromJson<Int64>("9007199254740993") != 9007199254740993) { throw Exception("machine integer changed") }
    let text = "{\"number\":18446744073709551616.00e1000000000}"
    check(NativeBackends.customNative.parseDocument(text), "custom-native")
    check(YyjsonBackends.yyjson.parseDocument(text), "yyjson")
    let patch = JsonPatch.parse("[{\"op\":\"test\",\"path\":\"/number\",\"value\":18446744073709551616e1000000000}]")
    if (patch.apply(JsonNode.parse(text))["number"].asNumberText() != "18446744073709551616.00e1000000000") {
        throw Exception("Patch test changed the value")
    }
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    formats.install(StandardInternationalFormats())
    let schema = JsonSchema.parse("{\"format\":\"idn-hostname\"}",
        config: JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats))
    if (!schema.validate(JsonNode.string("www.例え.日本")).isEmpty() ||
        schema.validate(JsonNode.string(".")).isEmpty()) { throw Exception("IDN format was not selected") }
    println("PASS json-installed-native")
}
