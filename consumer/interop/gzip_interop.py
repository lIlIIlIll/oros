"""Real HTTP/1.1 peer for the optional Oros gzip client. Python standard library only."""
import base64
import gzip
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import subprocess
import sys
from threading import Thread


PAYLOAD = gzip.compress(b'Oros-', mtime=0) + gzip.compress(b'wire', mtime=0)
# Exact fixture from Wirestack src/gzip/native_support_test.cj at d496a242 (Apache-2.0).
MEMBER_PAIR = 2 * base64.b64decode('H4sIAAAAAAAC/8tIzcnJV0ivyiwAABlq0t8KAAAA')


class PeerServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        # A client that rejects or abandons a representation aborts that socket.
        error = sys.exc_info()[1]
        if not isinstance(error, (ConnectionResetError, BrokenPipeError)):
            self.errors.append(type(error).__name__)


class Peer(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = self.path[1:]
        self.server.events.append((path, self.client_address, self.headers.get_all('accept-encoding', [])))
        self.send_response(204 if path == 'empty' else 200)
        body = PAYLOAD
        coding = ['GZiP']
        chunked = path in ('chunked', 'truncated')
        if path in ('identity', 'next'):
            coding, body = ['identity'], b'plain' if path == 'identity' else b'next'
        elif path in ('head', 'empty', 'unknown', 'pass', 'duplicate', 'layered'):
            coding = {'duplicate': ['gzip', 'gzip'], 'layered': ['gzip, identity']}.get(path, ['other'])
            body = b'' if path in ('head', 'empty') else b'opaque'
        elif path in ('members-default', 'members-exact'):
            body = MEMBER_PAIR
        elif path == 'bad-crc':
            body = body[:-8] + bytes([body[-8] ^ 1]) + body[-7:]
        for value in coding:
            self.send_header('Content-Encoding', value)
        for header in ('Content-MD5', 'Content-Digest', 'Digest', 'ETag', 'X-Seen'):
            self.send_header(header, 'yes')
        if chunked:
            self.send_header('Transfer-Encoding', 'chunked')
            self.send_header('Trailer', 'X-Final')
        elif path != 'empty':
            self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if chunked:
            self.wfile.write(b'%x\r\n' % len(body) + body + b'\r\n')
            if path == 'chunked':
                self.wfile.write(b'0\r\nX-Final: done\r\n\r\n')
            else:
                self.close_connection = True
        elif body:
            self.wfile.write(body)


def main(executable):
    with PeerServer(('127.0.0.1', 0), Peer) as server:
        server.errors = []
        server.events = []
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = subprocess.run([executable, '--gzip-interop', f'http://127.0.0.1:{server.server_port}'],
                                    capture_output=True, timeout=40, check=False)
            if result.returncode or b'PASS http-gzip ' not in result.stdout or result.stdout.splitlines().count(
                    b'PASS http-gzip-members default=MemberLimit:10 exact=2:60:20 verified-eof=1') != 1:
                raise RuntimeError((result.stdout + result.stderr).decode(errors='replace'))
        finally:
            server.shutdown()
            thread.join()
        assert not server.errors, server.errors
        paths = ('raw fixed chunked identity head empty members-default members-exact unknown duplicate layered '
                 'pass bad-crc truncated cancel abandon next').split()
        assert [path for path, _, _ in server.events] == paths
        for path, _, offer in server.events:
            assert offer == {'raw': [], 'identity': ['identity']}.get(path, ['gzip']), (path, offer)
        sockets = {path: peer for path, peer, _ in server.events}
        assert len({sockets[path] for path in paths[:7]}) == 1
        assert sockets['members-exact'] == sockets['unknown']
        assert sockets['pass'] == sockets['bad-crc']
        for previous, following in [('members-default', 'members-exact'), ('unknown', 'duplicate'),
                                    ('duplicate', 'layered'), ('layered', 'pass'), ('bad-crc', 'truncated'),
                                    ('truncated', 'cancel'), ('cancel', 'abandon'), ('abandon', 'next')]:
            assert sockets[previous] != sockets[following], (previous, following)
        print(result.stdout.decode().strip())
        print('PASS independent-gzip-peer requests=17 negotiated=15 original-offer=1 plain=1')


if __name__ == '__main__':
    main(sys.argv[1])
