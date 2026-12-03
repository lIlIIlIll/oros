#!/usr/bin/env python3
import re
import sys
from pathlib import Path

# Exact ordered markers; order-neutral events omitted unless a qualified emitter
# writes them through the same locked stream as the native trace.
PR01 = [
    r'\[file-extra\] PR01 checked-open key=1',
    r'\[file-extra\] PR01 cancellation-returned-before-register key=1',
    r'\[file-extra\] PR01 callback key=1',
    r'\[file-extra\] PR01 register-return key=1',
    r'\[ol\] submit key=1 op=2 control=0',
    r'\[ol\] ack key=1 status=-1 count=0',
    r'\[file-extra\] PR01 observed Cancelled\(0\) data-syscalls=0 dst=XX',
    r'PASS file-extra-pr01',
]
PR04 = [
    r'\[host\] publish key=4',
    r'\[file-extra\] PR04 sealed submit=0 ack=0 invoke=1 credits=2 bytes=4096',
    r'\[adapter\] authority-returned key=4',
    r'\[file-extra\] PR04 observed Closed\(0\) credits=1 bytes=2048',
    r'\[ol\] ack key=3 status=0 count=2',
    r'PASS nm-m6-notify',
]
PR05 = [
    r'\[ol\] ack key=1 status=0 count=2',
    r'\[host\] publish key=1',
    r'\[adapter\] authority-returned key=1',
    r'\[file-extra\] PR05 completed=true stores=1 await-returned=false late-cancel-returned=true',
    r'\[file-extra\] PR05 await-return result=2',
    r'PASS file-extra-pr05',
]
PR15 = [
    r'\[file-extra\] PR15 wrong-binding rejected A-live B-live',
    r'\[file-extra\] PR15 A=7 B=13',
    r'PASS file-extra-pr15',
]
PR24 = [
    r'\[ol\] submit key=1 op=2 control=0',
    r'\[qualification\] host refusal=bytes free-credits=1 free-bytes=0 needed=2048',
    r'\[file-extra\] PR24 Busy\(0\) invoke=0 native=0 dst=X ledger=1,2048',
    r'\[adapter\] authority-returned key=1',
    r'\[ol\] submit key=2 op=2 control=0',
    r'\[file-extra\] PR24 B-eligible invoke=1 transferred=1',
    r'PASS file-extra-pr24',
]
NE10 = [
    r'\[ol\] submit key=1 op=2 control=0',
    r'\[file-extra\] NE10 future-only op-pending dst=XX',
    r'\[ol\] syscall key=1 op=pread offset=0 bytes=2',
    r'\[ol\] ack key=1 status=0 count=2',
    r'\[file-extra\] NE10 sdk-flag=true result=2',
    r'\[ol\] submit key=2 op=2 control=0',
    r'\[ol\] ack key=2 status=-2 count=0',
    r'\[file-extra\] NE10 manual-due TimedOut\(0\) data-syscalls=0',
    r'PASS file-extra-ne10',
]
CASES = {
    'pr01': (PR01, [r'\[ol\] syscall key=1 .*']),
    'pr04': (PR04, [r'\[ol\] (?:submit|ack|syscall) key=4 .*']),
    'pr05': (PR05, [r'\[ol\] stop offer key=1 .*']),
    'pr15': (PR15, []),
    'pr24': (PR24, []),
    'ne10': (NE10, [r'\[ol\] stop offer key=1 .*', r'\[ol\] syscall key=2 .*']),
}

def evaluate(lines, expected, forbidden):
    marks = [[i for i, line in enumerate(lines) if re.fullmatch(pattern, line)] for pattern in expected]
    if any(len(match) != 1 for match in marks):
        return False, [pattern for pattern, match in zip(expected, marks) if len(match) != 1]
    indices = [match[0] for match in marks]
    if any(right <= left for left, right in zip(indices, indices[1:])):
        return False, ['critical markers out of order']
    unexpected = [pattern for pattern in forbidden if any(re.fullmatch(pattern, line) for line in lines)]
    return not unexpected, unexpected


def main(directory, strict_pr05=False):
    failed = False
    checks = dict(CASES)
    strict = [pattern.replace('await-returned=false', 'wait-returned=false') for pattern in PR05]
    if strict_pr05:
        checks['pr05'] = (strict, checks['pr05'][1])
    elif (directory / 'file-extra-pr05-strict.log').exists():
        checks['pr05-strict'] = (strict, checks['pr05'][1])
    for name, (good, forbidden) in checks.items():
        lines = (directory / f'file-extra-{name}.log').read_text().splitlines()
        passed, reasons = evaluate(lines, good, forbidden)
        if passed:
            # One targeted negative control: move the chosen event before its
            # immediate predecessor. No modification to original raw logs.
            second = next(i for i, line in enumerate(lines) if re.fullmatch(good[1], line))
            first = next(i for i, line in enumerate(lines) if re.fullmatch(good[0], line))
            edited = lines[:]
            edited[first], edited[second] = edited[second], edited[first]
            if evaluate(edited, good, forbidden)[0]:
                raise AssertionError(f'{name}: wrong-order control was accepted')
            print(f'{name.upper()} PASS; checker rejects one reversed pair')
        else:
            failed = True
            print(f'{name.upper()} FAIL: {reasons}')
    return failed

if __name__ == '__main__':
    sys.exit(main(Path(sys.argv[1]), strict_pr05='--strict-pr05' in sys.argv[2:]))
