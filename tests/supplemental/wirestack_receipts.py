"""Source manifests and execution contracts for the offline Wirestack inventory."""

import re


LEGACY_PREFIXES = (
    ('core/', 'src/core/'),
    ('linux/', 'src/platforms/linux/'),
    ('tls/', 'src/providers/tls/'),
    ('json/', 'src/json/'),
    ('consumer/', 'tests/consumer/'),
    ('interop/', 'tests/interop/'),
    ('supplemental/', 'tests/supplemental/'),
    ('trial/', 'tests/trial/'),
)


# Frozen receipt manifests flattened scripts/* and consumer/interop/*.py.
HISTORICAL_SCRIPT_KEYS = frozenset((
    'daily_scenarios.tsv', 'matrix.py', 'release_gate.sh', 'release_inputs.py',
    'validate.sh', 'validate_wirestack_protocols.sh', 'verify_delivery.py',
))


def receipt_key(name):
    """Map a logical pre-layout repo path to its frozen receipt manifest key."""
    if name.startswith('scripts/') and name.removeprefix('scripts/') in HISTORICAL_SCRIPT_KEYS:
        return name.removeprefix('scripts/')
    if re.fullmatch(r'consumer/interop/[^/]+\.py', name):
        return 'consumer/' + name.removeprefix('consumer/interop/')
    return name


def repo_path(key):
    """Map a frozen receipt manifest key back to its logical pre-layout repo path."""
    if key in HISTORICAL_SCRIPT_KEYS:
        return 'scripts/' + key
    if re.fullmatch(r'consumer/[^/]+\.py', key):
        return 'consumer/interop/' + key.removeprefix('consumer/')
    return key


def live_name(name):
    name = repo_path(name)
    for old, new in LEGACY_PREFIXES:
        if name.startswith(old):
            return new + name.removeprefix(old)
    return name


def resolve_path(root, name):
    # Select by tree layout, never by which file happens to match a receipt.
    if (root / 'src/core').is_dir():
        return root / live_name(name)
    if (root / 'scripts').is_dir() and not (root / 'validate.sh').is_file():
        return root / repo_path(name)
    return root / receipt_key(name)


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
    'D037-core': ('wirestack-d037-core', 'sources.sha256'),
    'D037-network': ('wirestack-d037-daily', 'sources.sha256'),
    'D037-provider': ('wirestack-d037-peers', 'inputs.sha256'),
    'D037-files': ('wirestack-d037-peers', 'inputs.sha256'),
    'D041-files': ('wirestack-d041-daily', 'protocol-inputs.sha256'),
    'D041-core': ('wirestack-d041-daily', 'sources.sha256'),
    'D011-parity': ('wirestack-d011-linux-parity', 'sources.sha256'),
    'D011-flow-core': ('wirestack-d011-flow', 'sources.sha256'),
    'D046-core': ('wirestack-d046-admission', 'sources.sha256'),
    'D047-core': ('wirestack-d047-resources', 'sources.sha256'),
    'D011-observable-core': ('wirestack-d011-observable', 'sources.sha256'),
    'D011-observable-network': ('wirestack-d011-observable', 'sources.sha256'),
    'D011-observable-dial': ('wirestack-d011-observable', 'protocol-inputs.sha256'),
    'D011-wire-core': ('wirestack-d011-wire', 'sources.sha256'),
    'D011-wire-network': ('wirestack-d011-wire', 'sources.sha256'),
    'D011-wire-provider': ('wirestack-d011-wire', 'protocol-inputs.sha256'),
    'D011-wire-files': ('wirestack-d011-wire', 'protocol-inputs.sha256'),
    'D048-network': ('wirestack-d048-read', 'sources.sha256'),
    'D011-identity-core': ('wirestack-d011-identity', 'sources.sha256'),
    'D011-partition': ('wirestack-d011-partition', 'sources.sha256'),
    'D011-queue-tls': ('wirestack-d011-queue-tls', 'sources.sha256'),
    'D011-transport': ('wirestack-d011-transport', 'sources.sha256'),
    'D052-053': ('wirestack-d052-053', 'sources.sha256'),
    'D011-joins': ('wirestack-d011-joins', 'sources.sha256'),
    'D011-adaptive': ('wirestack-d011-adaptive', 'sources.sha256'),
    'D011-ownership': ('wirestack-d011-ownership', 'sources.sha256'),
    'D011-resolver-observation': ('wirestack-d011-resolver-observation', 'sources.sha256'),
    'D054-hosts': ('wirestack-d054-hosts', 'sources.sha256'),
    'D055-endpoints': ('wirestack-d055-endpoints', 'sources.sha256'),
    'D011-messages': ('wirestack-d011-messages', 'sources.sha256'),
    'D011-tls-session': ('wirestack-d011-tls-session', 'sources.sha256'),
    'D011-gzip-stop': ('wirestack-d011-gzip-stop', 'sources.sha256'),
    'D056-budget': ('wirestack-d056-budget', 'sources.sha256'),
    'D057-socket-stage': ('wirestack-d057-socket-stage', 'sources.sha256'),
    'D011-h2-retirement': ('wirestack-d011-h2-server-retirement', 'sources.sha256'),
    'D011-h2-drain': ('wirestack-d011-h2-authority-drain', 'sources.sha256'),
    'D011-address': ('wirestack-d011-address', 'sources.sha256'),
    'D058-datagram': ('wirestack-d058-datagram', 'sources.sha256'),
    'D059-diagnostic': ('wirestack-d059-socket-diagnostic', 'sources.sha256'),
    'D011-w2-terminal': ('wirestack-d011-w2-terminal', 'sources.sha256'),
    'D011-w3-terminal': ('wirestack-d011-w3-terminal', 'sources.sha256'),
    'D011-w4-terminal': ('wirestack-d011-w4-terminal', 'sources.sha256'),
    'D011-w5-terminal': ('wirestack-d011-w5-terminal', 'sources.sha256'),
    'D011-w6-terminal': ('wirestack-d011-w6-terminal', 'sources.sha256'),
    'D011-flow-network': ('wirestack-d011-flow', 'sources.sha256'),
    'D011-flow-dns': ('wirestack-d011-flow', 'protocol-inputs.sha256'),
    'D011-flow-files': ('wirestack-d011-flow', 'protocol-inputs.sha256'),
    'D011-flow-mtls': ('wirestack-d011-flow', 'protocol-inputs.sha256'),
    'D041-network': ('wirestack-d041-daily', 'sources.sha256'),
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
    'D011-sse-peer-nj': ('examples/http_loopback/src/sse.cj', 'consumer/interop/sse_interop.py', 'consumer/interop/http_interop.py'),
    'D025-h2-direct-authority-oy': (
        'consumer/interop/h2_drain_interop.py', 'consumer/interop/h2_interop.py', 'consumer/interop/http_interop.py',
        'consumer/interop/https_interop.py', 'consumer/interop/race_route_interop.py', 'consumer/interop/route_interop.py',
        'consumer/interop/server_rotation_interop.py', 'consumer/interop/sse_interop.py', 'consumer/interop/ticket_interop.py',
        'consumer/interop/tls_native_interop.py', 'consumer/interop/websocket_interop.py', 'consumer/interop/wss_interop.py',
        'examples/https_loopback/src/main.cj', 'examples/https_loopback/src/outbound_budget.cj',
    ),
    'D011-client-resolver-pl': (
        'consumer/interop/h2_drain_interop.py', 'consumer/interop/h2_resolver_generation_interop.py',
        'consumer/interop/h2_retry_interop.py', 'consumer/interop/http_interop.py', 'consumer/interop/tls_native_interop.py',
        'examples/tls_alpn_loopback/src/main.cj', 'examples/tls_alpn_loopback/src/resolver_generation.cj',
    ),
    'D011-h1-resolver-ps': (
        'consumer/interop/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
    ),
    'D011-h1-resolver-qb': (
        'consumer/interop/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
    ),
    'D029-h1-security-qn': (
        'consumer/interop/http_interop.py', 'examples/http_loopback/src/main.cj',
        'examples/http_loopback/src/resolver_retention.cj', 'examples/http_loopback/src/rotate_resolver.cj',
        'examples/http_loopback/src/resolver_security.cj',
    ),
    'D011-dns-peer-qx': ('examples/dns_loopback/src/main.cj', 'consumer/interop/http_interop.py'),
    'D011-gzip-members-ru': (
        'examples/http_loopback/src/gzip.cj', 'examples/http_loopback/src/main.cj',
        'core/src/http/gzip/client.cj', 'core/src/http/gzip/decoder.cj', 'core/src/http/gzip/model.cj',
    ),
}
PEER_COMPANIONS['D025-h2-direct-authority-qx'] = PEER_COMPANIONS['D025-h2-direct-authority-oy']
PEER_COMPANIONS['D036-authority'] = PEER_COMPANIONS['D025-h2-direct-authority-qx']
PEER_COMPANIONS['D036-replay-authority'] = PEER_COMPANIONS['D036-authority']
PEER_COMPANIONS['D036-replay-rotation'] = (
    'consumer/interop/https_interop.py', 'consumer/interop/tls_native_interop.py', 'consumer/interop/h2_drain_interop.py',
    'consumer/interop/h2_interop.py', 'examples/https_loopback/src/main.cj', 'examples/https_loopback/src/rotating_server.cj',
    'core/src/http/secure/server_listener.cj', 'core/src/http/secure/server_worker.cj',
    'core/src/http/server_connection.cj', 'core/src/tls/connection.cj',
)
PEER_COMPANIONS['D036-replay-https'] = (
    'consumer/interop/tls_native_interop.py', 'examples/https_loopback/src/main.cj',
    'examples/https_loopback/src/server.cj', 'core/src/tls/context.cj', 'core/src/tls/identity.cj',
    'core/src/tls/connection.cj', 'tls/src/provider.cj', 'tls/native/aws_lc/oros_tls_provider.c',
    'tls/native/aws_lc/oros_tls_provider.h',
)
PEER_COMPANIONS['D036-gzip'] = PEER_COMPANIONS['D011-gzip-members-ru']
PEER_COMPANIONS['D036-dns'] = PEER_COMPANIONS['D011-dns-peer-qx'] + (
    'core/src/net/dns_client.cj', 'core/src/net/dns_policy.cj', 'core/src/net/dns_wire.cj')

# Some harnesses name their executed group differently from its Python entry.
PEER_OUTPUT = {
    ('D011-dns-peer-qx', 'consumer/interop/dns_interop.py#serve@types'): 'PASS DNS UDP/TCP types',
    ('D011-gzip-members-ru', 'consumer/interop/gzip_interop.py#main@members'):
        'PASS http-gzip-members default=MemberLimit:10 exact=2:60:20 verified-eof=1',
}

for scenario in ('types', 'silent-pass', 'silent-server', 'refused'):
    PEER_OUTPUT['D036-dns', f'consumer/interop/dns_interop.py#serve@{scenario}'] = f'PASS DNS UDP/TCP {scenario}'

PIN_TARGET = 'consumer/interop/https_interop.py#pin_profiles@'
PEER_OUTPUT['D036-replay-https', PIN_TARGET + 'hello'] = 'PASS client-hello modern strict13 pinned'
for version in ('TLSv1_2', 'TLSv1_3'):
    PEER_OUTPUT['D036-replay-https', PIN_TARGET + version] = (
        f'PASS pin profiles {version}: matching leaf, wrong name, wrong digest, incomplete chain')

GZIP_MEMBERS = 'consumer/interop/gzip_interop.py#main@members'
PEER_OUTPUT['D036-gzip', GZIP_MEMBERS] = PEER_OUTPUT['D011-gzip-members-ru', GZIP_MEMBERS]

# Rerun affected clients with their original peer contracts and dependencies.
for replay, original in (
    ('D037-https', 'D036-replay-https'), ('D037-authority', 'D036-replay-authority'),
    ('D037-rotation', 'D036-replay-rotation'), ('D037-resolver', 'D011-client-resolver-pl'),
    ('D041-dns', 'D036-dns'), ('D041-rotation', 'D037-rotation'), ('D041-authority', 'D037-authority'),
):
    EVIDENCE[replay] = EVIDENCE['D041-files' if replay.startswith('D041-') else 'D037-files']
    PEER_LOG[replay] = 'adaptive-resolver-generation.txt' if replay == 'D037-resolver' else PEER_LOG[original]
    PEER_COMPANIONS[replay] = PEER_COMPANIONS[original]
    for (key, target), event in tuple(PEER_OUTPUT.items()):
        if key == original:
            PEER_OUTPUT[replay, target] = event
for mode in ('snapshot-close', 'snapshot-cache'):
    PEER_OUTPUT['D041-dns', f'consumer/interop/dns_interop.py#observe_queue@{mode}'] = f'PASS DNS UDP/TCP {mode}'

PEER_LOG['D011-observable-dial'] = 'dial-error.txt'
PEER_COMPANIONS['D011-observable-dial'] = (
    'examples/race_loopback/src/dial_errors.cj', 'examples/race_loopback/src/main.cj')
PEER_OUTPUT['D011-observable-dial', 'consumer/interop/dial_error_interop.py#dial_error@refused'] = (
    'PASS dial_error refused: Linux Other(0), ECONNREFUSED, TcpConnect/ConnectRefused and exact attempted peer; '
    'no endpoint classification for pre-stopped dial; same socket then listens and transfers bytes')
PEER_LOG['D011-flow-dns'] = 'dns.txt'
PEER_COMPANIONS['D011-flow-dns'] = PEER_COMPANIONS['D041-dns'] + ('examples/dns_loopback/src/observation.cj',)
for (key, target), event in tuple(PEER_OUTPUT.items()):
    if key == 'D041-dns':
        PEER_OUTPUT['D011-flow-dns', target] = event
for symbol, mode in (('serve', 'query-cache'), ('observe_queue', 'caller-cancel')):
    PEER_OUTPUT['D011-flow-dns', f'consumer/interop/dns_interop.py#{symbol}@{mode}'] = f'PASS DNS UDP/TCP {mode}'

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
    latest = replay.replace('D036-', 'D037-')
    H2_REPLAYS[latest] = original
    EVIDENCE[latest] = ('wirestack-d037-peers', 'inputs.sha256')
    NATIVE_H2_STATUS[latest] = NATIVE_H2_STATUS[original]

H2_REPLAYS['D011-flow-mtls'] = H2_REPLAYS['D037-mtls']
NATIVE_H2_STATUS['D011-flow-mtls'] = NATIVE_H2_STATUS['D037-mtls']
for version, directory in (('D046', 'wirestack-d046-admission'), ('D047', 'wirestack-d047-resources')):
    for variant in ('owners', 'factory', 'rapid', 'mtls'):
        replay = f'{version}-{variant}'
        H2_REPLAYS[replay] = H2_REPLAYS['D037-' + variant]
        EVIDENCE[replay] = (directory, 'protocol-inputs.sha256')
        NATIVE_H2_STATUS[replay] = NATIVE_H2_STATUS['D037-' + variant]

NETWORK_SCENARIOS = {
    ('D041-network', 'net-stream-parity'): ('net_stream_parity.cj', 'net-stream-parity.log', 'consumer/src/main.cj'),
    ('D041-network', 'net-loopback'): ('net_loopback.cj', 'net-loopback.log', 'consumer/src/main.cj'),
    ('D041-network', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D041-network', 'net-udp-groups'): ('net_udp_multicast.cj', 'udp-groups.txt', 'consumer/validate_udp_namespace.sh'),
    ('D037-network', 'net-loopback'): ('net_loopback.cj', 'net-loopback.log', 'consumer/src/main.cj'),
    ('D011-network-mp', 'net-loopback'): ('net_loopback.cj', 'net-loopback.log', 'consumer/src/main.cj'),
    ('D011-resolver-ng', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D036-resolver', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D037-network', 'resolver-result-status'): ('resolver_status.cj', 'resolver-result-status.log', 'validate.sh'),
    ('D011-udp-mp', 'net-udp-groups'): ('net_udp_multicast.cj', 'udp-groups-mp.txt', 'consumer/validate_udp_namespace.sh'),
}
for (receipt, scenario), contract in tuple(NETWORK_SCENARIOS.items()):
    if receipt == 'D041-network':
        NETWORK_SCENARIOS['D011-flow-network', scenario] = contract
NETWORK_SCENARIOS['D011-flow-network', 'net-sse-deadline'] = (
    'net_sse_deadline.cj', 'net-sse-deadline.log', 'consumer/src/main.cj')
NETWORK_SCENARIOS['D011-observable-network', 'net-stream-parity'] = NETWORK_SCENARIOS[
    'D041-network', 'net-stream-parity']
for scenario in ('net-stream-parity', 'net-loopback', 'resolver-result-status'):
    NETWORK_SCENARIOS['D011-wire-network', scenario] = NETWORK_SCENARIOS['D041-network', scenario]
NETWORK_SCENARIOS['D011-wire-network', 'stream-wire-parity'] = (
    'stream_wire_parity.cj', 'stream-wire-parity.log', 'consumer/src/stream_matrix.cj')
for (receipt, scenario), contract in tuple(NETWORK_SCENARIOS.items()):
    if receipt in ('D011-flow-network', 'D011-wire-network'):
        NETWORK_SCENARIOS['D048-network', scenario] = contract
NETWORK_SCENARIOS['D048-network', 'net-read-shutdown'] = (
    'net_read_shutdown.cj', 'net-read-shutdown.log', 'consumer/src/net_scenarios.cj')
NETWORK_RECEIPTS = {receipt for receipt, _ in NETWORK_SCENARIOS} | {'D011-udp-namespace-mp'}

# Capability identifiers in the pinned test inventory, grouped as in wirestack-matrix.md.
WORK_PACKAGES = {
    'W1': ('BASE', 'BUDGET', 'ERROR'),
    'W2': ('NET', 'CONNECT', 'DNS', 'UDP', 'SOCKOPT'),
    'W3': ('TLS', 'IDENTITY'),
    'W4': ('H1', 'H1POOL', 'PROXY', 'POLICY', 'CONFIG', 'ADMISSION'),
    'W5': ('H2FRAME', 'H2FLOW', 'H2CONN', 'H2LIFE', 'HPACK'),
    'W6': ('GZIP', 'SSE', 'WS', 'MULTIPART', 'COOKIE', 'FILES', 'OBS'),
    'W7': ('PERF',),
}

# A native probe and a negative compilation have no managed dispatcher.
# The projection omits compiler paths and run-specific descriptor numbers.
WIRE_EXTERNAL = {
    'consumer/native/network_probe.c#tcp_pair@network-kernel': (
        'NET-TCP', 'network-kernel.log', (
            'ok   tcp: listening descriptor is nonblocking and close-on-exec',
            'ok   tcp: dialed descriptor is nonblocking and close-on-exec',
            'ok   tcp: accepted descriptor is nonblocking and close-on-exec',
            'ok   tcp options: a second real listener binds the same TCP port through SO_REUSEPORT',
            'ok   tcp options: second listener reports SO_REUSEPORT enabled',
        )),
    'consumer/negative/stream_surface.cj#cannotQueryStreamSettingOnListener@stream-surface-negative': (
        'SR-SURFACE', 'stream-surface-negative.log', (
            "error: 'NoDelay' is not a member of enum 'TcpListenerOptionName'",
        )),
}
