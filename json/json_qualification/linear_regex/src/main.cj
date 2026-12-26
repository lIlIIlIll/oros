package probe

import std.fs.*
import std.time.*
import oros.json.*
import oros_json_algorithms.*

func run(args: Array<String>): Int64 {
    let reading = MonoTime.now()
    let input = String.fromUtf8(File.readFrom(Path(args[0])))
    let definition = String.fromUtf8(File.readFrom(Path(args[1])))
    let work: Int64 = 131072 * 64 + 147456 * 4
    let config = JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject, maxDepth: 512,
        maxInputBytes: 67108864, maxBufferedValueBytes: 67108864, maxStringBytes: 25165824)
    let limits = JsonSchemaLimits(maxEvaluations: work, maxRefResolutions: work,
        maxRegexSteps: work * 4, maxErrors: 20, maxDepth: 512)
    let start = MonoTime.now()
    let root = JsonNode.parse(input, config: config)
    let parsed = MonoTime.now()
    let document = JsonNode.parse(definition)
    let before = MonoTime.now()
    let schema = JsonSchema(document, config: JsonSchemaConfig(limits: limits))
    let compiled = MonoTime.now()
    let validator = schema.validator()
    let ready = MonoTime.now()
    println("read_ns=${(start - reading).toNanoseconds()}")
    println("parse_ns=${(parsed - start).toNanoseconds()}")
    println("schema_ns=${(before - parsed).toNanoseconds()}")
    println("compile_ns=${(compiled - before).toNanoseconds()}")
    println("validator_ns=${(ready - compiled).toNanoseconds()}")
    let check = MonoTime.now()
    try {
        let errors = validator.validate(root)
        if (!errors.isEmpty()) {
            let first = errors[0]
            println("violation=${first.instancePath} ${first.schemaPath} ${first.message}")
            return 2
        }
    } finally {
        println("validate_ns=${(MonoTime.now() - check).toNanoseconds()}")
    }
    if (args.size > 2) {
        let writing = MonoTime.now()
        let text = root.toJson(options: JsonWriteOptions(maxDepth: 512, maxOutputBytes: 67108864))
        println("serialize_ns=${(MonoTime.now() - writing).toNanoseconds()}")
        File.writeTo(Path(args[2]), text.toArray())
    }
    println("valid")
    return 0
}

main(args: Array<String>): Int64 {
    try { run(args) } catch (e: JsonException) {
        println("exception=${e.code} ${e.message}")
        3
    }
}
