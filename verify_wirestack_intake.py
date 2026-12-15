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



EVIDENCE = {
    'D011-foundation': ('wirestack-d011-foundation', 'sources.sha256'),
    'D011-integrated-a': ('wirestack-d011-integrated-a', 'sources.sha256'),
    'D011-protocol-peers': ('wirestack-d011-protocol-peers', 'inputs.sha256'),
    'D011-dns-peers': ('wirestack-d011-dns-peers', 'inputs.sha256'),
    'D011-joined-network': ('wirestack-d011-joined-network', 'sources.sha256'),
    'D011-foundation-stop': ('wirestack-d011-foundation-stop', 'sources.sha256'),
    'D011-stream-progress': ('wirestack-d011-stream-progress', 'inputs.sha256'),
    'D011-foundation-ranges': ('wirestack-d011-foundation-ranges', 'inputs.sha256'),
    'D011-data-progress': ('wirestack-d011-data-progress', 'inputs.sha256'),
    'D011-daily-t': ('wirestack-d011-daily-t', 'sources.sha256'),
    'D011-system-trust': ('wirestack-d011-system-trust', 'inputs.sha256'),
    'D011-send-window': ('wirestack-d011-send-window', 'inputs.sha256'),
    'D011-daily-ad': ('wirestack-d011-daily-ad', 'sources.sha256'),
    'D011-daily-ae': ('wirestack-d011-daily-ae', 'sources.sha256'),
    'D011-ticket-peers': ('wirestack-d011-ticket-peers', 'inputs.sha256'),
    'D011-daily-af': ('wirestack-d011-daily-af', 'sources.sha256'),
    'D011-route-peers': ('wirestack-d011-route-peers', 'inputs.sha256'),
    'D011-daily-ag': ('wirestack-d011-daily-ag', 'sources.sha256'),
    'D011-upgrade-peers': ('wirestack-d011-upgrade-peers', 'inputs.sha256'),
    'D011-daily-ai': ('wirestack-d011-daily-ai', 'sources.sha256'),
    'D011-listener-peers': ('wirestack-d011-listener-peers', 'inputs.sha256'),
    'D011-routed-ai': ('wirestack-d011-listener-peers', 'inputs.sha256'),
    'D011-daily-al': ('wirestack-d011-daily-al', 'sources.sha256'),
    'D011-daily-ar': ('wirestack-d011-daily-ar', 'sources.sha256'),
    'D011-daily-as': ('wirestack-d011-daily-as', 'sources.sha256'),
    'D011-route-race-at': ('wirestack-d011-route-race-peers', 'assertions.sha256'),
    'D011-sse-one-shot-tests': ('wirestack-d011-sse-one-shot', 'targeted-inputs.sha256'),
    'D011-sse-one-shot-peer': ('wirestack-d011-sse-one-shot', 'peer-assertions.sha256'),
    'D011-tcp-errors': ('wirestack-d011-tcp-errors', 'targeted-inputs.sha256'),
    'D011-sse-reconnect-tests': ('wirestack-d011-sse-reconnect', 'sources.sha256'),
    'D011-sse-reconnect-peer': ('wirestack-d011-daily-by', 'protocol-inputs.sha256'),
    'D011-selected-br3': ('wirestack-d011-selected-br3', 'sources.sha256'),
    'D011-pipe-consumption': ('wirestack-d011-pipe-consumption', 'sources.sha256'),
    'D019-clock-pipe': ('wirestack-d011-clock-pipe', 'sources.sha256'),
    'D011-sse-writer': ('wirestack-d011-sse-writer', 'sources.sha256'),
    'D011-http1-terminal': ('wirestack-d011-http1-terminal', 'sources.sha256'),
    'D011-http1-default-pool': ('wirestack-d011-http1-default-pool', 'sources.sha256'),
    'D011-http1-pool-retire': ('wirestack-d011-http1-pool-retire', 'sources.sha256'),
    'D011-forward-proxy': ('wirestack-d011-forward-proxy', 'sources.sha256'),
    'D011-forward-websocket-peer': ('wirestack-d011-forward-proxy', 'sources.sha256'),
    'D011-http1-connect': ('wirestack-d011-http1-connect', 'sources.sha256'),
    'D011-http1-connect-peer': ('wirestack-d011-http1-connect', 'sources.sha256'),
    'D011-https-proxy': ('wirestack-d011-https-proxy', 'sources.sha256'),
    'D011-https-proxy-peer': ('wirestack-d011-https-proxy', 'sources.sha256'),
    'D011-https-proxy-daily': ('wirestack-d011-https-proxy', 'daily-sources.sha256'),
    'D011-h2-startup': ('wirestack-d011-h2-start-wss-proxy', 'sources.sha256'),
    'D011-https-proxy-rerun': ('wirestack-d011-h2-start-wss-proxy', 'sources.sha256'),
    'D011-h2-pool-health-gzip': ('wirestack-d011-h2-pool-health-gzip', 'sources.sha256'),
    'D011-h2-tunnel-review': ('wirestack-d011-h2-tunnel-review', 'sources.sha256'),
    'D011-assertions-ii': ('wirestack-d011-assertions-ii', 'sources.sha256'),
    'D011-endpoint-values-in': ('wirestack-d011-endpoint-values-in', 'sources.sha256'),
    'D011-bounded-exporter-jj': ('wirestack-d011-bounded-exporter-jj', 'sources.sha256'),
    'D011-event-values-jl': ('wirestack-d011-event-values-jl', 'sources.sha256'),
    'D011-route-inputs-jr': ('wirestack-d011-route-inputs-jr', 'sources.sha256'),
    'D011-server-protocol-kc': ('wirestack-d011-server-protocol-kc', 'tls-inputs.sha256'),
    'D011-dns-provenance-kr': ('wirestack-d011-dns-provenance-kr', 'kr-core-scoped.sha256'),
    'D011-daily-mf': ('wirestack-d011-daily-mf', 'sources.sha256'),
    'D011-continue-retry-mq': ('wirestack-d011-continue-retry-mq', 'mq-continue-inputs.sha256'),
    'D011-websocket-authority-mt': ('wirestack-d011-websocket-authority-mt', 'mt-websocket-assertions.sha256'),
    'D011-websocket-wire-mt': ('wirestack-d011-websocket-authority-mt', 'mt-websocket-peer-inputs.sha256'),
    'D011-server-rotation-lc': ('wirestack-d011-server-rotation-lc', 'inputs.sha256'),
    'D011-server-publish-lw': ('wirestack-d011-server-publish-lw', 'lw-publication-peers.sha256'),
    'D011-retry-md': ('wirestack-d011-retry-md', 'md-retry-inputs.sha256'),
    'D011-retry-budget-ml': ('wirestack-d011-retry-budget-ml', 'ml-retry-budget-inputs.sha256'),
    'D011-h2-retry-mj': ('wirestack-d011-h2-retry-mj', 'mj-h2-inputs.sha256'),
    'D011-connect-peer-jj': ('wirestack-d011-proxy-tickets-jj', 'connect-inputs.sha256'),
    'D011-ticket-peer-jj': ('wirestack-d011-proxy-tickets-jj', 'tls-inputs.sha256'),
    'D011-h2-focused-el': ('wirestack-d011-h2-focused-el', 'sources.sha256'),
    'D011-h2-sse-client': ('wirestack-d011-h2-sse-client', 'sources.sha256'),
    'D011-h2-focused-fe': ('wirestack-d011-h2-focused-fe', 'sources.sha256'),
    'D011-h2-sse-fd': ('wirestack-d011-h2-sse-fd', 'sources.sha256'),
    'D011-verified-assertions-fe': ('wirestack-d011-verified-assertions-fe', 'sources.sha256'),
    'D011-h2-focused-fk': ('wirestack-d011-h2-focused-fk', 'sources.sha256'),
    'D011-h2-focused-fm': ('wirestack-d011-h2-focused-fm', 'sources.sha256'),
    'D011-h2-focused-fr': ('wirestack-d011-h2-focused-fr', 'sources.sha256'),
    'D011-unix-values-fr': ('wirestack-d011-unix-values-fr', 'sources.sha256'),
    'D011-key-fv': ('wirestack-d011-key-fv', 'sources.sha256'),
    'D011-key-fy': ('wirestack-d011-key-fy', 'sources.sha256'),
    'D011-key-peer-fy': ('wirestack-d011-key-fy', 'sources.sha256'),
    'D011-key-peer-gr': ('wirestack-d011-key-peer-gr', 'sources.sha256'),
    'D011-key-gt': ('wirestack-d011-key-gt', 'sources.sha256'),
    'D011-key-peer-gt': ('wirestack-d011-key-gt', 'sources.sha256'),
    'D011-tls-pending-gt': ('wirestack-d011-key-gt', 'sources.sha256'),
    'D011-http-gm': ('wirestack-d011-http-gm', 'sources.sha256'),
    'D011-http-gp': ('wirestack-d011-http-gp', 'sources.sha256'),
    'D011-http-gq': ('wirestack-d011-http-gq', 'sources.sha256'),
    'D011-http-hd': ('wirestack-d011-http-hd', 'sources.sha256'),
    'D011-http-hj': ('wirestack-d011-http-hj', 'sources.sha256'),
    'D011-daily-gr': ('wirestack-d011-daily-gr', 'sources.sha256'),
    'D011-network-mp': ('wirestack-d011-daily-mp', 'sources.sha256'),
    'D011-network-gv': ('wirestack-d011-network-gv', 'sources.sha256'),
    'D011-network-gw': ('wirestack-d011-network-gw', 'sources.sha256'),
    'D011-network-he': ('wirestack-d011-network-he', 'sources.sha256'),
    'D011-listener-he': ('wirestack-d011-network-he', 'sources.sha256'),
    'D011-h2-sse-fh': ('wirestack-d011-h2-sse-fh', 'sources.sha256'),
    'D011-udp-mp': ('wirestack-d011-daily-mp', 'mp-udp-sources.sha256'),
    'D011-udp-namespace-mp': ('wirestack-d011-daily-mp', 'mp-namespace-inputs.sha256'),
    'D011-daily-ms': ('wirestack-d011-daily-ms', 'sources.sha256'),
    'D011-resolver-ng': ('wirestack-d011-daily-ng', 'sources.sha256'),
    'D011-codec-nc': ('wirestack-d011-tls-claim-nc', 'nc-tls-inputs.sha256'),
    'D011-sse-unit-nj': ('wirestack-d011-sse-limits-nj', 'nj-sse-unit-inputs.sha256'),
    'D011-sse-peer-nj': ('wirestack-d011-sse-limits-nj', 'nj-sse-peer-inputs.sha256'),
    'D011-h2-health-ni': ('wirestack-d011-daily-ni', 'sources.sha256'),
    'D011-h2-flow-cutoff-nt': ('wirestack-d011-h2-flow-cutoff-nt', 'unit-assertion-inputs.sha256'),
    'D011-h2-stage-oj': ('wirestack-d011-h2-stage-oj', 'inputs.sha256'),
    'D011-h2-receive-order-ok': ('wirestack-d011-h2-receive-order-ok', 'inputs.sha256'),
    'D011-h2-header-draft-os': ('wirestack-d011-h2-header-draft-os', 'inputs.sha256'),
    'D011-h2-header-final-ox': ('wirestack-d011-h2-header-final-ox', 'inputs.sha256'),
    'D025-h2-direct-authority-oy': ('wirestack-d011-h2-direct-authority-oy', 'inputs.sha256'),
    'D011-client-resolver-pl': ('wirestack-d011-client-resolver-pl', 'sources.sha256'),
    'D011-retirement-pp': ('wirestack-d011-retirement-pp', 'sources.sha256'),
    'D011-h1-resolver-ps': ('wirestack-d011-h1-resolver-ps', 'sources.sha256'),
    'D011-h2-graceful-py': ('wirestack-d011-h2-graceful-py', 'sources.sha256'),
    'D011-h1-resolver-qb': ('wirestack-d011-h1-resolver-qb', 'sources.sha256'),
    'D011-http-regressions-qg': ('wirestack-d011-http-regressions-qg', 'sources.sha256'),
    'D029-h1-security-qn': ('wirestack-d029-h1-security-qn', 'sources.sha256'),
    'D011-dns-peer-qx': ('wirestack-d011-dns-qx', 'sources.sha256'),
    'D011-dns-units-qx': ('wirestack-d011-dns-qx', 'sources.sha256'),
    'D011-h2-takeover-qt': ('wirestack-d011-h2-takeover-qt', 'sources.sha256'),
    'D011-http-qx': ('wirestack-d011-http-qx', 'sources.sha256'),
    'D025-h2-direct-authority-qx': ('wirestack-d025-h2-direct-authority-qx', 'sources.sha256'),
    'D011-route-qy': ('wirestack-d011-route-qy', 'sources.sha256'),
    'D011-ws-wire-rd': ('wirestack-d011-ws-wire-rd', 'sources.sha256'),
    'D011-sse-rf': ('wirestack-d011-sse-rf', 'sources.sha256'),
    'D011-udp-batch-ri': ('wirestack-d011-udp-batch-ri', 'sources.sha256'),
    'D011-h2-regression-rj': ('wirestack-d011-h2-regression-rj', 'sources.sha256'),
    'D028-h2-native-rn': ('wirestack-d028-h2-security-rn', 'sources.sha256'),
    'D011-http-body-rm': ('wirestack-d011-http-body-rm', 'sources.sha256'),
    'D011-gzip-corpus-ro': ('wirestack-d011-gzip-corpus-ro', 'sources.sha256'),
    'D030-http-snapshot-rq': ('wirestack-d030-http-snapshot-rq', 'sources.sha256'),
    'D011-gzip-members-ru': ('wirestack-d011-gzip-members-ru', 'sources.sha256'),
    'D011-gzip-deadline-rw': ('wirestack-d011-gzip-deadline-rw', 'sources.sha256'),
    'D011-h2-short-writes-sa': ('wirestack-d011-h2-short-writes-sa', 'sources.sha256'),
    'D011-gzip-overlap-sb': ('wirestack-d011-gzip-overlap-sb', 'sources.sha256'),
    'D028-h2-rollback-sf': ('wirestack-d028-h2-rollback-sf', 'sources.sha256'),
    'D028-h2-owners-sg': ('wirestack-d028-h2-owners-sg', 'sources.sha256'),
    'D028-h2-factory-si': ('wirestack-d028-h2-factory-si', 'sources.sha256'),
    'D028-h2-rapid-sk': ('wirestack-d028-h2-rapid-sk', 'sources.sha256'),
    'D028-h2-mtls-so': ('wirestack-d028-h2-mtls-so', 'sources.sha256'),
    'D011-h2-refresh-so': ('wirestack-d011-h2-refresh-so', 'sources.sha256'),
    'D034-h2-head-projection-sv': ('wirestack-d034-h2-head-projection-sv', 'sources.sha256'),
    'D036-daily': ('wirestack-d036-daily', 'sources.sha256'),
    'D036-resolver': ('wirestack-d036-daily', 'sources.sha256'),
    'D036-gzip': ('wirestack-d036-protocol', 'inputs.sha256'),
    'D036-authority': ('wirestack-d036-protocol', 'inputs.sha256'),
    'D036-files': ('wirestack-d036-protocol', 'inputs.sha256'),
    'D036-dns': ('wirestack-d036-protocol', 'inputs.sha256'),
    'D036-reconcile': ('wirestack-d036-reconcile', 'sources.sha256'),
    'D036-replay-https': ('wirestack-d036-peers', 'inputs.sha256'),
    'D036-replay-authority': ('wirestack-d036-peers', 'inputs.sha256'),
    'D036-replay-files': ('wirestack-d036-peers', 'inputs.sha256'),
    'D036-replay-rotation': ('wirestack-d036-peers', 'inputs.sha256'),
}

NATIVE_H2_STATUS = {
    'D028-h2-native-rn': 'candidate',
    'D028-h2-rollback-sf': 'candidate',
    'D028-h2-owners-sg': 'targeted',
    'D028-h2-factory-si': 'targeted',
    'D028-h2-rapid-sk': 'targeted',
    'D028-h2-mtls-so': 'targeted',
}

PEER_LOG = {'D011-ticket-peers': 'https.txt', 'D011-route-peers': 'https.txt', 'D011-upgrade-peers': 'websocket.txt',
            'D011-listener-peers': 'race.txt', 'D011-listener-he': 'race.txt', 'D011-routed-ai': 'https.txt',
            'D011-route-race-at': 'race-routes.txt',
            'D011-sse-one-shot-peer': 'sse.txt', 'D011-sse-reconnect-peer': 'sse.txt',
            'D011-sse-peer-nj': 'sse_limits-nj.txt',
            'D011-forward-websocket-peer': 'websocket.txt', 'D011-http1-connect-peer': 'connect.txt',
            'D011-websocket-wire-mt': 'websocket-mt.txt',
            'D011-connect-peer-jj': 'connect.txt', 'D011-ticket-peer-jj': 'tickets.txt',
            'D011-server-protocol-kc': 'https.txt',
            'D011-server-rotation-lc': 'server_rotation-lc-1.txt',
            'D011-server-publish-lw': 'server_publication-lw.txt',
            'D011-retry-md': 'http1_retry-md.txt',
            'D011-retry-budget-ml': 'http1_retry_budget-ml.txt',
            'D011-h2-retry-mj': 'h2_retry-mj.txt',
            'D025-h2-direct-authority-oy': 'peers.txt',
            'D025-h2-direct-authority-qx': 'peers.txt',
            'D011-client-resolver-pl': 'peers.txt',
            'D011-h1-resolver-ps': 'peers.txt',
            'D011-h1-resolver-qb': 'peers.txt',
            'D029-h1-security-qn': 'peers.txt',
            'D011-dns-peer-qx': 'peers.txt',
            'D011-https-proxy-peer': 'https-proxy.txt', 'D011-https-proxy-rerun': 'https-proxy.txt',
            'D011-key-peer-fy': 'external-key.txt', 'D011-key-peer-gr': 'external-key.txt',
            'D011-key-peer-gt': 'external-key.txt', 'D011-tls-pending-gt': 'tls-pending-key.txt',
            'D011-gzip-members-ru': 'gzip.txt'}
PEER_LOG.update({'D036-gzip': 'gzip.txt', 'D036-authority': 'h2-inbound-budget-tls.txt', 'D036-dns': 'dns.txt'})
PEER_LOG.update({'D036-replay-https': 'https.txt', 'D036-replay-authority': 'h2-inbound-budget-tls.txt',
                 'D036-replay-rotation': 'server-rotation.txt'})
PEER_CANDIDATES = {'D011-gzip-members-ru', 'D036-gzip'}

PEER_COMPANIONS = {
    'D011-sse-peer-nj': ('examples/http_loopback/src/sse.cj', 'consumer/sse_interop.py', 'consumer/http_interop.py'),
    'D025-h2-direct-authority-oy': (
        'consumer/h2_drain_interop.py', 'consumer/h2_interop.py', 'consumer/http_interop.py',
        'consumer/https_interop.py', 'consumer/race_route_interop.py', 'consumer/route_interop.py',
        'consumer/server_rotation_interop.py', 'consumer/sse_interop.py', 'consumer/ticket_interop.py',
        'consumer/tls_native_interop.py', 'consumer/websocket_interop.py', 'consumer/wss_interop.py',
        'examples/https_loopback/src/main.cj', 'examples/https_loopback/src/outbound_budget.cj',
    ),
    'D011-client-resolver-pl': (
        'consumer/h2_drain_interop.py', 'consumer/h2_resolver_generation_interop.py',
        'consumer/h2_retry_interop.py', 'consumer/http_interop.py', 'consumer/tls_native_interop.py',
        'examples/tls_alpn_loopback/src/main.cj', 'examples/tls_alpn_loopback/src/resolver_generation.cj',
    ),
    'D011-h1-resolver-ps': (
        'consumer/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
    ),
    'D011-h1-resolver-qb': (
        'consumer/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
    ),
    'D029-h1-security-qn': (
        'consumer/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
        'examples/http_loopback/src/resolver_security.cj',
    ),
    'D011-dns-peer-qx': ('examples/dns_loopback/src/main.cj', 'consumer/http_interop.py'),
    'D011-gzip-members-ru': (
        'examples/http_loopback/src/gzip.cj', 'examples/http_loopback/src/main.cj',
        'core/src/http/gzip/client.cj', 'core/src/http/gzip/decoder.cj', 'core/src/http/gzip/model.cj',
    ),
}
PEER_COMPANIONS['D025-h2-direct-authority-qx'] = PEER_COMPANIONS['D025-h2-direct-authority-oy']
PEER_COMPANIONS['D036-authority'] = PEER_COMPANIONS['D025-h2-direct-authority-qx']
PEER_COMPANIONS['D036-replay-authority'] = PEER_COMPANIONS['D036-authority']
PEER_COMPANIONS['D036-replay-rotation'] = (
    'consumer/https_interop.py', 'consumer/tls_native_interop.py', 'consumer/h2_drain_interop.py',
    'consumer/h2_interop.py', 'examples/https_loopback/src/main.cj', 'examples/https_loopback/src/rotating_server.cj',
    'core/src/http/secure/server_listener.cj', 'core/src/http/secure/server_worker.cj',
    'core/src/http/server_connection.cj', 'core/src/tls/connection.cj',
)
PEER_COMPANIONS['D036-replay-https'] = (
    'consumer/tls_native_interop.py', 'examples/https_loopback/src/main.cj',
    'examples/https_loopback/src/server.cj', 'core/src/tls/context.cj', 'core/src/tls/identity.cj',
    'core/src/tls/connection.cj', 'tls/src/provider.cj', 'tls/native/aws_lc/oros_tls_provider.c',
    'tls/native/aws_lc/oros_tls_provider.h',
)
PEER_COMPANIONS['D036-gzip'] = PEER_COMPANIONS['D011-gzip-members-ru']
PEER_COMPANIONS['D036-dns'] = PEER_COMPANIONS['D011-dns-peer-qx'] + (
    'core/src/net/dns_client.cj', 'core/src/net/dns_policy.cj', 'core/src/net/dns_wire.cj')

# Some harnesses name their executed group differently from its Python entry.
PEER_OUTPUT = {
    ('D011-dns-peer-qx', 'consumer/dns_interop.py#serve@types'): 'PASS DNS UDP/TCP types',
    ('D011-gzip-members-ru', 'consumer/gzip_interop.py#main@members'):
        'PASS http-gzip-members default=MemberLimit:10 exact=2:60:20 verified-eof=1',
}

for scenario in ('types', 'silent-pass', 'silent-server', 'refused'):
    PEER_OUTPUT['D036-dns', f'consumer/dns_interop.py#serve@{scenario}'] = f'PASS DNS UDP/TCP {scenario}'

PIN_TARGET = 'consumer/https_interop.py#pin_profiles@'
PEER_OUTPUT['D036-replay-https', PIN_TARGET + 'hello'] = 'PASS client-hello modern strict13 pinned'
for version in ('TLSv1_2', 'TLSv1_3'):
    PEER_OUTPUT['D036-replay-https', PIN_TARGET + version] = (
        f'PASS pin profiles {version}: matching leaf, wrong name, wrong digest, incomplete chain')

GZIP_MEMBERS = 'consumer/gzip_interop.py#main@members'
PEER_OUTPUT['D036-gzip', GZIP_MEMBERS] = PEER_OUTPUT['D011-gzip-members-ru', GZIP_MEMBERS]

# The protocol runner executes all seven cases together. Preserve each
# original case set, dependency closure and exact peer-event multiplicity.
H2_REPLAYS = {
    'D036-owners': 'D028-h2-owners-sg',
    'D036-factory': 'D028-h2-factory-si',
    'D036-rapid': 'D028-h2-rapid-sk',
    'D036-mtls': 'D028-h2-mtls-so',
}
for replay, original in tuple(H2_REPLAYS.items()):
    current = replay.replace('D036-', 'D036-replay-')
    H2_REPLAYS[current] = original
    EVIDENCE[replay] = ('wirestack-d036-protocol', 'inputs.sha256')
    EVIDENCE[current] = ('wirestack-d036-peers', 'inputs.sha256')
    NATIVE_H2_STATUS[replay] = NATIVE_H2_STATUS[original]
    NATIVE_H2_STATUS[current] = NATIVE_H2_STATUS[original]

NETWORK_SCENARIOS = {
    ('D011-network-mp', 'net-loopback'): ('net_loopback.cj', 'net-loopback.log', 'consumer/src/main.cj'),
    ('D011-resolver-ng', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D036-resolver', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D011-udp-mp', 'net-udp-groups'): ('net_udp_multicast.cj', 'udp-groups-mp.txt', 'consumer/validate_udp_namespace.sh'),
}
NETWORK_RECEIPTS = {receipt for receipt, _ in NETWORK_SCENARIOS} | {'D011-udp-namespace-mp'}


@cache
def verify_network_target(target, receipt):
    match = re.fullmatch(r'consumer/src/(\w+\.cj)#(\w+)@([a-z-]+)', target)
    if not match:
        raise ValueError(f'invalid network assertion: {target}')
    name, symbol, scenario = match.groups()
    selected = NETWORK_SCENARIOS.get((receipt, scenario))
    if selected is None or name != selected[0]:
        raise ValueError(f'invalid network scenario: {receipt} {target}')
    log, dispatcher = selected[1:]
    path = f'consumer/src/{name}'
    inputs = {path, dispatcher, 'consumer/src/main.cj'}
    if scenario == 'resolver-result-status':
        inputs.update(('consumer/native/resolver_status_fixture.c', 'linux/native/ol_resolver.c',
                       'linux/native/ol_resolver.h', 'linux/src/net/resolver/system_resolver.cj', 'matrix.py'))
        inputs.update(('consumer/native/resolver_probe.c', 'daily_scenarios.tsv'))
    digests = receipt_hashes(receipt)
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
    if symbol == 'verifyTcpDualStack' and lines.count('[net] tcp dual-stack v6-only=parallel-v4-bind dual=v4:G,v6:H') != 1:
        raise ValueError(f'{receipt}: missing or ambiguous dual-stack transfer')


def file_digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_network_run(directory, dispatcher, log, scenario, digests):
    daily = manifest_hashes(directory / 'daily-pass.sha256')
    if scenario == 'net-udp-groups':
        namespace = receipt_hashes('D011-udp-namespace-mp')
        executable = 'target/release/bin/main'
        if namespace.get(dispatcher) != digests[dispatcher] or not namespace.get(executable) or (
            namespace[executable] != daily.get(executable)
        ):
            raise ValueError('UDP namespace run is not bound to the Daily consumer and reviewed script')
    else:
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
    if receipt == 'D036-replay-https' and symbol == 'pin_profiles' and variant != 'hello':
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


FILE_RECEIPTS = {'D036-files', 'D036-replay-files'}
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
    directory = ROOT / 'evidence' / EVIDENCE[row['evidence']][0]
    digests = receipt_hashes(row['evidence'])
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
    http = (directory / 'files-http.txt').read_text().splitlines()
    guarded = (directory / 'files-guarded.txt').read_text().splitlines()
    summary = ('[files-http] get=exact framing=single traversal=refused directory=refused '
               'post=201 conflict=409 bytes=kept')
    if path.startswith('consumer/'):
        passed = re.compile(rf'\s*\[ PASSED \] CASE: {re.escape(symbol)} \(\d+ ns\)')
        if sum(bool(passed.fullmatch(line)) for line in guarded) != 1:
            raise ValueError(f'missing successful lifecycle case: {symbol}')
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
    lines = (directory / 'peers.txt').read_text().splitlines()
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
    definitions = {}
    receipts = {key: set((ROOT / 'evidence' / directory / 'unit-cases.txt')
                         .read_text(encoding='utf-8').splitlines())
                for key, (directory, _) in EVIDENCE.items()
                if key not in PEER_LOG and key not in NETWORK_RECEIPTS and key not in FILE_RECEIPTS}
    for replay, original in H2_REPLAYS.items():
        if not receipts[original] <= receipts[replay]:
            raise ValueError(f'{replay}: missing native H2 retest')
        receipts[replay] = receipts[original]
    for row in rows:
        state, targets = row['status'], row['target_assertions']
        if state not in ('unmapped', 'candidate', 'targeted', 'verbatim-run') or (state == 'unmapped') != (targets == '-'):
            raise ValueError(f'inconsistent assertion state: {row["upstream_case"]}')
        receipt = row['evidence']
        if (state in ('targeted', 'verbatim-run') or receipt != '-') and receipt not in EVIDENCE:
            raise ValueError(f'unknown or absent execution evidence: {row["upstream_case"]}')
        if targets == '-':
            continue
        if receipt in FILE_RECEIPTS:
            verify_file_target(row)
            continue
        if NATIVE_H2_STATUS.get(receipt) == 'targeted':
            names = [target.partition('#')[2] for target in targets.split(';')]
            if len(names) != len(receipts[receipt]) or set(names) != receipts[receipt]:
                raise ValueError(f'{receipt}: incomplete or duplicated native H2 case mapping')
        for target in targets.split(';'):
            if receipt in NETWORK_RECEIPTS:
                if state != 'targeted':
                    raise ValueError(f'{receipt}: network evidence must use targeted status')
                verify_network_target(target, receipt)
                continue
            if receipt in PEER_LOG:
                peer_status = 'candidate' if receipt in PEER_CANDIDATES else 'targeted'
                if state != peer_status:
                    raise ValueError(f'{receipt}: peer evidence must use {peer_status} status')
                verify_peer_target(target, receipt)
                continue
            name, sep, symbol = target.partition('#')
            native_h2 = receipt in NATIVE_H2_STATUS
            if native_h2:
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
            if receipt != '-' and symbol not in receipts[receipt]:
                raise ValueError(f'{receipt}: no passing case for {target}')
            if state == 'verbatim-run':
                original = method_bodies(upstream / row['upstream_test']).get(row['upstream_case'])
                ported = method_bodies(ROOT / name).get(symbol)
                if symbol != row['upstream_case'] or not original or original != ported:
                    raise ValueError(f'different upstream method body for {target}')
            if state in ('targeted', 'verbatim-run') or native_h2:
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
