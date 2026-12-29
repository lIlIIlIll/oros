"""Derive D-075 callers: python3 collection_equivalent.py D074_ROOT NEW_ROOT."""

import argparse
import hashlib
from pathlib import Path


# Frozen D-074 collection.cj inputs; never edit or regenerate the old evidence in place.
SOURCES = {
    'Int32': '36bc02862086c10bc8101f67f4f48b8b84e8d4295a6f114355a32c934396540d',
    'UInt64': '0774de29d583018779838aea73349ce04afbea587572bba6ef646d40a77f184f',
    'PairValue': '8dc8621a9c4d418ba7f263df0b0d76b9c60036e70e918c8c050f48c18eb64090',
    'PairRef': 'e9d6af33ae9ef615865684a49fcdefd2638448979cd469d48a4e9160aab6fff3',
}


def derive(name, source):
    if hashlib.sha256(source).hexdigest() != SOURCES[name]:
        raise ValueError(f'{name}: expected frozen D-074 caller')
    compare = f'''private func compareItems(a: {name}, b: {name}): Int64 {{
    match (a.compare(b)) {{
        case Ordering.LT => -1
        case Ordering.EQ => 0
        case Ordering.GT => 1
    }}
}}

'''
    callback = f'compare: ({name}, {name}) -> Int64'
    changes = {
        f'private func heapPush(heap: ArrayList<{name}>, value: {name})':
            compare + f'private func heapPush(heap: ArrayList<{name}>, value: {name}, {callback})',
        f'private func heapPop(heap: ArrayList<{name}>)':
            f'private func heapPop(heap: ArrayList<{name}>, {callback})',
        f'private func sortedDescInsert(list: ArrayList<{name}>, value: {name})':
            f'private func sortedDescInsert(list: ArrayList<{name}>, value: {name}, {callback})',
        '{ a, b => if (a < b) { -1 } else if (a > b) { 1 } else { 0 } }': 'compareItems',
        'list[mid] > value': 'compare(value, list[mid]) < 0',
        'heap[parent] <= heap[i]': 'compare(heap[parent], heap[i]) <= 0',
        'heap[right] < heap[left]': 'compare(heap[right], heap[left]) < 0',
        'heap[i] <= heap[smallest]': 'compare(heap[i], heap[smallest]) <= 0',
        'for (v in group) { h = mixCheck(h, v) }\n            }':
            'for (v in group.toArray()) { h = mixCheck(h, v) }\n            }',
        'count -= group.size\n                acc = (acc + group.size)':
            'let removed = group.toArray()\n                count -= removed.size\n                acc = (acc + removed.size)',
    }
    text = source.decode('utf-8')
    for old, new in changes.items():
        if text.count(old) != 1:
            raise ValueError(f'{name}: ambiguous replacement: {old}')
        text = text.replace(old, new)
    for call in ('heapPush(heap, words[seed & 0x3ff]', 'heapPop(heap', 'sortedDescInsert(list, words[seed & 0x3ff]'):
        if text.count(call + ')') != 2:
            raise ValueError(f'{name}: missing queue phase: {call}')
        text = text.replace(call + ')', call + ', compareItems)')
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('original', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    callers = {name: derive(name, (args.original / name / 'src/collection.cj').read_bytes()) for name in SOURCES}
    args.output.mkdir(exist_ok=False)
    for name, text in callers.items():
        src = args.output / name / 'src'
        src.mkdir(parents=True)
        (src / 'collection.cj').write_text(text, encoding='utf-8')
        (src / 'main.cj').write_text(
            'package oros_delivery_bench\n\nmain(args: Array<String>) {\n    collectionMode(args)\n}\n',
            encoding='utf-8',
        )


if __name__ == '__main__':
    main()
