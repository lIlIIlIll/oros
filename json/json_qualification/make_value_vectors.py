"""Generate independent exact-decimal and small grammar witnesses for Pure JSON."""
import argparse
from decimal import Decimal
import hashlib
import json
import math
import random
import struct


SEED = 0x8A45A2D11C7E2026
EDGE = ['-0', '-0.0', '0e999999999', '1', '1.00', '1e0', '9007199254740993',
        '-9223372036854775808', '-9223372036854775809', '9223372036854775807',
        '9223372036854775808', '18446744073709551615', '18446744073709551616',
        '9.99e1000000000', '1e-1000000000', '2.2250738585072014e-308', '5e-324',
        '1.7976931348623157E+308', '1.7976931348623159E+308', '9007199254740993.1',
        '9007199254740993.1e0', '9007199254740993.' + '0' * 1101 + '1']
SEEDS = ['0', '-0', '1.00e3', 'false', 'null', '[true,-3,0.1]', '{"a":1,"b":2}',
         r'{"a":"\ud83d\ude00","b":"\u00e9"}', r'{"x":"\u0000\n","y":{} }',
         r'{"a":1,"\u0061":2}', r'"\ud800"', '[1,]', '0x1', '["abc"]']
INT_MIN, INT_MAX = -(2**63), 2**63 - 1


def literal(rng):
    lead = rng.choice(EDGE) if rng.randrange(7) == 0 else None
    if lead is not None:
        return lead
    sign = rng.choice(('', '-'))
    coefficient = str(rng.randrange(10 ** rng.randrange(1, 70)))
    fraction = '.' + ''.join(str(rng.randrange(10)) for _ in range(rng.randrange(1, 34))) if rng.randrange(2) else ''
    exponent = rng.choice('eE') + f'{rng.randrange(-385, 346):+04d}' if rng.randrange(2) else ''
    return sign + coefficient + fraction + exponent


def compare_fields(left, right):
    a, b = Decimal(left), Decimal(right)
    order = int(a > b) - int(a < b)
    if a != a.to_integral_value():
        result = 'fraction'
    elif not INT_MIN <= a <= INT_MAX:
        result = 'overflow'
    else:
        result = int(a)
    binary = float(a)
    bits = 'overflow' if math.isinf(binary) else int.from_bytes(struct.pack('>d', binary), 'big')
    return f'compare\t{left}\t{right}\t{order}\t{result}\t{bits}\n'


def invalid_constant(_):
    raise ValueError('non-JSON number')


def reject_duplicate(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate decoded key')
    return result


def scalar_text(value):
    if isinstance(value, str):
        value.encode('utf-8', errors='strict')
    elif isinstance(value, list):
        for member in value:
            scalar_text(member)
    elif isinstance(value, dict):
        for key, member in value.items():
            scalar_text(key)
            scalar_text(member)


def grammar_fields(text):
    try:
        value = json.loads(text, object_pairs_hook=reject_duplicate, parse_float=Decimal,
                           parse_constant=invalid_constant)
        scalar_text(value)
    except (ValueError, UnicodeError):
        return f'reject\t{text}\n'
    return f'accept\t{text}\n'


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('output', type=argparse.FileType('xb'))
    args = cli.parse_args()
    rng = random.Random(SEED)
    source = [compare_fields(a, b) for a in EDGE for b in EDGE]
    source += [compare_fields(literal(rng), literal(rng)) for _ in range(2048)]
    source += [grammar_fields(text) for text in SEEDS]
    mutation = ',:]e+-013"x\\z{[]'
    for _ in range(2048):
        text = rng.choice(SEEDS)
        index = rng.randrange(len(text) + 1)
        end = min(len(text), index + rng.randrange(0, 3))
        source.append(grammar_fields(text[:index] + rng.choice(mutation) + text[end:]))
    data = ''.join(source).encode('utf-8')
    with args.output:
        args.output.write(data)
    print(f'cases={len(source)} seed={SEED:x} sha256={hashlib.sha256(data).hexdigest()}')


if __name__ == '__main__':
    main()
