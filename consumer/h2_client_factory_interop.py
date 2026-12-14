#!/usr/bin/env python3
"""Exact two-connection peer for an admitted H2 opening across TLS publication."""
import argparse
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import RequestReceived, StreamEnded

from h2_client_publication_interop import frames
from h2_client_security_interop import Peer, extra_material
from tls_native_interop import HOST, LOOP, material


BODY = b'none'
PREFACE = b'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'


def read_exact(socket, size):
    received = bytearray()
    while len(received) < size:
        part = socket.recv(size - len(received))
        assert part, f'truncated H2 wire: {len(received)} of {size} bytes'
        received.extend(part)
    return bytes(received)


def send_original_response(tls, authority):
    wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    wire.initiate_connection()
    tls.sendall(wire.data_to_send())
    assert read_exact(tls, len(PREFACE)) == PREFACE
    wire.receive_data(PREFACE)
    fields = None
    ended = False
    # Stop parsing at END_STREAM: a coalesced GOAWAY is still in the socket
    # and does not prevent the server from answering the admitted stream.
    while not ended:
        head = read_exact(tls, 9)
        payload = read_exact(tls, int.from_bytes(head[:3], 'big'))
        for event in wire.receive_data(head + payload):
            if isinstance(event, RequestReceived):
                assert fields is None and event.stream_id == 1
                fields = dict(event.headers)
            if isinstance(event, StreamEnded):
                assert event.stream_id == 1
                ended = True
    assert fields is not None
    assert (fields[':method'], fields[':scheme'], fields[':authority'], fields[':path']) == (
        'GET', 'https', authority, '/echo')
    wire.send_headers(1, [(':status', '200'), ('content-length', str(len(BODY)))])
    wire.send_data(1, BODY, end_stream=True)
    tls.sendall(wire.data_to_send())


def serve_graceful(peer, raw):
    with peer.gen1.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
        assert tls.version() == 'TLSv1.2' and tls.selected_alpn_protocol() == 'h2'
        send_original_response(tls, peer.authority)
        terminal = []
        for kind, stream, payload in frames(tls):
            assert (kind, stream) != (3, 1), 'already-started stream was reset'
            if kind == 7:
                assert stream == 0 and payload[:8] == bytes(8)
                terminal.append(kind)
        assert terminal == [7]
        with tls.unwrap() as transport:
            assert transport.recv(1) == b'', 'raw bytes after TLS shutdown'
    peer.say('ORIGINAL graceful tls=TLSv1.2 alpn=h2 body=none terminal=close-notify')


def serve(work, mode):
    peer = Peer(work)
    with peer.listener:
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n')
        peer.say(f'PORT {peer.listener.getsockname()[1]}')
        raw, _ = peer.listener.accept()
        with raw:
            raw.settimeout(8)
            peer.say('ORIGINAL accepted before factory')
            if mode == 'graceful':
                serve_graceful(peer, raw)
            else:
                assert raw.recv(1) == b'', 'revoked opening sent wire data before closing'
                peer.say('ORIGINAL revoked raw-eof tls_bytes=0')
        peer.rejected(1)
        assert peer.sni == [HOST] * (2 if mode == 'graceful' else 1)
        peer.listener.setblocking(False)
        try:
            extra, _ = peer.listener.accept()
        except BlockingIOError:
            pass
        else:
            extra.close()
            raise AssertionError('unexpected extra TCP opening')
        peer.say(f'PEER PASS mode={mode} accepts=2 rejected_http_bytes=0')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['graceful', 'security'])
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    material(args.work, include_ip=False)
    extra_material(args.work)
    serve(args.work, args.mode)


if __name__ == '__main__':
    main()
