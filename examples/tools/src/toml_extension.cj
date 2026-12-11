package oros_tools_example

import oros.serialization.{LimitError, Limits, Map, Value, arrayOf}
import oros.toml.{TomlError, TomlRenderError, parse as parseToml, render as renderToml}
import oros.json.parse as parseJson

private func tomlWriteLimit(expected: String, value: Value, limits!: Limits = Limits(),
    output!: Int64 = 16 << 20): Unit {
    var actual = ""
    try { renderToml(value, limits: limits, maxOutputBytes: output) }
    catch (error: LimitError) { actual = error.limit }
    require(actual == expected, "expected TOML output limit ${expected}, got ${actual}")
}

func tomlRenderAndRead(): Unit {
    let root = Map()
    let a = Map()
    let dotted = Map()
    root.put("a.b", Value.Record(dotted))
    root.put("a", Value.Record(a))
    root.put("", Value.Text(""))
    root.put("title", Value.Text("é📁\t\r\n\"\\\u{0000}\u{0008}\u{000c}\u{007f}"))
    dotted.put("empty", Value.Record(Map()))
    a.put("b", Value.Record(Map()))
    a.put("values", arrayOf([Value.Integer(Int64.Min), arrayOf([Value.Boolean(false),
        Value.Text("é")]), arrayOf(Array<Value>())]))
    let document = Value.Record(root)
    let written = renderToml(document)
    require(written.startsWith("\"\" = \"\"\n\"title\" = \"é📁\\t\\r\\n\\\"\\\\\\u0000\\b\\f\\u007F\"\n"),
        "root assignments precede child tables, escaped controls retain their values")
    require(written.contains("[\"a.b\".\"empty\"]\n") && written.contains("[\"a\".\"b\"]\n"),
        "a literal dot is not a table separator, and empty tables are emitted")
    let parsed = parseToml(written).asObject()
    require(parsed.get("").getOrThrow().asText() == "" &&
        parsed.get("title").getOrThrow().asText() == "é📁\t\r\n\"\\\u{0000}\u{0008}\u{000c}\u{007f}",
        "quoted and escaped root data must round trip byte for byte")
    require(parsed.get("a.b").getOrThrow().asObject().get("empty").getOrThrow().asObject().size == 0 &&
        parsed.get("a").getOrThrow().asObject().get("b").getOrThrow().asObject().size == 0,
        "both distinct empty tables survive")
    let values = parsed.get("a").getOrThrow().asObject().get("values").getOrThrow().asArray()
    require(values.size == 3 && values[0].asInteger() == Int64.Min && !values[1].asArray()[0].asBoolean() &&
        values[1].asArray()[1].asText() == "é" && values[2].asArray().size == 0,
        "integer, nested array, empty array and mixed array values remain distinct")
    require(renderToml(Value.Record(parsed)) == written, "TOML normalized serialization is stable")
    require(renderToml(Value.Record(Map()), maxOutputBytes: 0) == "" &&
        renderToml(document, maxOutputBytes: written.size) == written, "exact encoded-byte limits are inclusive")
    tomlWriteLimit("output", document, output: written.size - 1)

    let countRoot = Map()
    let single = Map()
    countRoot.put("a", Value.Record(single))
    single.put("x", arrayOf([Value.Text("é")]))
    let countDoc = Value.Record(countRoot)
    let exact = Limits(maxDepth: 2, maxItems: 3, maxTextBytes: 2)
    let exactResult = parseToml(renderToml(countDoc, limits: exact), limits: exact).asObject()
    require(exactResult.get("a").getOrThrow().asObject().get("x").getOrThrow().asArray()[0].asText() == "é",
        "writer and reader count each table, assignment and array element under the same budget")
    tomlWriteLimit("depth", countDoc, limits: Limits(maxDepth: 1))
    tomlWriteLimit("items", countDoc, limits: Limits(maxItems: 2))
    tomlWriteLimit("text", countDoc, limits: Limits(maxTextBytes: 1))
    let keyed = Map()
    keyed.put("é", Value.Integer(4))
    tomlWriteLimit("text", Value.Record(keyed), limits: Limits(maxTextBytes: 1))

    let exactIntegers = parseJson("{\"i\":1.00,\"j\":-9223372036854775808e0,\"k\":0e999999999999999999999}")
    let normalized = parseToml(renderToml(exactIntegers)).asObject()
    require(normalized.get("i").getOrThrow().asInteger() == 1 &&
        normalized.get("j").getOrThrow().asInteger() == Int64.Min &&
        normalized.get("k").getOrThrow().asInteger() == 0, "only exact Int64 values enter the TOML profile")
    for (text in ["{\"i\":1.5}", "{\"i\":9223372036854775808}", "{\"i\":1e1000000000}", "{\"i\":[1.25]}"]) {
        var unsupportedNumber = false
        try { renderToml(parseJson(text)) } catch (_: TomlRenderError) { unsupportedNumber = true }
        require(unsupportedNumber, "TOML rejects fractional and overflowing values without rounding or text conversion")
    }

    let nullField = Map()
    nullField.put("missing", Value.Null)
    let recordInArray = Map()
    recordInArray.put("unsupported", arrayOf([Value.Record(Map())]))
    let cyclic = Map()
    cyclic.put("self", Value.Record(cyclic))
    let cyclicItems = Array<Value>(1, repeat: Value.Null)
    cyclicItems[0] = arrayOf(cyclicItems)
    let cyclicLeaf = Map()
    cyclicLeaf.put("items", arrayOf(cyclicItems))
    for (bad in [Value.Integer(0), Value.Record(nullField), Value.Record(recordInArray), Value.Record(cyclic)]) {
        var refused = false
        try { renderToml(bad) } catch (_: TomlRenderError) { refused = true }
        require(refused, "root, null, record array item and cyclic table each produce a shape error")
    }
    tomlWriteLimit("depth", Value.Record(cyclicLeaf), limits: Limits(maxDepth: 4))
    let escaped = parseToml("value = \"\\u00E9\\U0001F4C1\"").asObject().get("value").getOrThrow()
    require(escaped.asText() == "é📁", "short and long Unicode escapes decode exact scalar values")
    for (invalid in ["v = \"\\uD800\"", "v = \"\\U00110000\"", "v = \"\\u00G1\"", "v = \"\\u12"]) {
        var malformed = false
        try { parseToml(invalid) } catch (error: TomlError) { malformed = error.line == 1 && error.column > 5 }
        require(malformed, "invalid Unicode escape produces a positioned TOML error")
    }
    let deepLayers: Int64 = 2048
    var deepNode = Value.Integer(7)
    for (_ in 0..deepLayers) { deepNode = arrayOf([deepNode]) }
    let deepRoot = Map()
    deepRoot.put("x", deepNode)
    let deep = Value.Record(deepRoot)
    let deepLimits = Limits(maxDepth: deepLayers, maxItems: deepLayers + 1)
    var deepResult = parseToml(renderToml(deep, limits: deepLimits), limits: deepLimits)
        .asObject().get("x").getOrThrow()
    for (_ in 0..deepLayers) { deepResult = deepResult.asArray()[0] }
    require(deepResult.asInteger() == 7, "deep allowed arrays round trip without consuming the call stack")
}
