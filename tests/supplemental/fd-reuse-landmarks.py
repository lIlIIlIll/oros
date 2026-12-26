#!/usr/bin/env python3
"""Locate, attest, and compare the two instrumented close landmarks of a build.

`ol_probe_close` in the instrumented Daily PIE calls libc `close` at two sites:
the ordinary return, and the faulting branch that reports EIO. Supplemental
descriptors are only observed when a close returns into one of those two
addresses, so the addresses must describe the ELF actually under test.

This module derives both addresses from the instruction stream instead of
reusing constants from a previous build:

* exactly two `call` rows target `close@plt` inside `ol_probe_close`;
* the site whose successor tests the libc result is the fault return;
* the other, whose successor runs the stack-canary check, is the ordinary one.

A landmark is rejected unless it follows the call, lies inside the function,
and has the successor instruction its role requires. Wrapped encodings are
folded back into one address map first, so a byte is never missed because
objdump split a long instruction across rows.
"""
import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

SYMBOL = 'ol_probe_close'
LINE = re.compile(r'^\s*([0-9a-f]+):\t([0-9a-f ]+)(?:\t(.*))?$')
CALL = re.compile(r'^\s*([0-9a-f]+):\t([0-9a-f ]+)\tcall\s+[0-9a-f]+ <([^>+]+)(?:\+0x[0-9a-f]+)?>$')


def disassemble(elf, symbol):
    return subprocess.check_output(['objdump', '-d', f'--disassemble={symbol}', elf], text=True)


def image(elf, symbol):
    """Byte image keyed by virtual address, plus the parsed rows."""
    text = disassemble(elf, symbol)
    bytes_at, rows = {}, {}
    for line in text.splitlines():
        match = LINE.match(line)
        if not match:
            continue
        start, payload, mnemonic = int(match[1], 16), bytes.fromhex(match[2]), match[3]
        rows[start] = mnemonic or ''
        for offset, byte in enumerate(payload):
            bytes_at[start + offset] = byte
    if not bytes_at:
        raise SystemExit(f'{symbol}: no machine code found in {elf}')
    return bytes_at, rows, text


def file_digest(path):
    with open(path, 'rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def landmarks(elf):
    bytes_at, rows, text = image(elf, SYMBOL)
    sites = [(int(match[1], 16) + len(bytes.fromhex(match[2])), match[3])
             for match in (CALL.match(line) for line in text.splitlines()) if match]
    closes = [address for address, callee in sites if callee == 'close@plt']
    if len(closes) != 2:
        raise SystemExit(f'{SYMBOL}: expected two libc close call sites, found {len(closes)}')
    start, end = min(rows), max(rows) + len([a for a in bytes_at if a >= max(rows)])
    found = {}
    for address in closes:
        if not start <= address < end:
            raise SystemExit(f'{SYMBOL}: close return 0x{address:x} lies outside the function')
        if not rows.get(address - 5, '').startswith('call'):
            raise SystemExit(f'{SYMBOL}: close return 0x{address:x} does not follow a call')
        successor = rows.get(address, '')
        role = 'fault' if successor.startswith('test') else 'ordinary'
        if role in found:
            raise SystemExit(f'{SYMBOL}: both close returns look like {role}; layout changed')
        found[role] = {'return': address, 'successor': successor.split()[0] if successor else '',
                       'window': bytes(bytes_at[address - 5 + n] for n in range(21)).hex()}
    if found['ordinary']['successor'] == '' or found['fault']['successor'] != 'test':
        raise SystemExit(f'{SYMBOL}: unexpected successor mnemonics')
    return {'elf_sha256': file_digest(elf), 'symbol': SYMBOL,
            'start': start, 'end': end,
            'text_sha256': hashlib.sha256(bytes(bytes_at[a] for a in sorted(bytes_at))).hexdigest(),
            'ordinary': found['ordinary'], 'fault': found['fault']}


def describe(spec):
    ord_, fault = spec['ordinary'], spec['fault']
    lines = [f'ELF_SHA256 {spec["elf_sha256"]}',
             f'{spec["symbol"]} 0x{spec["start"]:x}-0x{spec["end"]:x} text-sha256={spec["text_sha256"]}',
             f'ORDINARY_RETURN 0x{ord_["return"]:x}',
             f'ORDINARY_SUCCESSOR {ord_["successor"]}',
             f'ORDINARY_WINDOW {ord_["window"]}',
             f'FAULT_RETURN 0x{fault["return"]:x}',
             f'FAULT_SUCCESSOR {fault["successor"]}',
             f'FAULT_WINDOW {fault["window"]}']
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('elf', type=Path)
    ap.add_argument('--expect', metavar='NORMAL,FAULT',
                    help='hex landmarks this ELF must reproduce (e.g. 0x689ab8,0x689b2f)')
    ap.add_argument('--json', type=Path, help='write the full attestation here')
    args = ap.parse_args(argv)
    spec = landmarks(str(args.elf))
    print('\n'.join(describe(spec)))
    if args.json is not None:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(spec, indent=2, sort_keys=True) + '\n')
    if args.expect is not None:
        normal, _, fault = args.expect.partition(',')
        for label, expected, actual in (('normal', normal, spec['ordinary']['return']),
                                        ('fault', fault, spec['fault']['return'])):
            if int(expected, 0) != actual:
                raise SystemExit(f'{label} landmark moved: found 0x{actual:x}, expected {expected}')
            print(f'MATCH {label} 0x{actual:x}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
