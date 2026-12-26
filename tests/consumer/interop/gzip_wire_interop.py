"""Independent plaintext and TLS 1.3 peers for the Wirestack gzip default corpus."""
import gzip
import os
import ssl
import struct
import subprocess
import sys
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from threading import Thread

from gzip_interop import MEMBER_PAIR, PeerServer
from tls_provider_material import LOOP

MEMBER = MEMBER_PAIR[:30]
LARGE = gzip.compress(b'a' * 1048576, mtime=0)
CODINGS = {'unknown': ['br'], 'multi': ['gzip, identity'], 'repeated': ['gzip', 'gzip'],
           'plain': [], 'identity': ['identity']}


def wide_member():
    blocks = [struct.pack('<BHH', n == 2, n, 65535 - n) + b'a' * n for n in (65535, 65535, 2)]
    wire = MEMBER[:10] + b''.join(blocks) + bytes.fromhex('305197ca00000200')
    if gzip.decompress(wire) != b'a' * 131072:
        raise AssertionError('invalid wide fixture')
    return wire


class WirePeer(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def finish(self):
        super().finish()
        # The last reusable connection is closed gracefully by HttpClient.
        # Rejected representations are aborted and never reach /large.
        if isinstance(self.connection, ssl.SSLSocket) and getattr(self, 'path', None) == '/large':
            self.connection.settimeout(5)
            self.connection.unwrap().close()
            self.server.clean_closes += 1

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = self.path[1:]
        self.server.events.append((self.command, path, self.headers.get_all('accept-encoding', [])))
        status = 200
        body = MEMBER
        coding = CODINGS.get(path, ['gzip'])
        if path.startswith('status-'):
            status = int(path[7:])
            body, coding = b'', ['invalid, gzip']
        elif path in ('plain', 'identity'):
            body = b'ok'
        elif path in ('large', 'ratio'):
            body = LARGE
        elif path == 'crc':
            body = MEMBER[:-8] + bytes([MEMBER[-8] ^ 1]) + MEMBER[-7:]
        elif path == 'short':
            body = MEMBER[:-3]
        elif path == 'wide':
            body = wide_member()
        self.send_response(status)
        for value in coding:
            self.send_header('Content-Encoding', value)
        if status != 204:
            self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)


def start(stack, context=None):
    server = stack.enter_context(PeerServer((LOOP, 0), WirePeer))
    server.events = []
    server.errors = []
    server.clean_closes = 0
    if context:
        server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    stack.callback(thread.join)
    stack.callback(server.shutdown)
    return server


def check(server):
    paths = ['raw', 'default', 'caller', 'unknown', 'unknown', 'multi', 'multi', 'repeated', 'repeated',
             'plain', 'identity', 'status-200', 'status-204', 'status-205', 'status-304']
    expected = []
    for path in paths:
        offer = {'raw': [], 'caller': ['identity, gzip;q=0.5']}.get(path, ['gzip'])
        expected.append(('HEAD' if path == 'status-200' else 'GET', path, offer))
    for path in ['crc', 'short', 'ratio'] + ([] if isinstance(server.socket, ssl.SSLSocket) else ['wide']):
        expected.extend([('GET', path, ['gzip']), ('GET', 'plain', [])])
    expected.append(('GET', 'large', ['gzip']))
    if server.events != expected or server.errors:
        raise AssertionError((server.events, server.errors))


def main(binary):
    work = Path(os.environ['OROS_TLS_TEST_MATERIAL'])
    (work / 'member.gz').write_bytes(MEMBER)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(work / 'leaf.pem', work / 'leaf.key')
    with ExitStack() as stack:
        plain = start(stack)
        secure = start(stack, context)
        env = dict(os.environ, OROS_GZIP_HTTP=f'http://{LOOP}:{plain.server_port}',
                   OROS_GZIP_HTTPS=f'https://{LOOP}:{secure.server_port}')
        subprocess.run([binary, '--filter=gzipWireMetadataCodingAndIncrementalLimitsOnBothRoutes',
                        '--no-progress', '--no-color', '--timeout-each=55s'], env=env, check=True, timeout=65)
    check(plain)
    check(secure)
    if secure.clean_closes != 1:
        raise AssertionError('missing TLS close_notify exchange')
    print(f'PASS gzip HTTP={len(plain.events)} HTTPS={len(secure.events)} metadata coding bodyless failure abandon incremental')


if __name__ == '__main__':
    main(sys.argv[1])
