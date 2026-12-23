#!/usr/bin/env python3
"""Real TCP peer for gzip admission, CPU expiry and bounded upload recovery."""
import gzip
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import subprocess
import sys
from threading import Thread

from tls_provider_material import LOOP


class BudgetPeer(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.events.append((self.command, self.path))
        assert self.headers.get_all('Accept-Encoding') == ['gzip']
        body = gzip.compress(b'a' * 1048576, mtime=0)
        if self.path == '/stall':
            self.wfile.write(b'HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n' +
                             f'Content-Length: {len(body)}\r\n\r\n'.encode() + body[:10])
            assert self.connection.recv(1) == b''
            self.close_connection = True
        else:
            assert self.path == '/large'
            self.reply(body, True)

    def do_POST(self):
        self.server.events.append((self.command, self.path))
        assert self.path == '/recover'
        assert self.headers.get_all('Transfer-Encoding') == ['chunked']
        assert 'Content-Length' not in self.headers
        assert self.rfile.read(12) == b'2\r\nok\r\n0\r\n\r\n'
        self.reply(b'ok', False)

    def reply(self, body, encoded):
        head = b'HTTP/1.1 200 OK\r\nConnection: close\r\n'
        if encoded:
            head += b'Content-Encoding: gzip\r\n'
        self.wfile.write(head + f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
        self.close_connection = True


class BoundedServer(HTTPServer):
    def get_request(self):
        peer, address = super().get_request()
        peer.settimeout(5)
        return peer, address

    def handle_error(self, request, client_address):
        self.errors.append(sys.exc_info()[1])


def exercise(binary, name, expected):
    with BoundedServer((LOOP, 0), BudgetPeer) as server:
        server.events = []
        server.errors = []
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, OROS_BUDGET_URL=f'http://{LOOP}:{server.server_port}')
            subprocess.run([binary, '--filter=' + name, '--no-progress', '--no-color', '--timeout-each=20s'],
                           env=env, check=True, timeout=28)
        finally:
            server.shutdown()
            worker.join()
        assert not server.errors and server.events == expected, (server.errors, server.events)
        print(f'PASS {name} requests={len(expected)} forbidden=0', flush=True)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('expected enabled assertions and a test binary')
    recovery = [('POST', '/recover')]
    exercise(sys.argv[1], 'callerAndWrapperShareTheEarlierAdmissionDeadline', recovery * 3)
    exercise(sys.argv[1], 'networkReadSharesTheOriginalGzipDeadline', [('GET', '/stall')] + recovery)
    exercise(sys.argv[1], 'decoderSpendsOnlyTheBudgetLeftAfterAdmission', [('GET', '/large')] + recovery)
