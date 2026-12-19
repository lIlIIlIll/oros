#!/usr/bin/env python3
"""Verify the offline source/behavior inventory against a pinned Wirestack checkout."""

import argparse
import ast
from collections import Counter
import csv
import hashlib
import json
from functools import cache
import re
from pathlib import Path

from supplemental.wirestack_receipts import (
    EVIDENCE, H2_REPLAYS, NATIVE_H2_STATUS, NETWORK_RECEIPTS, NETWORK_SCENARIOS,
    PEER_CANDIDATES, PEER_COMPANIONS, PEER_LOG, PEER_OUTPUT, WIRE_EXTERNAL, WORK_PACKAGES,
)

ROOT = Path(__file__).resolve().parent
CATALOG = ROOT / 'docs/oros/wirestack-sources.tsv'
GATES = ROOT / 'docs/oros/wirestack-gates.tsv'
ASSERTIONS = ROOT / 'docs/oros/wirestack-assertions.tsv'
INPUTS = ('src', 'native', 'third_party', 'examples', 'fuzz')
CASE = re.compile(r'^\s*@TestCase\b\s*(?:public\s+)?func\s+(\w+)', re.MULTILINE)
TARGET_CASE = re.compile(r'^\s*@Test(?:Case)?\b\s*(?:public\s+)?func\s+(\w+)', re.MULTILINE)
# Bind the list to the pin independently of the destination/capability assignments.
# Each entry is the relative path, NUL, binary SHA-256, in path order.
PIN = 'd496a242fec98cc3271f8f71b5a79a3aba60feea'
PINNED_INVENTORY = 'e3963faf87affa9d695a667c9f83c0923801597be874c2a72c278db09fe4fdc7'
PINNED_GATES = '5672b38d8d917984f8ed7bcbacb23a2725723afd66faded75cf92f513a8a07fe'
PINNED_D039_REVIEW = 'd8ec84a0b050765e6d84ab327d1aa9d97e52eee4ecae9c4982a4ed9cd38c9f33'
PINNED_D040_REVIEW = 'e9688c77359d6b32b85c1fd159762e6c9255a80594b5614eaa0f4967ba074459'
PINNED_D039_DELIVERY = 'eba0823474695e08ea7b7f3896caeae9ed2ff9a0a717d8e115e3037fe9a3d3c6'
PINNED_D040_DELIVERY = 'c497e06954aee542446bbd1b2cf4fb03209aba5a16178647b24e9773da59a151'
PINNED_D041_REVIEW = 'a36d102378e15694333b76c5857fea167f586c31e8231806ab9ed1042a97f5c6'
PINNED_D041_DELIVERY = '1a99c1c22541bcc782668ebc536eb68cb35de5b500a5a226b5717a68b60190e0'
PINNED_LINUX_PARITY = 'e4450bb67ca94121e9a2e7890bf8c0ebe154624255e5feadf927ebbdc4773ae4'
PINNED_FLOW_REVIEW = '47ce4b40fa7d27b126bd4f63556bb2edf5415677994b12e0e0392993a2a11a16'
PINNED_FLOW_DELIVERY = '7376d6656e054bc33341b96444e275d21b17ee4a173c7e6561697218a3166603'
PINNED_ADMISSION_REVIEW = '1ac52773432b85ac215802a1d0f8d0afb214f4dbf6a919d1fb58a64367078088'
PINNED_ADMISSION_DELIVERY = 'd0459b4906a07a3a38657d9b98407fe62c02a9cc4726426e21e19ebdffacda06'
PINNED_RESOURCE_REVIEW = '7ee93a7d4a07928a2663f30bceeecba7c2b7fc5026b8c799045dd63f113bfafd'
PINNED_RESOURCE_DELIVERY = '1b4e69d9aac4548266a9982a856c7372bcd40ed4e1dfc1a11f0aede1c2074b73'
PINNED_OBSERVABLE_REVIEW = '5f18fa3cafbc66c094454bc2b6058755eb1d038f6b8e52994d3b32a2c3e7ddac'
PINNED_OBSERVABLE_DELIVERY = 'ca9eb42083b7d7483421ecbb1fe5024754adb0bcf7e693f826fa5aa6bd1de578'
PINNED_WIRE_REVIEW = '39c3627a3ef5ac5efa7fbf6c778f251533ade09b719370d57adfe252f3b3dc32'
PINNED_WIRE_DELIVERY = '636c760a999a0bc932ca4fd5b3df8b6064c2d1104e0615feaaaf196a7c870dde'
PINNED_RECEIVE_REVIEW = 'd8cb39747b288f6948b69f918c387f238dddfc4d59d0f43f3e656c17598f8101'
PINNED_RECEIVE_DELIVERY = 'd03d39b880b0dec692dd57514c1f09a3beefd0942a717646b13300165a63973a'

# Compare only conventionally indented, multiline, argument-free test bodies.
# No identifier substitutions, comment/whitespace normalization or inference
# about referenced helpers. Ambiguous declarations never receive this status.
METHOD = re.compile(r'^(?P<indent>[ \t]*)@Test(?:Case)?[ \t]*\n(?P=indent)'
                    r'(?:public )?func (?P<name>\w+)\(\): Unit (?P<body>\{\n.*?)'
                    r'^(?P=indent)\}$', re.MULTILINE | re.DOTALL)


@cache
def method_bodies(path):
    result = {}
    for match in METHOD.finditer(path.read_bytes().decode('utf-8')):
        name = match['name']
        result[name] = None if name in result else match['body']
    return result

def upstream_cases(text):
    """Qualify colliding names with the declaring suite in the pinned corpus."""
    matches = list(CASE.finditer(text))
    counts = Counter(match[1] for match in matches)
    names = []
    for match in matches:
        name = match[1]
        if counts[name] > 1:
            suites = re.findall(r'^(?:public\s+|private\s+)?class\s+(\w+)\b', text[:match.start()], re.MULTILINE)
            if not suites:
                raise ValueError(f'no suite for ambiguous test case {name}')
            name = f'{suites[-1]}::{name}'
        names.append(name)
    if len(names) != len(set(names)):
        raise ValueError('ambiguous suite-qualified upstream test')
    return names



@cache
def verify_network_target(target, receipt):
    match = re.fullmatch(r'consumer/src/(\w+\.cj)#(\w+)@([a-z-]+)', target)
    if not match:
        raise ValueError(f'invalid network assertion: {target}')
    name, symbol, scenario = match.groups()
    selected = NETWORK_SCENARIOS.get((receipt, scenario))
    socket_batch = (receipt in ('D011-flow-network', 'D048-network') and
                    scenario == 'net-stream-parity' and name == 'net_socket_parity.cj')
    hosts = (receipt in ('D011-wire-network', 'D048-network') and
             scenario == 'stream-wire-parity' and name == 'stream_hosts_parity.cj')
    if selected is None or (name != selected[0] and not (socket_batch or hosts)):
        raise ValueError(f'invalid network scenario: {receipt} {target}')
    log, dispatcher = selected[1:]
    path = f'consumer/src/{name}'
    inputs = {path, dispatcher, 'consumer/src/main.cj'}
    if receipt == 'D048-network' and scenario.startswith('net-'):
        inputs.add('consumer/src/net_scenarios.cj')
    if scenario == 'resolver-result-status':
        inputs.update(('consumer/native/resolver_status_fixture.c', 'linux/native/ol_resolver.c',
                       'linux/native/ol_resolver.h', 'linux/src/net/resolver/system_resolver.cj', 'matrix.py'))
        inputs.update(('consumer/native/resolver_probe.c', 'daily_scenarios.tsv'))
    digests = receipt_hashes(receipt)
    if scenario == 'net-udp-groups' and log == 'udp-groups.txt':
        namespace = ROOT / 'evidence' / EVIDENCE[receipt][0] / 'namespace-inputs.sha256'
        digests = {**digests, dispatcher: manifest_hashes(namespace).get(dispatcher)}
    for item in inputs:
        if file_digest(ROOT / item) != digests.get(item):
            raise ValueError(f'{receipt}: network scenario source differs for {item}')
    if not re.search(rf'^(?:private )?func {symbol}\(', (ROOT / path).read_text(), re.MULTILINE):
        raise ValueError(f'{receipt}: missing network assertion {target}')
    directory = ROOT / 'evidence' / EVIDENCE[receipt][0]
    verify_network_run(directory, dispatcher, log, scenario, digests)
    lines = (directory / log).read_text().splitlines()
    if lines.count(f'PASS {scenario}') != 1:
        raise ValueError(f'{receipt}: missing or ambiguous successful network scenario {scenario}')
    if receipt in ('D011-flow-network', 'D048-network'):
        verify_flow_events(scenario, lines)
    if receipt == 'D011-observable-network' or (receipt == 'D048-network' and symbol in (
            'parityBind', 'parityAcceptStops', 'parityCloseAccept')):
        events = {
            'parityBind': '[parity] backlog=bounded bind=Cancelled,TimedOut,EADDRINUSE connect=Cancelled(0) recovered=u',
            'parityAcceptStops': '[parity] accept=Cancelled(0),TimedOut(0) recovered=r',
            'parityCloseAccept': '[parity] accept-close=Closed(0) next=Closed(0)',
        }
        if symbol not in events or lines.count(events[symbol]) != 1:
            raise ValueError(f'{receipt}: missing or repeated listener event for {symbol}')
    if receipt != 'D011-network-mp' and scenario == 'net-loopback':
        for event in ('tcp options accepted noDelay=0/1 keepAlive=1/0 payload=o',
                      'tcp listener-query live-accept=Busy(0) recovered=1',
                      'udp refusals invalid-buffer=refused oversize=MessageTooLarge(0) max=65507 after=after'):
            if lines.count('[net] ' + event) != 1:
                raise ValueError(f'{receipt}: missing or repeated network event: {event}')
    if scenario == 'resolver-result-status' and receipt in (
            'D041-network', 'D011-flow-network', 'D011-wire-network', 'D048-network'):
        if lines.count('[resolver-detail] distinct-owners localhost=idle shutdown=frozen') != 1:
            raise ValueError('D-041: missing or ambiguous system resolver observation')
    if symbol == 'verifyTcpDualStack' and lines.count('[net] tcp dual-stack v6-only=parallel-v4-bind dual=v4:G,v6:H') != 1:
        raise ValueError(f'{receipt}: missing or ambiguous dual-stack transfer')


def verify_flow_events(scenario, lines):
    events = {
        'net-stream-parity': (
            '[parity] overlap=submitted:2 distinct=2 delivery=a,b',
            '[parity] udp=clamped effective=8192,8192 ttl=255,0 ipv6-hops=255 prefix=1 stopped=no-effect',
            '[parity] record=16384 first=partial echo=exact subrange=1..4 guards=both',
            '[parity] observed=one-winner route=correlated payload=11,22 fin=1 endpoints=stable',
        ),
        'net-sse-deadline': (
            '[sse] get=1 parent=100ms retry=1000ms reconnects=0 requests=0 buffers=0 alarms=0',
            '[sse] post=1 event=x chunk=UnexpectedEof(0) reconnects=0 requests=0 buffers=0',
        ),
    }
    for event in events.get(scenario, ()):
        if lines.count(event) != 1:
            raise ValueError(f'{scenario}: missing or repeated event: {event}')


def file_digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_network_run(directory, dispatcher, log, scenario, digests):
    if scenario == 'net-udp-groups':
        daily = manifest_hashes(directory / 'daily-pass.sha256')
        namespace = (manifest_hashes(directory / 'namespace-inputs.sha256') if log == 'udp-groups.txt'
                     else receipt_hashes('D011-udp-namespace-mp'))
        executable = 'target/release/bin/main'
        if namespace.get(dispatcher) != digests[dispatcher] or not namespace.get(executable) or (
            namespace[executable] != daily.get(executable)
        ):
            raise ValueError('UDP namespace run is not bound to the Daily consumer and reviewed script')
    else:
        verify_daily_network_events(directory, log, scenario)


def verify_daily_network_events(directory, log, scenario):
    daily = manifest_hashes(directory / 'daily-pass.sha256')
    events = manifest_hashes(directory / 'events.sha256')
    sealed = ('sources.sha256', 'events.sha256')
    witnesses = (log,)
    if scenario == 'resolver-result-status':
        sealed += ('matrix.tsv',)
        witnesses += ('resolver-kernel.log', 'resolver-late-temporary.log', 'resolver-late-candidates.log')
    for path in sealed:
        if file_digest(directory / path) != daily.get(path):
            raise ValueError(f'Daily network receipt differs for {path}')
    for event in witnesses:
        if file_digest(directory / event) != events.get(event):
            raise ValueError(f'Daily network event log differs for {event}')


@cache
def passing_peer_cases(receipt):
    directory, _ = EVIDENCE[receipt]
    lines = (ROOT / 'evidence' / directory / PEER_LOG[receipt]).read_text().splitlines()
    return [line for line in lines if line.startswith('PASS ')]


@cache
def verify_peer_target(target, receipt):
    match = re.fullmatch(r'(consumer/\w+_interop\.py)#(\w+)@([\w-]+)', target)
    if not match:
        raise ValueError(f'invalid peer assertion: {target}')
    name, symbol, variant = match.groups()
    data = (ROOT / name).read_bytes()
    digests = receipt_hashes(receipt)
    if hashlib.sha256(data).hexdigest() != digests.get(name):
        raise ValueError(f'{receipt}: peer assertion source differs for {target}')
    for item in PEER_COMPANIONS.get(receipt, ()):
        if file_digest(ROOT / item) != digests.get(item):
            raise ValueError(f'{receipt}: peer companion source differs for {item}')
    if not any(isinstance(node, ast.FunctionDef) and node.name == symbol for node in ast.parse(data).body):
        raise ValueError(f'missing peer assertion: {target}')
    lines = passing_peer_cases(receipt)
    expected = PEER_OUTPUT.get((receipt, target))
    if receipt in ('D036-replay-https', 'D037-https') and symbol == 'pin_profiles' and variant != 'hello':
        if expected is None:
            raise ValueError(f'unknown pin profile: {target}')
        for host, root, outcome in (('peer', 'leaf', 'exact-body'), ('other', 'leaf', 'reject'),
                                    ('peer', 'other', 'reject'), ('peer', 'unanchored', 'reject')):
            event = (f'PASS HTTPS {variant} origin={host}.example.test root=pin:{root} extra=none '
                     f'offer=http/1.1 alpn=http/1.1 outcome={outcome}')
            if lines.count(event) != 1:
                raise ValueError(f'{receipt}: missing or repeated pin exchange: {event}')
    if expected is not None:
        matches = lines.count(expected)
    else:
        prefix = f'PASS {symbol} {variant}'.replace('_', ' ')
        matches = sum(line.partition(':')[0].replace('_', ' ') == prefix for line in lines if ':' in line)
    if matches != 1:
        raise ValueError(f'{receipt}: expected one successful peer exchange group for {target}')


FILE_RECEIPTS = {'D036-files', 'D036-replay-files', 'D037-files', 'D041-files', 'D011-flow-files'}
FILE_CASES = {
    'confinedDownloadRejectsTraversalAndSymlinkWhileOpenBodyOutlivesHandler': (
        'interop/websocket/src/file_e2e_cases.cj#verifyDownloadAfterRootClosed',
        'PASS file-root-close download retains real TCP body after root retirement'),
    'uploadPublishesOneCompleteBinaryFileAndNeverPublishesRejectedMultipart': (
        'interop/websocket/src/file_e2e_cases.cj#verifyMultipartRejections',
        'PASS file-multipart binary=exact multiple=400 unsafe-name=400 limit=413 staged=0'),
    'uploadCommitChecksContextAfterDurabilityBeforePublication': (
        'consumer/qualification/http_files_upload_lifecycle_test.cj#stagedUploadChecksStopAfterDurabilityBeforePublication',
        'PASS optional upload checks cancellation and deadline after real durability'),
}


def verify_file_target(row):
    case = FILE_CASES.get(row['upstream_case'])
    if (not case or row['upstream_test'] != 'src/http/file_handler_test.cj' or
            row['target_assertions'] != case[0] or row['status'] != 'targeted'):
        raise ValueError(f'invalid file-service mapping: {row["upstream_case"]}')
    path, symbol = case[0].split('#')
    receipt = row['evidence']
    if receipt == 'D041-files':
        # Preserve the original and merged verdicts, then check the current runner.
        verify_file_events(receipt, case)
        verify_file_events('D011-flow-files', case)
        receipt = 'D011-wire-files'
    digests = receipt_hashes(receipt)
    for name in (path, 'core/src/http/file_service.cj', 'core/src/http/multipart.cj',
                 'interop/websocket/src/main.cj', 'validate_wirestack_protocols.sh',
                 'linux/src/rooted_upload.cj', 'linux/oros_linux_http_files/src/http_files.cj',
                 'linux/oros_linux_http_files/native/oros_http_files.c',
                 'linux/oros_linux_http_files/validate_upload_lifecycle.sh',
                 'consumer/qualification/http_files_upload_qualification.cj',
                 'consumer/native/http_files_upload_lifecycle.c'):
        if file_digest(ROOT / name) != digests.get(name):
            raise ValueError(f'file service: tested source differs for {name}')
    if not re.search(rf'^func {symbol}\(', (ROOT / path).read_text(), re.MULTILINE):
        raise ValueError(f'missing file-service assertion: {case[0]}')
    if receipt in ('D037-files', 'D011-flow-files', 'D011-wire-files'):
        for source in ('interop/websocket/src/file_replay.cj', 'core/src/http/file_body.cj',
                       'core/src/http/secure/server_worker.cj'):
            if file_digest(ROOT / source) != digests.get(source):
                raise ValueError(f'file replay: input differs for {source}')
    verify_file_events(receipt, case)


def verify_file_events(receipt, case):
    directory = ROOT / 'evidence' / EVIDENCE[receipt][0]
    path, symbol = case[0].split('#')
    http = (directory / 'files-http.txt').read_text().splitlines()
    guarded = (directory / 'files-guarded.txt').read_text().splitlines()
    summary = ('[files-http] get=exact framing=single traversal=refused directory=refused '
               'post=201 conflict=409 bytes=kept')
    if path.startswith('consumer/'):
        passed = re.compile(rf'\s*\[ PASSED \] CASE: {re.escape(symbol)} \(\d+ ns\)')
        if sum(bool(passed.fullmatch(line)) for line in guarded) != 1:
            raise ValueError(f'missing successful lifecycle case: {symbol}')
    if receipt in ('D037-files', 'D041-files', 'D011-flow-files', 'D011-wire-files'):
        if http.count('PASS file-replay passes=2 handler-error=500 connection=close active=0') != 1:
            raise ValueError('missing or repeated file replay exchange')
    if (http.count('PASS files-http') != 1 or http.count(summary) != 1 or
            (guarded if path.startswith('consumer/') else http).count(case[1]) != 1):
        raise ValueError(f'missing or ambiguous file-service evidence for {symbol}')


@cache
def receipt_hashes(group):
    directory, manifest = EVIDENCE[group]
    return manifest_hashes(ROOT / 'evidence' / directory / manifest)


@cache
def manifest_hashes(path):
    hashes = {}
    for line in path.read_text().splitlines():
        row = re.fullmatch(r'([0-9a-f]{64})  (.+)', line)
        if row is None or row[2] in hashes:
            raise ValueError(f'{path.parent.name}/{path.name}: malformed or repeated evidence hash entry')
        hashes[row[2]] = row[1]
    return hashes


def verify(source, catalog, pinned_inventory):
    expected = sorted(path.relative_to(source).as_posix() for folder in INPUTS
                      for path in (source / folder).rglob('*') if path.is_file())
    with catalog.open(encoding='utf-8', newline='') as stream:
        rows = csv.DictReader(stream, delimiter='\t')
        if rows.fieldnames != ['capability', 'upstream_path', 'upstream_sha256', 'upstream_test_cases']:
            raise ValueError('unrecognized source inventory header')
        rows = list(rows)
    if [row['upstream_path'] for row in rows] != expected:
        raise ValueError('source inventory differs: missing, reordered, repeated or extra files')
    fingerprint = hashlib.sha256()
    cases = 0
    for row, name in zip(rows, expected):
        path = source / name
        if path.is_symlink() or not re.fullmatch('[A-Z][A-Z0-9]+', row['capability']):
            raise ValueError(f'{name}: not a regular catalog entry')
        data = path.read_bytes()
        digest = hashlib.sha256(data).digest()
        if digest.hex() != row['upstream_sha256']:
            raise ValueError(f'{name}: source bytes differ')
        fingerprint.update(name.encode() + b'\0' + digest)
        methods = upstream_cases(data.decode()) if name.endswith('_test.cj') else []
        if row['upstream_test_cases'] != (';'.join(methods) or '-'):
            raise ValueError(f'{name}: regression method inventory differs')
        cases += len(methods)
    if fingerprint.hexdigest() != pinned_inventory:
        raise ValueError(f'wrong inventory for Wirestack {PIN}')
    return len(rows), cases


@cache
def verify_h2_peer_events(receipt):
    directory = ROOT / 'evidence' / EVIDENCE[receipt][0]
    log = 'h2-client-tls.txt' if receipt == 'D011-flow-mtls' or receipt.startswith(('D046-', 'D047-')) else 'peers.txt'
    lines = (directory / log).read_text().splitlines()
    expected = {
        'D028-h2-owners-sg': {
            'TLS owners while old body held=2': 2,
            'TLS owners after old body and wire retired=1': 2,
            'TLS owners after trust rejection=1 physical=0': 1,
            'TLS owners after whole pool retired=0': 3,
        },
        'D028-h2-factory-si': {
            'ORIGINAL accepted before factory': 2,
            'ORIGINAL graceful tls=TLSv1.2 alpn=h2 body=none terminal=close-notify': 1,
            'ORIGINAL revoked raw-eof tls_bytes=0': 1,
            'PEER PASS mode=graceful accepts=2 rejected_http_bytes=0': 1,
            'PEER PASS mode=security accepts=2 rejected_http_bytes=0': 1,
        },
        'D028-h2-rapid-sk': {
            'PASS h2-client-rapid tls=2..101 dns=2 preflights=101+1 closed-copy-count=102 online=0': 1,
        },
        'D028-h2-mtls-so': {
            'OLD authenticated leaf=exact resumed=false streams=1,3 prefix=4096': 1,
            'OLD terminal=abrupt': 1,
            'ANONYMOUS missing-client-certificate authenticated=false http=0': 1,
            'RESTORED authenticated leaf=exact resumed=false bytes=4': 1,
            'RESTORED terminal=abrupt': 1,
            'PEER PASS h2-mtls accepts=3': 1,
        },
    }[H2_REPLAYS.get(receipt, receipt)]
    if any(lines.count(marker) != count for marker, count in expected.items()):
        raise ValueError(f'{receipt}: missing or ambiguous native H2 peer witness')


def native_h2_dependencies(receipt):
    group = H2_REPLAYS.get(receipt, receipt)
    sources = ('consumer/h2_client_publication_interop.py',
               'consumer/h2_client_security_interop.py', 'consumer/tls_native_interop.py')
    if group == 'D028-h2-factory-si':
        sources += ('consumer/h2_client_factory_interop.py',)
    if group == 'D028-h2-rapid-sk':
        sources += ('consumer/h2_client_rotation_material.py', 'core/src/http/client_resolver_epochs.cj',
                    'core/src/tls/context.cj', 'tls/src/provider.cj')
    if group == 'D028-h2-mtls-so':
        sources += ('consumer/h2_client_mtls_rotation_interop.py', 'core/src/http/http2_reader.cj',
                    'core/src/http/http2_connection.cj', 'core/src/http/http2_connection_test.cj',
                    'core/src/tls/engine.cj', 'tls/src/provider.cj')
    if group != 'D028-h2-native-rn':
        sources += ('core/src/http/http2_client.cj',)
    if NATIVE_H2_STATUS[receipt] == 'targeted':
        sources += ('core/src/http/client_security_epochs.cj', 'core/src/http/client_security_pins.cj',
                    'core/src/http/secure/route_profile.cj')
        verify_h2_peer_events(receipt)
    return sources


@cache
def verify_provider_cases():
    prior = ROOT / 'evidence' / EVIDENCE['D037-provider'][0]
    if (file_digest(prior / 'inputs.sha256') != 'ae3e9d10fa11f759d73b3a388ba0b8345ba18be851eafffc960f5945d2d2db61'
            or file_digest(prior / 'provider-cases.txt') != '1724cff1bb3b47c0a7ca4318072a3db936947e941b2dac0d733cd61c6e4c4f99'):
        raise ValueError('D037-provider: changed historical provider evidence')
    receipt = 'D011-wire-provider'
    directory = ROOT / 'evidence' / EVIDENCE[receipt][0]
    inputs = receipt_hashes(receipt)
    test = 'examples/https_loopback/src/tls_provider_test.cj'
    for path in (test, 'examples/https_loopback/cjpm.toml', 'examples/https_loopback/src/main.cj',
                 'consumer/tls_provider_material.py', 'validate_wirestack_protocols.sh',
                 'tls/src/provider.cj', 'tls/native/aws_lc/oros_tls_provider.c',
                 'tls/native/aws_lc/oros_tls_provider.h', 'core/src/tls/context.cj'):
        if file_digest(ROOT / path) != inputs.get(path):
            raise ValueError(f'{receipt}: provider input differs for {path}')
    cases = TARGET_CASE.findall((ROOT / test).read_text())
    passed = (directory / 'provider-cases.txt').read_text().splitlines()
    if not cases or len(set(cases)) != len(cases) or sorted(cases) != sorted(passed):
        raise ValueError(f'{receipt}: missing, duplicate or unexpected provider case')
    if not set((prior / 'provider-cases.txt').read_text().splitlines()) <= set(passed):
        raise ValueError('native replay is missing prior provider cases')
    results = manifest_hashes(directory / 'protocol-results.sha256')
    log = directory / 'h2-tls-opening.txt'
    if file_digest(log) != results.get(log.name) or 'provider-tests.log' not in results:
        raise ValueError('native provider or ALPN retry evidence missing')
    lines = log.read_text().splitlines()
    for version in ('TLSv1_2', 'TLSv1_3'):
        if lines.count(f'PASS exercise_tls_opening {version}-alpn-direct: exact dial and TLS/CONNECT witnesses') != 1:
            raise ValueError(f'{version}: missing or repeated ALPN retry decision')
    return set(passed)


def verify_reviewed_mappings(rows):
    """Preserve historical verdicts and require current inputs for the latest replay."""
    for version, review, delivery in (
        ('d039', PINNED_D039_REVIEW, PINNED_D039_DELIVERY),
        ('d040', PINNED_D040_REVIEW, PINNED_D040_DELIVERY),
    ):
        prior = ROOT / 'evidence' / f'wirestack-{version}-daily'
        verify_review_manifest(prior, review)
        verify_review_manifest(prior, delivery, 'delivery.sha256')
        verify_daily_network_events(prior, 'net-loopback.log', 'net-loopback')
        verify_daily_network_events(prior, 'resolver-result-status.log', 'resolver-result-status')
    directory = ROOT / 'evidence' / EVIDENCE['D041-core'][0]
    verify_review_manifest(directory, PINNED_D041_REVIEW)
    verify_review_manifest(directory, PINNED_D041_DELIVERY, 'delivery.sha256')
    parity = ROOT / 'evidence' / EVIDENCE['D011-parity'][0]
    verify_review_manifest(parity, PINNED_LINUX_PARITY)
    verify_daily_network_events(directory, 'net-loopback.log', 'net-loopback')
    verify_daily_network_events(directory, 'resolver-result-status.log', 'resolver-result-status')
    if not receipt_hashes('D041-core').items() <= receipt_hashes('D011-parity').items():
        raise ValueError('changed Linux parity baseline')
    flow = ROOT / 'evidence' / EVIDENCE['D011-flow-core'][0]
    verify_review_manifest(flow, PINNED_FLOW_REVIEW)
    verify_review_manifest(flow, PINNED_FLOW_DELIVERY, 'delivery.sha256')
    admission = ROOT / 'evidence' / EVIDENCE['D046-core'][0]
    verify_review_manifest(admission, PINNED_ADMISSION_REVIEW)
    verify_review_manifest(admission, PINNED_ADMISSION_DELIVERY, 'delivery.sha256')
    resources = ROOT / 'evidence' / EVIDENCE['D047-core'][0]
    verify_review_manifest(resources, PINNED_RESOURCE_REVIEW)
    verify_review_manifest(resources, PINNED_RESOURCE_DELIVERY, 'delivery.sha256')
    observable = ROOT / 'evidence' / EVIDENCE['D011-observable-core'][0]
    verify_review_manifest(observable, PINNED_OBSERVABLE_REVIEW)
    verify_review_manifest(observable, PINNED_OBSERVABLE_DELIVERY, 'delivery.sha256')
    wire = ROOT / 'evidence' / EVIDENCE['D011-wire-core'][0]
    verify_review_manifest(wire, PINNED_WIRE_REVIEW)
    verify_review_manifest(wire, PINNED_WIRE_DELIVERY, 'delivery.sha256')
    receive = ROOT / 'evidence' / EVIDENCE['D048-network'][0]
    verify_review_manifest(receive, PINNED_RECEIVE_REVIEW)
    verify_review_manifest(receive, PINNED_RECEIVE_DELIVERY, 'delivery.sha256')
    verify_mapping_batches(rows, (directory, parity, flow, admission, resources, observable, wire, receive))
    verify_flow_inputs(flow, admission, resources)
    verify_observable_inputs(observable)
    verify_wire_inputs(wire)
    verify_receive_inputs(receive)
    verify_assertion_balance(rows, receive)


def verify_assertion_balance(rows, directory):
    states = ['verbatim-run', 'targeted', 'alternative-verified', 'candidate', 'unmapped']
    owners = {cap: group for group, caps in WORK_PACKAGES.items() for cap in caps}
    counts = {group: Counter() for group in WORK_PACKAGES}
    for row in rows:
        group = owners.get(row['capability'])
        if group is None or row['status'] not in states:
            raise ValueError('unknown capability or assertion state')
        counts[group][row['status']] += 1
    expected = [['package', 'upstream', *states]]
    for group, totals in counts.items():
        expected.append([group, str(sum(totals.values())), *(str(totals[state]) for state in states)])
    with (directory / 'assertion-balance.tsv').open(newline='') as source:
        if list(csv.reader(source, delimiter='\t')) != expected:
            raise ValueError('work package balance differs from assertion map')


def verify_mapping_batches(rows, batches):
    # New verdicts supersede only the same upstream file and method.
    reviewed = {}
    for batch in batches:
        with (batch / 'changes.tsv').open(encoding='utf-8', newline='') as source:
            for item in csv.DictReader(source, delimiter='\t'):
                reviewed[item['upstream_test'], item['upstream_case']] = item
    for row in rows:
        item = reviewed.pop((row['upstream_test'], row['upstream_case']), None)
        if item is None:
            if (row['evidence'].startswith(('D041-', 'D011-parity', 'D011-flow-', 'D046-', 'D047-',
                                            'D011-observable-', 'D011-wire-', 'D048-'))
                    or row['status'] == 'alternative-verified'):
                raise ValueError('unreviewed Wirestack mapping')
            continue
        if any(item[k] != row[k] for k in ('target_assertions', 'status', 'evidence')):
            raise ValueError('changed Wirestack mapping')
        if item['status'] == 'alternative-verified' and (
                item['decision'] not in ('D-003', 'D-007', 'D-011', 'D-025', 'D-037', 'D-039', 'D-041', 'D-046', 'D-048')
                or not item['difference'].strip('- ')
                or item['review'] != 'accepted-alternative'):
            raise ValueError('D-039: alternative requires a contract conflict and independent review')
    if reviewed:
        raise ValueError('missing reviewed mapping')


def verify_flow_inputs(directory, admission, resources):
    daily = receipt_hashes('D011-flow-core')
    peers = receipt_hashes('D011-flow-dns')
    if not (receipt_hashes('D011-parity').keys() <= daily.keys()
            and receipt_hashes('D041-dns').keys() <= peers.keys()):
        raise ValueError('flow replay is missing previous inputs')
    for version, batch in (('D046', admission), ('D047', resources)):
        prior_daily, prior_peers = daily, peers
        daily = receipt_hashes(version + '-core')
        peers = receipt_hashes(version + '-mtls')
        if not (prior_daily.keys() <= daily.keys() and prior_peers.keys() <= peers.keys()):
            raise ValueError(f'{version}: missing previous inputs')
        if not manifest_hashes(batch / 'targeted.sha256').items() <= daily.items():
            raise ValueError(f'{version}: targeted tests differ from Daily')
        current = manifest_hashes(batch / 'protocol-results.sha256')
        if file_digest(batch / 'h2-client-tls.txt') != current.get('h2-client-tls.txt'):
            raise ValueError(f'{version}: TLS log differs from protocol run')
        for path in daily.keys() & peers.keys():
            if daily[path] != peers[path]:
                raise ValueError(f'inconsistent Daily and peer source for {path}')
    pool = resources / 'http1-pool.txt'
    event = 'PASS http1_shared_owners: 2 additional TCP accepts, 3 exact requests, idle eviction, no cross-pool eviction'
    if file_digest(pool) != current.get(pool.name) or pool.read_text().splitlines().count(event) != 1:
        raise ValueError('D047: missing or ambiguous HTTP/1 owner replay')
    results = manifest_hashes(directory / 'protocol-results.sha256')
    for log in ('dns.txt', 'h2-client-tls.txt', 'files-http.txt', 'files-guarded.txt', 'files-native.txt'):
        if file_digest(directory / log) != results.get(log):
            raise ValueError(f'flow replay: peer log differs for {log}')


def verify_observable_inputs(directory):
    daily = receipt_hashes('D011-observable-core')
    peers = receipt_hashes('D011-observable-dial')
    if not (receipt_hashes('D047-core').keys() <= daily.keys()
            and receipt_hashes('D047-mtls').keys() <= peers.keys()):
        raise ValueError('observable replay missing previous inputs')
    if not manifest_hashes(directory / 'targeted.sha256').items() <= daily.items():
        raise ValueError('observable tests differ from Daily')
    results = manifest_hashes(directory / 'protocol-results.sha256')
    if file_digest(directory / 'dial-error.txt') != results.get('dial-error.txt'):
        raise ValueError('observable dial log differs from protocol run')
    for path in daily.keys() & peers.keys():
        if daily[path] != peers[path]:
            raise ValueError(f'inconsistent Daily and peer source for {path}')


def verify_wire_inputs(directory):
    daily = receipt_hashes('D011-wire-core')
    peers = receipt_hashes('D011-wire-provider')
    if not (receipt_hashes('D011-observable-core').keys() <= daily.keys()
            and receipt_hashes('D011-observable-dial').keys() <= peers.keys()):
        raise ValueError('wire replay missing prior inputs')
    if not manifest_hashes(directory / 'targeted.sha256').items() <= daily.items():
        raise ValueError('wire replay targeted inputs differ from Daily')
    for path in daily.keys() & peers.keys():
        if daily[path] != peers[path]:
            raise ValueError(f'inconsistent Daily and peer source for {path}')
    results = manifest_hashes(directory / 'protocol-results.sha256')
    for name in ('files-http.txt', 'files-guarded.txt', 'files-native.txt'):
        if file_digest(directory / name) != results.get(name):
            raise ValueError(f'wire replay: changed file-service log {name}')
    verify_wire_events(directory)


def verify_receive_inputs(directory):
    daily = receipt_hashes('D048-network')
    peers = manifest_hashes(directory / 'protocol-inputs.sha256')
    if not (receipt_hashes('D011-wire-core').keys() <= daily.keys()
            and receipt_hashes('D011-wire-provider').keys() <= peers.keys()):
        raise ValueError('read shutdown: missing previous inputs')
    if not all(daily[path] == peers[path] for path in daily.keys() & peers.keys()):
        raise ValueError('read shutdown: Daily and protocol inputs disagree')
    for path, digest in (daily | peers).items():
        if file_digest(ROOT / path) != digest:
            raise ValueError(f'read shutdown: tested source differs for {path}')
    verify_wire_events(directory, 'D048-network')
    with (directory / 'matrix.tsv').open(newline='') as source:
        rows = list(csv.DictReader(source, delimiter='\t'))
    for log in ('net-read-shutdown.log', 'stream-lane.log'):
        require_matrix_witness(rows, 'NET-TCP', log)
        verify_daily_network_events(directory, log, log.removesuffix('.log'))
    native = (directory / 'stream-lane.log').read_text().splitlines()
    if (native.count('PROBE PASS') != 1 or
            native.count('ok   zero-progress cancellation preserves the independent shutdown outcome') != 3 or
            native.count('ok   interrupted shutdown retained as secondary cause') != 1):
        raise ValueError('read shutdown: missing or repeated stop race')


def verify_wire_events(directory, receipt='D011-wire-core'):
    # The full compiler log includes private paths. Bind the reviewed, projected
    # diagnostics to the original log digest and to the exact passing matrix row.
    sealed = manifest_hashes(directory / 'daily-pass.sha256')
    events = manifest_hashes(directory / 'events.sha256')
    for name in ('matrix.tsv', 'scenarios.tsv', 'events.sha256', 'sources.sha256'):
        if file_digest(directory / name) != sealed.get(name):
            raise ValueError(f'wire replay: unbound {name}')
    with (directory / 'matrix.tsv').open(newline='') as source:
        rows = list(csv.DictReader(source, delimiter='\t'))
    with (directory / 'witnesses.tsv').open(newline='') as source:
        witnesses = list(csv.DictReader(source, delimiter='\t'))
    expected = []
    for target, (matrix, name, lines) in WIRE_EXTERNAL.items():
        path = target.partition('#')[0]
        if path not in receipt_hashes(receipt) or name not in events:
            raise ValueError(f'wire replay: missing input or original log for {target}')
        expected.extend(dict(matrix=matrix, log=name, sha256=events[name], event=line) for line in lines)
        require_matrix_witness(rows, matrix, name)
    if witnesses != expected:
        raise ValueError('wire replay: missing, changed or repeated external witness')
    for matrix in ('SR-COPY', 'NET-TCP'):
        require_matrix_witness(rows, matrix, 'stream-wire-parity.log')
    for name in ('stream-wire-parity.log', 'net-stream-parity.log', 'net-loopback.log'):
        if file_digest(directory / name) != events.get(name):
            raise ValueError(f'wire replay: changed event log {name}')


def require_matrix_witness(rows, matrix, log):
    matches = [item for item in rows if item['id'] == matrix]
    if len(matches) != 1 or matches[0]['status'] != 'pass' or log not in matches[0]['runtime_logs'].split(','):
        raise ValueError(f'wire replay: missing passing {matrix} row for {log}')


def verify_review_manifest(directory, expected, name='review.sha256'):
    manifest = directory / name
    if file_digest(manifest) != expected:
        raise ValueError(f'{directory.name}: {name} differs from the reviewed snapshot')
    for path, digest in manifest_hashes(manifest).items():
        if file_digest(directory / path) != digest:
            raise ValueError(f'{directory.name}: changed review input {path}')


def verify_assertions(upstream):
    with CATALOG.open(encoding='utf-8', newline='') as source:
        cases = [(row['upstream_path'], method, row['capability'])
                 for row in csv.DictReader(source, delimiter='\t')
                 if row['upstream_test_cases'] != '-'
                 for method in row['upstream_test_cases'].split(';')]
    with ASSERTIONS.open(encoding='utf-8', newline='') as stream:
        rows = list(csv.DictReader(stream, delimiter='\t'))
    if cases != [(row['upstream_test'], row['upstream_case'], row['capability']) for row in rows]:
        raise ValueError('assertion map must cover every upstream method in source order')
    verify_reviewed_mappings(rows)
    receipts = assertion_receipts()
    definitions = {}
    for row in rows:
        verify_mapping(row, upstream, definitions, receipts)


def assertion_receipts():
    receipts = {key: set((ROOT / 'evidence' / directory / 'unit-cases.txt')
                         .read_text(encoding='utf-8').splitlines())
                for key, (directory, _) in EVIDENCE.items()
                if key not in PEER_LOG and key not in NETWORK_RECEIPTS and key not in FILE_RECEIPTS}
    receipts['D011-wire-provider'] = verify_provider_cases()
    for receipt in ('D011-flow-mtls', 'D046-mtls', 'D047-mtls'):
        tls_log = ROOT / 'evidence' / EVIDENCE[receipt][0] / 'h2-client-tls.txt'
        passed = re.findall(r'^\s*\[ PASSED \] CASE: (\w+) \(\d+ ns\)$', tls_log.read_text(), re.MULTILINE)
        if len(passed) != 7 or len(set(passed)) != 7:
            raise ValueError(f'{receipt}: expected seven distinct H2 TLS results')
        receipts[receipt] = set(passed)
    for replay in H2_REPLAYS:
        if replay.startswith(('D046-', 'D047-')):
            receipts[replay] = receipts[replay.partition('-')[0] + '-mtls']
    for replay, original in H2_REPLAYS.items():
        if not receipts[original] <= receipts[replay]:
            raise ValueError(f'{replay}: missing native H2 retest')
        receipts[replay] = receipts[original]
    return receipts


def verify_mapping(row, upstream, definitions, receipts):
    state, targets = row['status'], row['target_assertions']
    if (state not in ('unmapped', 'candidate', 'targeted', 'verbatim-run', 'alternative-verified')
            or (state == 'unmapped') != (targets == '-')):
        raise ValueError(f'inconsistent assertion state: {row["upstream_case"]}')
    receipt = row['evidence']
    if (state not in ('unmapped', 'candidate') or receipt != '-') and receipt not in EVIDENCE:
        raise ValueError(f'unknown or absent execution evidence: {row["upstream_case"]}')
    if targets == '-':
        return
    if receipt in FILE_RECEIPTS:
        verify_file_target(row)
        return
    if NATIVE_H2_STATUS.get(receipt) == 'targeted':
        names = [target.partition('#')[2] for target in targets.split(';')]
        if len(names) != len(receipts[receipt]) or set(names) != receipts[receipt]:
            raise ValueError(f'{receipt}: incomplete or duplicated native H2 case mapping')
    for target in targets.split(';'):
        if receipt in NETWORK_RECEIPTS:
            if receipt in ('D011-wire-network', 'D048-network') and target in WIRE_EXTERNAL:
                # verify_wire_events requires the complete set, not just the referenced event.
                continue
            if state != 'targeted' and receipt not in (
                    'D041-network', 'D011-flow-network', 'D011-observable-network', 'D011-wire-network', 'D048-network'):
                raise ValueError(f'{receipt}: network evidence must use targeted status')
            verify_network_target(target, receipt)
            continue
        if receipt in PEER_LOG:
            peer_status = 'candidate' if receipt in PEER_CANDIDATES else 'targeted'
            if receipt == 'D011-observable-dial':
                peer_status = 'alternative-verified'
            if state != peer_status and not (receipt == 'D011-flow-dns' and state == 'alternative-verified'):
                raise ValueError(f'{receipt}: peer evidence must use {peer_status} status')
            verify_peer_target(target, receipt)
            continue
        name, sep, symbol = target.partition('#')
        native_h2 = receipt in NATIVE_H2_STATUS
        if receipt == 'D011-wire-provider':
            cj_test = name == 'examples/https_loopback/src/tls_provider_test.cj' and state in ('targeted', 'alternative-verified')
        elif native_h2:
            cj_test = name in ('examples/tls_alpn_loopback/src/h2_client_publication_peer_test.cj',
                               'examples/tls_alpn_loopback/src/h2_client_security_peer_test.cj',
                               'examples/tls_alpn_loopback/src/h2_client_factory_peer_test.cj',
                               'examples/tls_alpn_loopback/src/h2_client_rapid_rotation_test.cj',
                               'examples/tls_alpn_loopback/src/h2_client_mtls_rotation_test.cj')
        else:
            cj_test = name.startswith(('core/src/', 'consumer/src/')) and name.endswith('_test.cj')
        if not sep or not cj_test or '..' in Path(name).parts:
            raise ValueError(f'invalid target assertion: {target}')
        if native_h2 and state != NATIVE_H2_STATUS[receipt]:
            raise ValueError(f'{receipt}: native H2 evidence must use {NATIVE_H2_STATUS[receipt]} status')
        if name not in definitions:
            definitions[name] = set(TARGET_CASE.findall((ROOT / name).read_text(encoding='utf-8')))
        if symbol not in definitions[name]:
            raise ValueError(f'missing target assertion: {target}')
        qualified = ('D041-core', 'D011-parity', 'D011-flow-core', 'D046-core', 'D047-core',
                     'D011-observable-core', 'D011-wire-core')
        case = target if receipt in qualified else symbol
        if receipt != '-' and case not in receipts[receipt]:
            raise ValueError(f'{receipt}: no passing case for {target}')
        if state == 'verbatim-run':
            original = method_bodies(upstream / row['upstream_test']).get(row['upstream_case'])
            ported = method_bodies(ROOT / name).get(symbol)
            if symbol != row['upstream_case'] or not original or original != ported:
                raise ValueError(f'different upstream method body for {target}')
        if state in ('targeted', 'verbatim-run', 'alternative-verified') or native_h2 or case == target:
            inputs = receipt_hashes(receipt)
            sources = (name,) + native_h2_dependencies(receipt) if native_h2 else (name,)
            for source in sources:
                if hashlib.sha256((ROOT / source).read_bytes()).hexdigest() != inputs.get(source):
                    raise ValueError(f'{receipt}: tested source differs for {source}')


def verify_gates(source):
    lines = ['upstream_contract\tupstream_evidence\tsource_status\tsha256']
    missing = 0
    for contract in sorted((source / 'tools/tasks').glob('*.json')):
        record = json.loads(contract.read_bytes())
        if 'task_id' not in record:  # The directory also contains the JSON schema.
            continue
        for name in record['required_evidence']:
            path = Path(name)
            if path.is_absolute() or '..' in path.parts or path.parts[:2] != ('docs', 'evidence'):
                raise ValueError(f'{contract.stem}: invalid evidence path')
            file = source / path
            if file.is_file():
                status, digest = 'present', hashlib.sha256(file.read_bytes()).hexdigest()
            else:
                status, digest = 'absent', '-'
                missing += 1
            lines.append('\t'.join((contract.stem, name, status, digest)))
    inventory = ('\n'.join(lines) + '\n').encode()
    if inventory != GATES.read_bytes() or hashlib.sha256(inventory).hexdigest() != PINNED_GATES:
        raise ValueError('historical evidence inventory differs from the pin')
    return len(lines) - 1, missing


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='unmodified extracted tree or checkout')
    args = parser.parse_args()
    try:
        files, cases = verify(args.source, CATALOG, PINNED_INVENTORY)
        required, missing = verify_gates(args.source)
        verify_assertions(args.source)
    except (OSError, ValueError) as exc:
        parser.exit(1, f'intake: {exc}\n')
    print(f'PASS Wirestack {PIN}: {files} source inputs, {cases} upstream test cases (inventory only)')
    print(f'Historical gate inputs: {required} paths, {missing} absent (not Oros acceptance)')


if __name__ == '__main__':
    main()
