"""Generate bounded, non-corpus controls; no change to the admitted fixtures."""
import argparse
import base64
import json
from pathlib import Path

from measure import check_inputs, digest, execute, outcome_matches


MIB = 1024 * 1024


def vectors(inputs):
    definition = json.loads((inputs / 'schema.json').read_text())['$defs']['asset']['properties']['base64']
    image = (inputs / 'limit.png').read_bytes()
    record = {'name': 'A中🐲', 'value': 42}
    schema = {'$defs': {'record': {'type': 'object', 'properties': {
        'name': {'minLength': 3, 'maxLength': 3}, 'value': {'minimum': 0}},
        'required': list(record), 'additionalProperties': False}},
        'items': {'$ref': '#/$defs/record'}}
    yield 'same-shape', schema, json.dumps([record] * 20000, ensure_ascii=False), (0, 'valid')
    for n in (0, 1, 2, 3, 4, 1024, 65536, MIB, 4*MIB, 8*MIB, 16*MIB-1, 16*MIB):
        value = base64.b64encode(image[:n]).decode('ascii')
        result = (2, 'violation= #/minLength ') if not n else (0, 'valid')
        yield 'encoded-' + str(n), definition, json.dumps(value), result
    for delta in (-1, 0, 1):
        n = definition['maxLength'] + delta
        yield 'length-' + str(n), {'maxLength': definition['maxLength']}, '"' + 'a'*n + '"', (
            (2, 'violation= #/maxLength ') if delta > 0 else (0, 'valid'))
        n = 24*MIB + delta
        yield 'decoded-' + str(n), True, '"' + 'a'*n + '"', (
            (3, 'exception=string_too_large ') if delta > 0 else (0, 'valid'))
        n = 512 + delta
        yield 'depth-' + str(n), True, '['*n + '0' + ']'*n, (
            (3, 'exception=max_depth ') if delta > 0 else (0, 'valid'))
        n = 64*MIB + delta
        yield 'bytes-' + str(n), True, '0' + ' '*(n-1), (
            (3, 'exception=document_too_large ') if delta > 0 else (0, 'valid'))
    bad = json.loads((inputs / 'limit.json').read_text())
    asset = bad['assets'][0]
    original = asset['base64']
    schema = json.loads((inputs / 'schema.json').read_text())
    for position in (0, len(original) // 2, len(original) - 1):
        asset['base64'] = original[:position] + '!' + original[position + 1:]
        yield f'invalid-image-{position}', schema, json.dumps(bad), (2, 'violation=/assets/0/base64 ')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('inputs', 'binary', 'out'):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    check_inputs(args.inputs)
    args.out.mkdir()
    data, schema = args.out / 'input.json', args.out / 'schema.json'
    good = True
    with (args.out / 'results.jsonl').open('x') as stream:
        for name, definition, text, (code, expected) in vectors(args.inputs):
            data.write_text(text)
            schema.write_text(json.dumps(definition))
            row = execute(args.binary.resolve(), [data, schema], args.out / (name + '.log'))
            ok = outcome_matches(row, code, expected)
            if name.startswith('invalid-image-'):
                ok = ok and '/properties/base64/pattern ' in row['output']
            row.update(case=name, expected=ok, sha256=digest(data), schema=digest(schema))
            print(json.dumps(row), file=stream, flush=True)
            good &= ok
    data.unlink()
    schema.unlink()
    if not good:
        raise SystemExit('unexpected boundary result; see results.jsonl')


if __name__ == '__main__':
    main()
