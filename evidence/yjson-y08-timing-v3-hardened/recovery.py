"""Canonical recovery attestation for the hardened Y08 timing campaign.

The supervisor owns the one authoritative execution record. If it dies after
admitting a campaign and before writing closure, no one may replay the run and
no one may simply manufacture a normal exit record. Recovery may only seal the
retained prefix as a failure once the original container is proven absent and
the supervisor's execution lock is free. This module renders and validates that
attestation; it never launches a workload.

usage:
  recovery.py write DESIGN OUTPUT-TREE RUNNER-EXIT HOST-ADMISSION HOST-LAUNCH
  recovery.py check DESIGN RECOVERY.json
"""
import json
from pathlib import Path
import re
import sys

SCHEMA = 'oros-y08-timing-hardened-recovery-v1'
PREFIX = 'ol-y08-h-'
TERMINAL_RC = 70
KEYS = frozenset(('schema', 'reason', 'container', 'container-presence',
                  'supervisor-lock', 'output-tree', 'runner-exit',
                  'host-admission', 'host-launch', 'terminal-rc'))
TREES = ('present', 'absent-at-recovery')
HEX64 = re.compile(r'^[a-f0-9]{64}$')
EXIT = re.compile(r'^(0|[1-9][0-9]{0,2})$')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def container_name(design):
    require(HEX64.fullmatch(design or '') is not None, 'design is not 64 lowercase hex digits')
    return PREFIX + design[:24]


def attestation(design, output_tree, runner_exit, host_admission='absent-at-recovery',
                host_launch='absent-at-recovery'):
    """Build the exact record fresh recovery must write; runner_exit is None if absent."""
    require(output_tree in TREES, 'unknown output-tree state')
    require(host_admission in TREES and host_launch in TREES,
            'unknown retained host artifact state')
    if runner_exit is not None:
        text = str(runner_exit)
        require(EXIT.fullmatch(text) is not None and int(text) <= 255,
                'runner exit is not an unsigned byte')
        runner_exit = text
    if output_tree == 'absent-at-recovery':
        require(runner_exit is None, 'a missing output tree cannot carry a runner exit')
        runner_exit = 'absent'
    elif runner_exit is None:
        runner_exit = 'absent'
    return {
        'schema': SCHEMA,
        'reason': 'supervisor-retired-without-closure',
        'container': container_name(design),
        'container-presence': 'absent',
        'supervisor-lock': 'free',
        'output-tree': output_tree,
        'runner-exit': runner_exit,
        'host-admission': host_admission,
        'host-launch': host_launch,
        'terminal-rc': TERMINAL_RC,
    }


def render(record):
    return json.dumps(record, sort_keys=True, separators=(',', ':')) + '\n'


def parse(text, design):
    """Validate canonical bytes and return the record; any deviation is fatal."""
    try:
        record = json.loads(text)
    except ValueError as error:
        raise ValueError(f'recovery attestation is not JSON: {error}') from error
    require(isinstance(record, dict), 'recovery attestation is not an object')
    require(set(record) == KEYS, 'recovery attestation has unexpected keys')
    require(record['schema'] == SCHEMA, 'recovery schema mismatch')
    require(record['reason'] == 'supervisor-retired-without-closure', 'recovery reason mismatch')
    require(record['container'] == container_name(design), 'recovery names another container')
    require(record['container-presence'] == 'absent', 'container retirement is not attested')
    require(record['supervisor-lock'] == 'free', 'supervisor lock retirement is not attested')
    require(record['output-tree'] in TREES, 'unknown output-tree state')
    require(record['host-admission'] in TREES and record['host-launch'] in TREES,
            'unknown retained host artifact state')
    require(record['terminal-rc'] == TERMINAL_RC, 'recovery terminal status is not the failure code')
    exited = record['runner-exit']
    require(exited == 'absent' or (EXIT.fullmatch(str(exited)) is not None and int(exited) <= 255),
            'runner exit field is malformed')
    if record['output-tree'] == 'absent-at-recovery':
        require(exited == 'absent', 'missing output tree cannot carry a runner exit')
    require(text == render(record), 'recovery attestation is not canonical')
    return record


def main(argv):
    if argv[:1] == ['check']:
        if len(argv) != 3:
            raise SystemExit('usage: recovery.py check DESIGN RECOVERY.json')
        text = Path(argv[2]).read_text()
        parse(text, argv[1])
        return 0
    if argv[:1] != ['write'] or len(argv) not in (4, 6):
        raise SystemExit('usage: recovery.py write DESIGN OUTPUT-TREE RUNNER-EXIT '
                         '[HOST-ADMISSION HOST-LAUNCH] | recovery.py check DESIGN FILE')
    design = argv[1]
    if argv[0] == 'write':
        if len(argv) != 6:
            raise SystemExit('usage: recovery.py write DESIGN OUTPUT-TREE RUNNER-EXIT '
                             'HOST-ADMISSION HOST-LAUNCH')
        record = attestation(design, argv[2], None if argv[3] == 'absent' else argv[3],
                             argv[4], argv[5])
        sys.stdout.write(render(record))
        return 0
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
