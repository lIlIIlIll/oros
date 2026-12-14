#!/usr/bin/env python3
"""Independent TLS + HTTP/2 peer for the D-028 SecurityReplacement slice.

Spawned by ``examples/tls_alpn_loopback/src/h2_client_security_peer_test.cj``:

    python3 h2_client_security_interop.py peer strict <work-dir>

stdout is the control channel; every line is a fact the peer really observed.
Exactly four TCP connections are expected and nothing else is accepted:

1. TLS 1.2, ALPN ``h2``, certificate chained to ``root``. Serves ``/gen1``
   (stream 1), ``/gen1-reuse`` (stream 3, proving the incumbent's own socket was
   reused after an unrelated invalid-DER rejection), and ``/held`` (stream 5):
   response head plus exactly 4096 body bytes, then the peer stops writing and
   waits for the client's terminal. A server-side GOAWAY may arrive; the peer
   then reports how this TLS endpoint actually ended.
2. A TLS 1.3 handshake under the removed trust (client trusts ``root3`` while
   the peer presents a ``root2`` chain): must fail before any HTTP/2 bytes.
3. The same rejected handshake again: the fresh retry control.
4. TLS 1.3, ALPN ``h2``, ``root2`` chain, serving ``/final`` and a clean
   ``close_notify``.

Certificate material comes from the pinned ``tls_native_interop.material``
helper; ``root2``/``root3`` and the ``root2``-signed server certificate are
generated here with the same OpenSSL CLI idiom.
"""
import argparse
import socket
import ssl
import subprocess
import sys
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, RequestReceived, StreamEnded

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tls_native_interop import HOST, LOOP, material  # noqa: E402
from h2_client_publication_interop import frames  # noqa: E402

GEN1_SIZE = 32
HELD_SIZE = 8192
HELD_PREFIX = 4096
FINAL_SIZE = 32


def pattern(step, salt, size):
    return bytes(((index * step + salt) & 0xFF) for index in range(size))


GEN1 = pattern(11, 3, GEN1_SIZE)
HELD = pattern(29, 5, HELD_SIZE)
FINAL = pattern(13, 7, FINAL_SIZE)


def extra_material(work):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, stdin=subprocess.DEVNULL,
                       capture_output=True, check=True)

    for name in ('root2', 'root3'):
        openssl('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                '-keyout', name + '.key', '-out', name + '.pem', '-subj', '/CN=' + name, '-days', '1',
                '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign')
        openssl('x509', '-in', name + '.pem', '-outform', 'der', '-out', name + '.der')
    openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
            '-keyout', 'second.key', '-out', 'second.csr', '-subj', '/CN=test-only-unused')
    (work / 'second.ext').write_text(
        'basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature\n'
        f'extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{HOST}\n')
    openssl('x509', '-req', '-in', 'second.csr', '-CA', 'root2.pem', '-CAkey', 'root2.key',
            '-set_serial', '7', '-days', '1', '-extfile', 'second.ext', '-out', 'second.pem')


class Peer:
    def __init__(self, work):
        self.work = work
        self.listener = socket.create_server((LOOP, 0))
        self.authority = f'{HOST}:{self.listener.getsockname()[1]}'
        self.listener.settimeout(90)
        self.sni = []
        self.gen1 = self._context('server', 'server', ssl.TLSVersion.TLSv1_2)
        self.later = self._context('second', 'second', ssl.TLSVersion.TLSv1_3)

    def _context(self, cert, key, version):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = context.maximum_version = version
        context.load_cert_chain(self.work / (cert + '.pem'), self.work / (key + '.key'))
        context.set_alpn_protocols(['h2'])
        context.set_servername_callback(lambda _sock, name, _ctx: self.sni.append(name))
        return context

    @staticmethod
    def say(line):
        print(line, flush=True)

    def accept(self, context):
        raw, _ = self.listener.accept()
        raw.settimeout(12)
        try:
            return context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
        except BaseException:
            raw.close()
            raise

    def serve_gen1(self):
        with self.accept(self.gen1) as peer:
            assert peer.version() == 'TLSv1.2', peer.version()
            assert peer.selected_alpn_protocol() == 'h2', peer.selected_alpn_protocol()
            assert self.sni == [HOST], self.sni
            wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
            wire.initiate_connection()
            peer.sendall(wire.data_to_send())
            paths = iter(((1, '/gen1'), (3, '/gen1-reuse'), (5, '/held')))
            while expected := next(paths, None):
                self.await_request(peer, wire, *expected)
                self.answer(wire, expected[0])
                peer.sendall(wire.data_to_send())
            self.say('GEN1 same_socket streams=1,3,5')
            self.await_revoked(peer)

    def await_request(self, peer, wire, stream, path):
        while packet := peer.recv(65536):
            for event in wire.receive_data(packet):
                if isinstance(event, RequestReceived):
                    fields = dict(event.headers)
                    assert event.stream_id == stream, (stream, event.stream_id)
                    assert (fields[':method'], fields[':scheme'], fields[':authority'], fields[':path']) == \
                        ('GET', 'https', self.authority, path), fields
                    return
                assert not isinstance(event, ConnectionTerminated), ('premature GOAWAY', path)
        raise AssertionError(f'TLS EOF before request {path}')

    def await_revoked(self, peer):
        goaway = False
        try:
            for kind, stream, data in frames(peer):
                if kind == 7:
                    assert not goaway and stream == 0 and len(data) >= 8 and data[:8] == bytes(8), data
                    goaway = True
                    self.say('OLD goaway no-error last=0')
        except (ssl.SSLEOFError, ConnectionResetError) as error:
            assert goaway, 'old transport ended before GOAWAY'
            self.say(f'OLD terminal=abrupt reason={type(error).__name__}')
            return
        raise AssertionError('the revoked connection ended with a clean TLS alert')

    def answer(self, wire, stream):
        if stream == 1:
            wire.send_headers(1, [(':status', '200'), ('content-length', str(GEN1_SIZE))])
            wire.send_data(1, GEN1, end_stream=True)
        elif stream == 3:
            wire.send_headers(3, [(':status', '200'), ('content-length', str(GEN1_SIZE))])
            wire.send_data(3, GEN1, end_stream=True)
        elif stream == 5:
            wire.send_headers(5, [(':status', '200'), ('content-length', str(HELD_SIZE))])
            wire.send_data(5, HELD[:HELD_PREFIX])
            self.say(f'HELD prefix={HELD_PREFIX} total={HELD_SIZE}')

    def rejected(self, attempt):
        try:
            peer = self.accept(self.later)
        except ssl.SSLError as error:
            self.say(f'REJECT attempt={attempt} tls={type(error).__name__} bytes=0')
            return
        except ConnectionResetError:
            self.say(f'REJECT attempt={attempt} tls=reset bytes=0')
            return
        peer.settimeout(5)
        try:
            assert peer.recv(1) == b'', 'application bytes preceded an accepted handshake'
        except (ssl.SSLError, ConnectionResetError):
            pass
        finally:
            peer.close()
        raise AssertionError('an untrusted certificate chain was accepted')

    def serve_final(self):
        peer = self.accept(self.later)
        assert peer.version() == 'TLSv1.3', peer.version()
        assert peer.selected_alpn_protocol() == 'h2', peer.selected_alpn_protocol()
        assert self.sni[-1] == HOST, self.sni
        with peer:
            wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
            wire.initiate_connection()
            peer.sendall(wire.data_to_send())
            requests = {}
            ended = set()
            while 1 not in requests or 1 not in ended:
                packet = peer.recv(65536)
                assert packet, 'TLS EOF before /final completed'
                for event in wire.receive_data(packet):
                    if isinstance(event, RequestReceived):
                        requests[event.stream_id] = dict(event.headers)
                    elif isinstance(event, StreamEnded):
                        ended.add(event.stream_id)
                    elif isinstance(event, ConnectionTerminated):
                        raise AssertionError('GOAWAY before /final')
            fields = requests[1]
            assert (fields[':method'], fields[':scheme'], fields[':authority'], fields[':path']) == \
                ('GET', 'https', self.authority, '/final'), fields
            wire.send_headers(1, [(':status', '200'), ('content-length', str(FINAL_SIZE))])
            wire.send_data(1, FINAL, end_stream=True)
            peer.sendall(wire.data_to_send())
            while True:
                packet = peer.recv(65536)
                assert packet, 'TLS EOF before close_notify'
                for event in wire.receive_data(packet):
                    if isinstance(event, ConnectionTerminated):
                        try:
                            raw = peer.unwrap()
                            with raw:
                                assert raw.recv(1) == b'', 'application bytes after close_notify'
                            self.say('FINAL close close-notify')
                        except (ssl.SSLEOFError, ConnectionResetError):
                            self.say('FINAL close abrupt')
                            raise AssertionError('the final generation ended without close_notify')
                        return

    def run(self):
        (self.work / 'hosts').write_text(f'{LOOP} {HOST}\n')
        self.say(f'PORT {self.listener.getsockname()[1]}')
        self.serve_gen1()
        self.rejected(1)
        self.rejected(2)
        self.serve_final()
        assert self.sni == [HOST] * 4, f'unexpected SNI observations: {self.sni}'
        self.listener.setblocking(False)
        try:
            extra, _ = self.listener.accept()
        except BlockingIOError:
            extra = None
        if extra is not None:
            extra.close()
            raise AssertionError('an unexpected fifth TCP connection reached the peer')
        self.say('PEER PASS accepts=4 gen1_terminal=abrupt rejects=2 final=close-notify')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['peer'])
    parser.add_argument('mode', choices=['strict'])
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    if not args.work.is_dir():
        raise SystemExit(f'peer work directory is missing: {args.work}')
    if not __debug__:
        raise SystemExit('peer assertions must be enabled')
    material(args.work, include_ip=False)
    extra_material(args.work)
    Peer(args.work).run()


if __name__ == '__main__':
    main()
