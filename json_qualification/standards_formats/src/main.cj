package oros_json_standards_formats

import oros.json.{JsonException, JsonNode}
import oros_json_algorithms.{JsonSchema, JsonSchemaConfig, JsonSchemaFormatRegistry, JsonSchemaRegistry, UriResolver}
import oros_json_standards_conformance.runStandards
import oros_json_schema_formats.StandardInternationalFormats
import std.env.{exit, getCommandLine}

private func checkFormatVocabulary(provider: StandardInternationalFormats): Unit {
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    formats.install(provider)
    let resources = JsonSchemaRegistry()
    let meta = "https://example.test/assertion"
    resources.register(meta, """
        {"$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/format-assertion":true}}
    """)
    resources.register("https://example.test/asserting-ipv4", "{\"$schema\":\"${meta}\",\"format\":\"ipv4\"}")
    resources.register("https://example.test/stock", """
        {"$schema":"https://json-schema.org/draft/2020-12/schema","format":"ipv4",
         "properties":{"example":{"format":"application-specific"}}}
    """)
    let config = JsonSchemaConfig(resolver: Some<UriResolver>(resources), formats: formats)
    let invalid = JsonNode.string("not-an-ipv4")
    let valid = JsonNode.string("127.0.0.1")
    let stockRoot = JsonSchema.parse("{\"$ref\":\"https://example.test/asserting-ipv4\"}", config: config)
    let conditional = JsonSchema.parse("""
        {"if":{"$ref":"https://example.test/asserting-ipv4"},"then":false,"else":true}
    """, config: config)
    let assertingRoot = JsonSchema.parse("""
        {"$schema":"https://example.test/assertion","$ref":"https://example.test/stock",
         "$defs":{"stock":{"$id":"https://example.test/local-stock",
                           "$schema":"https://json-schema.org/draft/2020-12/schema",
                           "format":"application-specific"}}}
    """, config: config)
    if (!stockRoot.isValid(valid) || stockRoot.isValid(invalid) ||
        conditional.isValid(valid) || !conditional.isValid(invalid) || !assertingRoot.isValid(invalid)) {
        throw Exception("Format assertions did not follow the evaluated schema resource")
    }
    let bundle = """
        {"$ref":"REF","$defs":{
          "strict":{"$id":"https://example.test/local/strictSUFFIX","$schema":"https://example.test/local/meta",
                    "format":"ipv4","$defs":{"address":{"format":"ipv4"}}},
          "meta":{"$id":"https://example.test/local/metaSUFFIX","$vocabulary":{
            "https://json-schema.org/draft/2020-12/vocab/format-assertion":true}}
        }}
        """
    let stockBundle = """
        {"$schema":"https://example.test/assertion","$ref":"REF",
         "$defs":{"stock":{"$id":"https://example.test/local/stockSUFFIX",
                           "$schema":"https://json-schema.org/draft/2020-12/schema","format":"ipv4"}},
         "properties":{"address":{"$id":"https://example.test/local/inline-stockSUFFIX",
                                 "$schema":"https://json-schema.org/draft/2020-12/schema","format":"ipv4"}}}
        """
    let stockAddress = JsonNode.parse("{\"address\":\"not-an-ipv4\"}")
    for (suffix in ["", "#"]) {
        let strict = bundle.replace("SUFFIX", suffix)
        for (reference in ["#/$defs/strict", "https://example.test/local/strict",
            "#/$defs/strict/$defs/address", "https://example.test/local/strict#/$defs/address"]) {
            let schema = JsonSchema.parse(strict.replace("REF", reference), config: config)
            if (!schema.isValid(valid) || schema.isValid(invalid)) {
                throw Exception("Format assertions did not follow the owner of ${reference} (ID suffix '${suffix}')")
            }
        }
        let stock = stockBundle.replace("SUFFIX", suffix)
        for (reference in ["#/$defs/stock", "https://example.test/local/stock"]) {
            let schema = JsonSchema.parse(stock.replace("REF", reference), config: config)
            if (!schema.isValid(invalid) || !schema.isValid(stockAddress)) {
                throw Exception("Stock dialect did not override assertions at ${reference} (ID suffix '${suffix}')")
            }
        }
    }
    let ipv6 = JsonSchema.parse("{\"$schema\":\"${meta}\",\"format\":\"ipv6\"}", config: config)
    if (!ipv6.isValid(JsonNode.string("::192.0.2.1")) || ipv6.isValid(JsonNode.string("192.0.2.1::"))) {
        throw Exception("Required format vocabulary did not enforce the IPv6 dotted-quad position")
    }
    let idn = JsonSchema.parse("{\"$schema\":\"${meta}\",\"format\":\"idn-hostname\"}", config: config)
    if (!idn.isValid(JsonNode.string("例え.テスト")) || idn.isValid(JsonNode.string("-bad.example"))) {
        throw Exception("Required format vocabulary did not use the installed IDN validator")
    }
    try {
        let _ = JsonSchema.parse("{\"$schema\":\"${meta}\",\"format\":\"application-specific\"}", config: config)
    } catch (error: JsonException) {
        if (error.code == "unsupported_schema_format") { return }
        throw error
    }
    throw Exception("Required format vocabulary admitted an unregistered format")
}

main(): Unit {
    let args = getCommandLine()
    if (args.size != 2) { eprintln("usage: standards_formats MANIFEST"); exit(2) }
    let provider = StandardInternationalFormats()
    checkFormatVocabulary(provider)
    if (!runStandards(args[1], plugin: Some(provider))) { exit(1) }
}
