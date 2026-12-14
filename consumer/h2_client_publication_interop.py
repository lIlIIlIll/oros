#!/usr/bin/env python3
"""Independent TLS + HTTP/2 peer for client-side TLS generation publication (D-028).

Run by ``examples/tls_alpn_loopback/src/h2_client_publication_peer_test.cj`` as a
real child process over pipes:

    python3 h2_client_publication_interop.py peer <strict|adaptive> <work-dir>

stdout is the control channel: one line per event the peer really observed, and
the client advances only on those lines. The peer is Python's own ``ssl`` plus
``hyper-h2`` on loopback TCP; nothing on the client side is scripted.

Facts this fixture asserts:

* the first accepted TCP connection negotiates TLS 1.2 with SNI and ALPN ``h2``;
* a 262144-byte response on stream 1 is delivered in exact DATA frames while a
  sibling stream 3 opened afterwards is answered on that *same* TLS socket;
* at the Graceful publication point the client has read only a prefix of the
  first body and the remainder still has to arrive;
* the replacement request reaches a second TCP connection under a different CA,
  negotiating TLS 1.3 with the same SNI and ALPN;
* the peer receives GOAWAY before releasing the old tail. After receiving the
  client's close_notify it holds the reciprocal alert until permitted.

``hyper-h2`` closes its outbound state when it receives the client's GOAWAY, so
the remainder of the already-admitted stream is framed by this fixture itself
(RFC 9113 DATA/WINDOW_UPDATE/GOAWAY parsing) and stays flow-controlled.
"""
import argparse
import hashlib
import socket
import ssl
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, RequestReceived, StreamEnded

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tls_native_interop import HOST, LOOP, material  # noqa: E402

OLD_SIZE = 262144
PREFIX_SIZE = 4096
SIBLING_SIZE = 32
NEW_SIZE = 4096
MAX_FRAME = 16384


def pattern(step, salt, size):
    return bytes(((index * step + salt) & 0xFF) for index in range(size))


OLD = b''.join(hashlib.sha256(index.to_bytes(4, 'big')).digest()
               for index in range(OLD_SIZE // 32))
SIBLING = pattern(13, 7, SIBLING_SIZE)
NEW = pattern(97, 23, NEW_SIZE)


def data_frame(flags, stream, payload):
    return (len(payload).to_bytes(3, 'big') + bytes([0, flags]) +
            (stream & 0x7FFFFFFF).to_bytes(4, 'big') + payload)


def frames(peer):
    pending = bytearray()
    while packet := peer.recv(65536):
        pending.extend(packet)
        offset = 0
        while len(pending) - offset >= 9:
            length = int.from_bytes(pending[offset:offset + 3], 'big')
            end = offset + 9 + length
            if end > len(pending):
                break
            kind = pending[offset + 3]
            stream = int.from_bytes(pending[offset + 5:offset + 9], 'big') & 0x7FFFFFFF
            yield kind, stream, bytes(pending[offset + 9:end])
            offset = end
        del pending[:offset]
    assert not pending, 'partial HTTP/2 frame before TLS shutdown'


def receive_h2(wire, peer):
    data = peer.recv(65536)
    if not data:
        raise AssertionError('TLS EOF before the expected HTTP/2 event')
    return wire.receive_data(data)


class Peer:
    def __init__(self, work):
        self.work = work
        self.listener = socket.create_server((LOOP, 0))
        self.authority = f'{HOST}:{self.listener.getsockname()[1]}'
        self.listener.settimeout(60)
        self.sni = []
        self.old_close = None
        self.new_close = None
        self.contexts = {
            'old': self._context(ssl.TLSVersion.TLSv1_2, 'old'),
            'new': self._context(ssl.TLSVersion.TLSv1_3, 'new'),
        }

    def _context(self, version, directory):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = context.maximum_version = version
        context.load_cert_chain(self.work / directory / 'server.pem', self.work / directory / 'server.key')
        context.set_alpn_protocols(['h2'])
        context.set_servername_callback(lambda _sock, name, _ctx: self.sni.append(name))
        return context

    @staticmethod
    def say(line):
        print(line, flush=True)

    def accept(self, label, version):
        raw, _ = self.listener.accept()
        raw.settimeout(60)
        peer = self.contexts[label].wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
        assert peer.version() == version, (label, peer.version(), version)
        assert peer.selected_alpn_protocol() == 'h2', (label, peer.selected_alpn_protocol())
        assert self.sni and self.sni[-1] == HOST, (label, self.sni)
        return peer

    @staticmethod
    def classify_close(peer):
        try:
            raw = peer.unwrap()
            with raw:
                assert raw.recv(1) == b'', 'application bytes appeared after close_notify'
            return 'close-notify'
        except (ssl.SSLEOFError, ConnectionResetError):
            return 'abrupt'

    def serve_old(self, peer):
        with peer:
            wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
            wire.initiate_connection()
            peer.sendall(wire.data_to_send())
            requests = {}
            while 1 not in requests:
                for event in receive_h2(wire, peer):
                    if isinstance(event, RequestReceived):
                        requests[event.stream_id] = dict(event.headers)
                    elif isinstance(event, ConnectionTerminated):
                        raise AssertionError('GOAWAY before the first request completed')
            first = requests[1]
            assert (first[':method'], first[':scheme'], first[':authority']) == \
                ('GET', 'https', self.authority), first
            assert first[':path'] == '/old-hold', first[':path']
            wire.send_headers(1, [(':status', '200'), ('content-length', str(OLD_SIZE))])
            wire.send_data(1, OLD[:PREFIX_SIZE])
            peer.sendall(wire.data_to_send())

            while 3 not in requests:
                for event in receive_h2(wire, peer):
                    if isinstance(event, RequestReceived):
                        requests[event.stream_id] = dict(event.headers)
                    elif isinstance(event, ConnectionTerminated):
                        raise AssertionError('GOAWAY before the sibling request completed')
            sibling = requests[3]
            assert sibling[':path'] == '/old-sibling', sibling[':path']
            assert (sibling[':method'], sibling[':scheme'], sibling[':authority']) == \
                ('GET', 'https', self.authority), sibling
            wire.send_headers(3, [(':status', '200'), ('content-length', str(SIBLING_SIZE))])
            wire.send_data(3, SIBLING, end_stream=True)
            peer.sendall(wire.data_to_send())
            incoming = frames(peer)
            self.send_old_tail(peer, wire, incoming)
            try:
                for frame_type, stream, _ in incoming:
                    assert (frame_type, stream) != (3, 1), 'the held response was reset'
            except (ssl.SSLEOFError, ConnectionResetError):
                self.say('OLD close abrupt')
                raise
            # suppress_ragged_eofs=False makes a missing close_notify raise.
            self.say('OLD notify withheld-response=true')
            assert sys.stdin.buffer.readline(3) == b'2\n', 'missing reciprocal shutdown permit'
            self.old_close = self.classify_close(peer)
        self.say('OLD close ' + self.old_close)

    def send_old_tail(self, peer, wire, incoming):
        connection_window = wire.outbound_flow_control_window
        stream_window = wire.local_flow_control_window(1)
        sent = PREFIX_SIZE
        goaway = False
        while sent < OLD_SIZE:
            if goaway and connection_window > 0 and stream_window > 0:
                count = min(MAX_FRAME, connection_window, stream_window, OLD_SIZE - sent)
                end = sent + count
                peer.sendall(data_frame(1 if end == OLD_SIZE else 0, 1, OLD[sent:end]))
                sent = end
                connection_window -= count
                stream_window -= count
                continue
            frame = next(incoming, None)
            assert frame is not None, f'TLS closed before the held body was sent: bytes={sent}'
            kind, stream, payload = frame
            if kind == 8:
                assert len(payload) == 4, 'invalid WINDOW_UPDATE length'
                delta = int.from_bytes(payload, 'big') & 0x7FFFFFFF
                assert delta > 0, 'zero WINDOW_UPDATE increment'
                if stream == 0:
                    connection_window += delta
                elif stream == 1:
                    stream_window += delta
            elif kind == 7:
                assert not goaway and stream == 0 and len(payload) >= 8, 'invalid client GOAWAY'
                assert payload[:8] == bytes(8), ('unexpected client GOAWAY', payload)
                self.say('OLD GOAWAY no-error last=0')
                assert sys.stdin.buffer.readline(3) == b'1\n', 'the held body was not released'
                goaway = True
            elif kind == 3 and stream == 1:
                raise AssertionError('the held response was reset')
        self.say(f'BODY sent={OLD_SIZE}')

    def serve_new(self):
        peer = self.accept('new', 'TLSv1.3')
        with peer:
            wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
            wire.initiate_connection()
            peer.sendall(wire.data_to_send())
            requests = {}
            ended = set()
            while 1 not in requests or 1 not in ended:
                for event in receive_h2(wire, peer):
                    if isinstance(event, RequestReceived):
                        requests[event.stream_id] = dict(event.headers)
                    elif isinstance(event, StreamEnded):
                        ended.add(event.stream_id)
                    elif isinstance(event, ConnectionTerminated):
                        raise AssertionError('GOAWAY before the replacement request completed')
            fields = requests[1]
            assert fields[':path'] == '/new', fields[':path']
            assert (fields[':method'], fields[':scheme'], fields[':authority']) == \
                ('GET', 'https', self.authority), fields
            wire.send_headers(1, [(':status', '200'), ('content-length', str(NEW_SIZE))])
            wire.send_data(1, NEW, end_stream=True)
            peer.sendall(wire.data_to_send())
            while True:
                for event in receive_h2(wire, peer):
                    if isinstance(event, ConnectionTerminated):
                        assert int(event.error_code) == 0, event.error_code
                        self.new_close = self.classify_close(peer)
                        self.say('NEW close ' + self.new_close)
                        return

    def run(self):
        (self.work / 'hosts').write_text(f'{LOOP} {HOST}\n')
        self.say(f'PORT {self.listener.getsockname()[1]}')
        old = self.accept('old', 'TLSv1.2')
        with ThreadPoolExecutor(max_workers=1) as executor:
            old_worker = executor.submit(self.serve_old, old)
            self.serve_new()
            old_worker.result()
        self.listener.setblocking(False)
        try:
            extra, _ = self.listener.accept()
        except BlockingIOError:
            extra = None
        if extra is not None:
            extra.close()
            raise AssertionError('an unexpected third TCP connection reached the peer')
        assert self.old_close == 'close-notify', self.old_close
        assert self.new_close == 'close-notify', self.new_close
        assert self.sni == [HOST, HOST], self.sni
        self.say(f'PEER PASS old=TLSv1.2 new=TLSv1.3 alpn=h2 sni={HOST} '
                 f'old_close={self.old_close} new_close={self.new_close} accepts=2')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['peer'])
    parser.add_argument('mode', choices=['strict', 'adaptive'])
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    if not args.work.is_dir():
        raise SystemExit(f'peer work directory is missing: {args.work}')
    if not __debug__:
        raise SystemExit('peer assertions must be enabled')
    for name in ('old', 'new'):
        directory = args.work / name
        directory.mkdir()
        material(directory, include_ip=False)
    Peer(args.work).run()


if __name__ == '__main__':
    main()
