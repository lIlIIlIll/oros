"""Check exact receipt numbers through both real consumer lanes."""
from decimal import Decimal
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys


def digest(data):
    return sha256(data).hexdigest()


def rewrite_manifest(original, updates):
    lines = original.read_text(encoding='utf-8').splitlines()
    seen = set()
    for i, line in enumerate(lines):
        _, name = line.split('  ', 1)
        if name in updates:
            lines[i] = f'{updates[name]}  {name}'
            seen.add(name)
    if seen != set(updates):
        raise ValueError('receipt evidence is missing from its digest manifest')
    return ('\n'.join(lines) + '\n').encode()


def link_tree(entry, output):
    if entry.is_dir():
        output.mkdir()
        for child in entry.iterdir():
            link_tree(child, output / child.name)
    else:
        output.symlink_to(entry)


def release_with_receipt(source, dest, receipt):
    dest.mkdir()
    for entry in source.iterdir():
        if entry.name not in {'receipt.json', 'SHA256SUMS', 'DELIVERY-SHA256SUMS', 'signoff'}:
            link_tree(entry, dest / entry.name)
    (dest / 'receipt.json').write_bytes(receipt)
    updates = {'receipt.json': digest(receipt)}
    prior_receipt = digest((source / 'receipt.json').read_bytes()).encode()
    bound = {'attestation.json', 'current.tsv'}
    signoff = dest / 'signoff'
    signoff.mkdir()
    for entry in (source / 'signoff').iterdir():
        output = signoff / entry.name
        if entry.name in bound:
            original = entry.read_bytes()
            changed = original.replace(prior_receipt, updates['receipt.json'].encode())
            if changed == original:
                raise ValueError(f'{entry.name} did not bind the original receipt')
            output.write_bytes(changed)
        else:
            link_tree(entry, output)
    sums = rewrite_manifest(source / 'SHA256SUMS', updates)
    updates.update({f'signoff/{name}': digest((signoff / name).read_bytes()) for name in bound})
    (dest / 'SHA256SUMS').write_bytes(sums)
    updates['SHA256SUMS'] = digest(sums)
    names = (dest / 'DELIVERY-SHA256SUMS')
    names.write_bytes(rewrite_manifest(source / names.name, updates))
    subprocess.run(['sha256sum', '--check', '--strict', '--status', names.name], cwd=dest, check=True)


def check_receipt_numbers(source, work, archive, extract, executables):
    text = (source / 'receipt.json').read_text(encoding='utf-8')
    medians = json.loads(text, parse_float=Decimal)['median_ns_per_operation']
    cases = []
    for key, value in medians.items():
        decimal = Decimal(value)
        if decimal == decimal.to_integral_value():
            cases.append(('alternate-spelling', key, f'{decimal:.0f}' if isinstance(value, Decimal) else f'{decimal:.1f}', 0))
            break
    else:
        key, value = next(iter(medians.items()))
        cases.append(('alternate-spelling', key, f'{Decimal(value):E}', 0))
    key, value = next(iter(medians.items()))
    cases.append(('changed-number', key, str(Decimal(value) + Decimal('0.1')), 4))
    for case, key, replacement, expected in cases:
        pattern = r'(' + re.escape(json.dumps(key)) + r'\s*:\s*)-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?'
        changed, matches = re.subn(pattern, lambda match: match[1] + replacement, text)
        if matches != 1 or changed == text:
            raise ValueError('receipt mutation did not replace exactly one number')
        release = work / case
        release_with_receipt(source, release, changed.encode())
        for lane, exe in executables.items():
            process = subprocess.run([exe, '--release', release, '--bundle', release / 'signoff',
                                      '--extract', extract, '--archive', archive], capture_output=True)
            if process.returncode != expected:
                raise ValueError(f'{lane} {case}: status {process.returncode}, expected {expected}')
            if expected == 4 and f'{key} median does not equal'.encode() not in process.stderr + process.stdout:
                raise ValueError(f'{lane} {case}: refusal did not identify the mutated median')
            if expected == 0 and not process.stdout.endswith(f'trial-{lane}: PASS\n'.encode()):
                raise ValueError(f'{lane} {case}: no success record')
            print(f'PASS receipt-{case} {lane}')


if __name__ == '__main__':
    source, work, archive, extract, pure, backend = (Path(x).resolve(strict=True) for x in sys.argv[1:])
    check_receipt_numbers(source, work, archive, extract, {'pure': pure, 'backend': backend})
