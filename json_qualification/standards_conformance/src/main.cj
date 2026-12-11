/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_standards_conformance

import std.collection.*
import std.fs.*
import std.io.*
import oros.json.*
import oros_json_algorithms.*

private class SuiteStats {
    var passed: Int64 = 0
    var failed: Int64 = 0
    var refused: Int64 = 0
    var optionalIgnored: Int64 = 0

    func pass(): Unit {
        passed++
        println("PASS\t${suite}\t${source}\t${index}")
    }

    // Explicit refusal: the implementation declined to process the schema
    // rather than assert formats it cannot fully support.
    func refuse(): Unit {
        refused++
        println("REFUSED\t${suite}\t${source}\t${index}")
    }

    func ignoreOptional(): Unit {
        optionalIgnored++
        println("OPTIONAL_IGNORED\t${suite}\t${source}\t${index}")
    }

    var suite = ""
    var source = ""
    var index = ""
    func fail(suite: String, source: String, description: String, detail: String): Unit {
        failed++
        println("FAIL\t${suite}\t${source}\t${index}")
        eprintln("${suite} ${source} ${index}: ${description}: ${detail}")
    }
}

private func required(objectValue: JsonObject, name: String): JsonNode {
    objectValue.get(name).getOrThrow({ => Exception("manifest is missing '${name}'") })
}

private func optionalBool(objectValue: JsonObject, name: String): Bool {
    match (objectValue.get(name)) {
        case Some(value) => value.asBool()
        case None => false
    }
}

private func readJson(path: String): JsonNode {
    var result: Option<JsonNode> = None<JsonNode>
    try (file = File(path, OpenMode.Read)) {
        result = Some(JsonNode.parse(readToEnd(file),
            config: JsonReadOptions()))
    }
    result.getOrThrow({ => Exception("failed to read manifest ${path}") })
}

private func runSchema(manifest: JsonObject, stats: SuiteStats, plugin: Option<JsonSchemaFormatProvider>): Unit {
    stats.suite = "json-schema"
    let registry = JsonSchemaRegistry()
    let formats = JsonSchemaFormatRegistry.withCoreFormats()
    if (let Some(provider) <- plugin) { formats.install(provider) }
    let remotes = required(manifest, "remotes").asObject()
    for (remoteIndex in 0..remotes.size()) {
        registry.register(remotes.nameAt(remoteIndex), remotes.valueAt(remoteIndex))
    }
    let files = required(manifest, "files").asArray()
    for (fileIndex in 0..files.size()) {
        let fileObject = files[fileIndex].asObject()
        let source = required(fileObject, "source").asString()
        stats.source = source
        // `optional/format/` suites exist to exercise registered core format
        // validators, so that lane selects assertion mode. No file selects a
        // mode for a schema that declares its own metaschema: those must be
        // judged by the library's default entry point, which decides from the
        // declared vocabulary (see manifests()).
        let config = if (optionalBool(fileObject, "format_assertion")) {
            JsonSchemaConfig(resolver: Some<UriResolver>(registry),
                formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
        } else {
            JsonSchemaConfig(resolver: Some<UriResolver>(registry), formats: formats)
        }
        let groups = required(fileObject, "groups").asArray()
        for (groupIndex in 0..groups.size()) {
            let group = groups[groupIndex].asObject()
            let groupDescription = required(group, "description").asString()
            let schemaNode = required(group, "schema")
            let admission = match (group.get("format_admission")) {
                case Some(value) => value.asString()
                case None => ""
            }
            let tests = required(group, "tests").asArray()
            for (testIndex in 0..tests.size()) {
                let test = tests[testIndex].asObject()
                stats.index = "${groupIndex}:${testIndex}"
                let description = groupDescription + " / " + required(test, "description").asString()
                let expected = required(test, "valid").asBool()
                var actual = false
                var detail = ""
                try {
                    let errors = JsonSchema.fromValue(schemaNode, config: config).validate(required(test, "data"))
                    actual = errors.isEmpty()
                    if (!actual) { detail = errors[0].message }
                } catch (error: JsonException) {
                    if (admission == "refused" && error.code == "unsupported_schema_vocabulary") {
                        stats.refuse()
                        continue
                    }
                    stats.fail("json-schema", source, description, "exception: ${error.message}")
                    continue
                } catch (error: Exception) {
                    stats.fail("json-schema", source, description, "exception: ${error.message}")
                    continue
                }
                if (admission == "refused") {
                    stats.fail("json-schema", source, description, "required format vocabulary was not refused")
                    continue
                }
                if (admission == "optional_ignored") {
                    // An unsupported optional vocabulary permits processing
                    // without its assertions. Neither instance is rejected.
                    if (actual) { stats.ignoreOptional() }
                    else { stats.fail("json-schema", source, description, "optional vocabulary asserted: ${detail}") }
                    continue
                }
                if (actual == expected) { stats.pass() }
                else { stats.fail("json-schema", source, description,
                    if (detail.isEmpty()) { "expected=${expected}, actual=${actual}" }
                    else { "expected=${expected}, actual=${actual}, ${detail}" }) }
            }
        }
    }
}

private func jsonNodeListsEquivalent(actual: ArrayList<JsonNode>, expected: JsonArray): Bool {
    if (actual.size != expected.size()) { return false }
    for (index in 0..actual.size) {
        if (!actual[index].equivalentTo(expected[index])) { return false }
    }
    true
}

private func jsonPathListsEquivalent(actual: ArrayList<String>, expected: JsonArray): Bool {
    if (actual.size != expected.size()) { return false }
    for (index in 0..actual.size) {
        if (actual[index] != expected[index].asString()) { return false }
    }
    true
}

private func matchesAnyJsonPathValueResult(actual: ArrayList<JsonNode>, test: JsonObject): Bool {
    match (test.get("result")) {
        case Some(expected) => return jsonNodeListsEquivalent(actual, expected.asArray())
        case None => ()
    }
    match (test.get("results")) {
        case Some(alternatives) =>
            let expectedValues = alternatives.asArray()
            for (index in 0..expectedValues.size()) {
                if (jsonNodeListsEquivalent(actual, expectedValues[index].asArray())) { return true }
            }
        case None => ()
    }
    false
}

private func matchesAnyJsonPathPathResult(actual: ArrayList<String>, test: JsonObject): Bool {
    match (test.get("result_paths")) {
        case Some(expected) => return jsonPathListsEquivalent(actual, expected.asArray())
        case None => ()
    }
    match (test.get("results_paths")) {
        case Some(alternatives) =>
            let expectedValues = alternatives.asArray()
            for (index in 0..expectedValues.size()) {
                if (jsonPathListsEquivalent(actual, expectedValues[index].asArray())) { return true }
            }
        case None => return true
    }
    false
}

private func runJsonPath(tests: JsonArray, stats: SuiteStats): Unit {
    stats.suite = "jsonpath"
    stats.source = "cts.json"
    for (testIndex in 0..tests.size()) {
        let test = tests[testIndex].asObject()
        stats.index = testIndex.toString()
        let name = required(test, "name").asString()
        let selector = required(test, "selector").asString()
        let invalid = optionalBool(test, "invalid_selector")
        try {
            let path = JsonPath.parse(selector)
            if (invalid) {
                stats.fail("jsonpath", "cts.json", name, "invalid selector was accepted")
                continue
            }
            let matches = path.collect(required(test, "document"))
            let values = ArrayList<JsonNode>()
            let paths = ArrayList<String>()
            for (matched in matches) {
                values.add(matched.value.materialize())
                paths.add(matched.normalizedPath)
            }
            if (matchesAnyJsonPathValueResult(values, test) && matchesAnyJsonPathPathResult(paths, test)) {
                stats.pass()
            } else {
                stats.fail("jsonpath", "cts.json", name,
                    "selector=${selector}, values=${JsonArray(values).toString()}, paths=${paths}")
            }
        } catch (error: Exception) {
            if (invalid) { stats.pass() }
            else { stats.fail("jsonpath", "cts.json", name, "exception: ${error.message}") }
        }
    }
}

private func runJsonPatch(tests: JsonArray, stats: SuiteStats): Unit {
    stats.suite = "json-patch"
    for (testIndex in 0..tests.size()) {
        let test = tests[testIndex].asObject()
        let source = required(test, "source").asString()
        stats.source = source
        stats.index = required(test, "case_index").asInt64().toString()
        let description = match (test.get("comment")) {
            case Some(value) => value.asString()
            case None => "unnamed"
        }
        let expectsError = test.contains("error")
        try {
            let actual = JsonPatch.fromValue(required(test, "patch")).apply(required(test, "doc"))
            if (expectsError) { stats.fail("json-patch", source, description, "expected an error") }
            else if (actual.equivalentTo(required(test, "expected"))) { stats.pass() }
            else { stats.fail("json-patch", source, description,
                "expected=${required(test, "expected")}, actual=${actual}") }
        } catch (error: Exception) {
            if (expectsError) { stats.pass() }
            else { stats.fail("json-patch", source, description, "exception: ${error.message}") }
        }
    }
}

public func runStandards(manifestPath: String, plugin!: Option<JsonSchemaFormatProvider> = None): Bool {
    let manifest = readJson(manifestPath).asObject()
    let stats = SuiteStats()
    runSchema(required(manifest, "schema").asObject(), stats, plugin)
    runJsonPath(required(manifest, "jsonpath").asArray(), stats)
    runJsonPatch(required(manifest, "jsonpatch").asArray(), stats)
    let total = stats.passed + stats.failed + stats.refused + stats.optionalIgnored
    println("SUMMARY\tpassed=${stats.passed}\tfailed=${stats.failed}\trefused=${stats.refused}" +
        "\toptional_ignored=${stats.optionalIgnored}\ttotal=${total}")
    stats.failed == 0
}
