"""Generate the same bounded internal executable in two disposable source copies."""
import argparse
import json
from pathlib import Path
import random
import shutil


SOURCE = r'''package oros_json_algorithms

import oros.json.*
import std.time.MonoTime

func compare(pattern: String, text: String, limit: Int64, full: Bool, ire: Bool): Unit {
    try {
        let regex = LinearRegex.compile(pattern, LinearRegexBudget(10000, "compile"), iRegexp: ire)
        let found = regex.find(text, LinearRegexBudget(limit, "match"), full: full)
        println("R ${found}")
    } catch (e: JsonException) { println("R JsonException ${e.code} ${e.message}") }
}

func validate(definition: String, text: String, limit: Int64): Unit {
    try {
        let options = JsonSchemaConfig(limits: JsonSchemaLimits(maxRegexSteps: limit, maxErrors: 4))
        let result = JsonSchema.parse(definition, config: options).validate(JsonNode.parse(text))
        println("S ${result.size}")
        for (index in 0..result.size) {
            let item = result[index]
            println("V ${item.code} ${item.instancePath} ${item.schemaPath} ${item.message}")
        }
    } catch (e: JsonException) { println("S JsonException ${e.code} ${e.message}") }
}

func bench(pattern: String, text: String, rounds: Int64): Unit {
    let start = MonoTime.now()
    let regex = LinearRegex.compile(pattern, LinearRegexBudget(10000, "compile"))
    let compiled = MonoTime.now()
    for (_ in 0..rounds) {
        if (!regex.find(text, LinearRegexBudget(1000000, "match"))) {
            throw IllegalStateException("missing match")
        }
    }
    let done = MonoTime.now()
    println("B ${text.size} ${rounds} ${(compiled - start).toNanoseconds()} ${(done - compiled).toNanoseconds()}")
}

main(): Unit {
    let patterns = [PATTERNS]
    let texts = [TEXTS]
    let schemas = [SCHEMAS]
    let values = [VALUES]
    for (i in 0..texts.size) {
        for (limit in [1, 3, 4, 8, 32, 10000]) {
            compare(patterns[i], texts[i], limit, i % 2 == 0, i % 3 == 0)
            validate(schemas[i], values[i], limit)
        }
    }
    let builder = StringBuilder()
    for (_ in 0..65536) { builder.append("a") }
    let longText = builder.toString()
    for (_ in 0..4) {
        bench("cat", "cat", 10000)
        bench("^[a-z]+$", longText, 4)
    }
}
'''


def program():
    rng = random.Random(20261221)
    atoms = ['a', '中', '🐲', '.', '[a-c]', '[^0-9]', r'\w', '(?:a|)', '(?:a+|中)', '(?:|b*)']
    patterns = ['(', '[', '(?=a)', r'(a)\1', '', r'\b', r'\B', '^$', '$', 'a']
    for _ in range(246):
        body = ''.join(rng.choice(atoms) + rng.choice(['', '*', '+', '?', '{1,3}'])
                       for _ in range(rng.randrange(1, 4)))
        patterns.append(rng.choice(['', '^', r'\b']) + body + rng.choice(['', '$', r'\B']))
    texts = [''.join(rng.choices('abc_7中🐲\u0301\r\n\u2028', k=rng.randrange(12))) for _ in patterns]
    schemas, values = [], []
    for pattern, text in zip(patterns, texts):
        leaf = dict(type='string', pattern=pattern, minLength=rng.randrange(5), maxLength=rng.randrange(10))
        key = 'x~/y'
        schemas.append(json.dumps({'$defs': {'v': leaf}, 'required': [key], 'properties': {
            key: {'items': {'$ref': '#/$defs/v'}}}, 'additionalProperties': False}, ensure_ascii=False))
        values.append(json.dumps(rng.choice([{}, {key: [text, 1]}, {key: [text, text], 'extra': 0}]),
                                 ensure_ascii=False))
    # Keep positive paths in the sample even when most random patterns reject.
    for i in range(12, len(patterns), 5):
        size = len(texts[i])
        schemas[i] = json.dumps({'properties': {'x~/y': {
            'type': 'string', 'minLength': size, 'maxLength': size, 'pattern': '^'}}})
        values[i] = json.dumps({'x~/y': texts[i]}, ensure_ascii=False)
    source = SOURCE
    for name, items in zip(('PATTERNS', 'TEXTS', 'SCHEMAS', 'VALUES'), (patterns, texts, schemas, values)):
        literals = ',\n        '.join(json.dumps(item, ensure_ascii=False) for item in items)
        source = source.replace(name, literals.replace('\u2028', r'\u{2028}'))
    return source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    args.out.mkdir()
    for package in ('src/core', 'src/json/json_algorithms'):
        shutil.copytree(args.root / package, args.out / package, ignore=shutil.ignore_patterns('target', 'cjpm.lock'))
    manifest = args.out / 'src/json/json_algorithms/cjpm.toml'
    text = manifest.read_text()
    if text.count('output-type = "static"') != 1:
        raise SystemExit('unexpected algorithms manifest')
    manifest.write_text(text.replace('output-type = "static"', 'output-type = "executable"'))
    (args.out / 'src/json/json_algorithms/src/oracle.cj').write_text(program())


if __name__ == '__main__':
    main()
