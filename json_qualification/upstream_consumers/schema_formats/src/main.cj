// Adapted from yjson 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0).
package oros_release_schema_formats
import oros.json.*
import oros_json_algorithms.*
import oros_json_schema_formats.*
main(): Unit {
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    formats.install(StandardInternationalFormats())
    let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
    let schema = JsonSchema.parse("{\"format\":\"idn-hostname\"}", config: config)
    if (!schema.validator().isValid(JsonNode.string("실례.테스트"))) { throw Exception("schema formats") }
    println("schema formats consumer passed")
}
