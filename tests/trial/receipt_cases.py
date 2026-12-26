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


def run_lanes(executables, case, release, extract, archive, expected, needle=None):
    for lane, exe in executables.items():
        process = subprocess.run([exe, '--release', release, '--bundle', release / 'signoff',
                                  '--extract', extract, '--archive', archive], capture_output=True)
        if process.returncode != expected:
            raise ValueError(f'{lane} {case}: status {process.returncode}, expected {expected}')
        if needle is not None and needle.encode() not in process.stderr + process.stdout:
            raise ValueError(f'{lane} {case}: output did not mention {needle!r}')
        if expected == 0 and not process.stdout.endswith(f'trial-{lane}: PASS\n'.encode()):
            raise ValueError(f'{lane} {case}: no success record')
        print(f'PASS receipt-{case} {lane}')


def replace_receipt_field(text, key, old_value, new_value):
    pattern = r'(' + re.escape(json.dumps(key)) + r'\s*:\s*)' + re.escape(json.dumps(old_value))
    changed, matches = re.subn(pattern, lambda match: match[1] + json.dumps(new_value), text)
    if matches != 1 or changed == text:
        raise ValueError(f'receipt mutation did not replace exactly one {key} field')
    return changed.encode()


def check_receipt_numbers(source, work, archive, extract, executables):
    text = (source / 'receipt.json').read_text(encoding='utf-8')
    parsed = json.loads(text, parse_float=Decimal)
    medians = parsed['median_ns_per_operation']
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
        needle = f'{key} median does not equal' if expected == 4 else None
        run_lanes(executables, case, release, extract, archive, expected, needle)

    # Archive path independence: a differently named symlink to the same bytes must pass.
    renamed = work / 'renamed-consumer-copy.tar'
    renamed.symlink_to(archive)
    run_lanes(executables, 'renamed-archive', source, extract, renamed, 0)

    # Receipt target and archive metadata refusals under recomputed digests.
    target = parsed['target']
    arc = parsed['archive']
    flipped = arc['sha256'][:-1] + ('0' if arc['sha256'][-1] != '0' else '1')
    for case, key, old, new, needle in [
        ('bad-target-format', 'target', target, target.replace(' / Cangjie Daily ', ' / Cangjie '), 'receipt.json: target must start with'),
        ('archive-name-mismatch', 'name', arc['name'], 'other-name.tar', 'receipt archive name'),
        ('archive-digest-mismatch', 'sha256', arc['sha256'], flipped, 'receipt archive digest'),
    ]:
        release = work / case
        release_with_receipt(source, release, replace_receipt_field(text, key, old, new))
        run_lanes(executables, case, release, extract, archive, 4, needle)

    # Extracted README first line must match receipt.target.
    bad_extract = work / 'bad-readme-extract'
    bad_extract.mkdir()
    for entry in extract.iterdir():
        if entry.name == 'README.txt':
            lines = entry.read_text(encoding='utf-8').splitlines(keepends=True)
            lines[0] = 'Oros for the pinned Linux x86_64 Cangjie Daily 1.3.0-alpha.19990101000000\n'
            (bad_extract / entry.name).write_text(''.join(lines), encoding='utf-8')
        else:
            link_tree(entry, bad_extract / entry.name)
    run_lanes(executables, 'readme-target-mismatch', source, bad_extract, archive, 4, 'README.txt target')

    # DELIVERY-SHA256SUMS with two .tar entries must be refused.
    two_tars = work / 'manifest-two-tars'
    two_tars.mkdir()
    for entry in source.iterdir():
        if entry.name == 'DELIVERY-SHA256SUMS':
            extra = f"{arc['sha256']}  extra-copy.tar\n"
            (two_tars / entry.name).write_text(entry.read_text(encoding='utf-8') + extra, encoding='utf-8')
        else:
            link_tree(entry, two_tars / entry.name)
    run_lanes(executables, 'manifest-two-tars', two_tars, extract, archive, 4, 'DELIVERY-SHA256SUMS names 2 archives')


if __name__ == '__main__':
    source, work, archive, extract, pure, backend = (Path(x).resolve(strict=True) for x in sys.argv[1:])
    check_receipt_numbers(source, work, archive, extract, {'pure': pure, 'backend': backend})
