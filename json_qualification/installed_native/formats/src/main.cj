package oros_installed_formats

import oros.json.JsonNode
import oros_json_algorithms.{JsonSchema, JsonSchemaConfig, JsonSchemaFormatMode, JsonSchemaFormatRegistry}
import oros_json_schema_formats.StandardInternationalFormats

main(): Unit {
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    formats.install(StandardInternationalFormats())
    let schema = JsonSchema.parse("{\"format\":\"idn-hostname\"}",
        config: JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats))
    if (!schema.validate(JsonNode.string("www.例え.日本")).isEmpty() ||
        schema.validate(JsonNode.string(".")).isEmpty()) { throw Exception("IDN format was not selected") }
    println("PASS json-standalone-formats")
}
