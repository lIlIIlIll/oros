#!/usr/bin/env python3
"""Independent hyper-h2 consumer of the Oros SSE writer on one TCP connection."""
import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.errors import ErrorCodes
from h2.events import ConnectionTerminated, DataReceived, ResponseReceived, StreamEnded, StreamReset

FIRST = b'event: message\nid: a\ndata: one\n\n'
SECOND = b'event: message\nid: b\ndata: two\n\n'


def request(h2, stream, port, path, method='GET'):
    h2.send_headers(stream, [(':method', method), (':scheme', 'http'),
                            (':authority', f'127.0.0.1:{port}'), (':path', path)], end_stream=True)


def consume(tcp, port, reset):
    h2 = H2Connection(config=H2Configuration(client_side=True, header_encoding='ascii'))
    h2.initiate_connection()
    request(h2, 1, port, '/events')
    tcp.sendall(h2.data_to_send())
    started = goaway = False
    heads, ended = {}, set()
    body = bytearray()
    while data := tcp.recv(16384):
        assert not goaway
        for event in h2.receive_data(data):
            if isinstance(event, ResponseReceived):
                heads[event.stream_id] = dict(event.headers)
            elif isinstance(event, DataReceived):
                assert event.stream_id == 1, event
                body.extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                if not started and len(body) >= len(FIRST):
                    assert body == FIRST and not ended
                    started = True
                    if reset:
                        h2.reset_stream(1, error_code=ErrorCodes.CANCEL)
                    request(h2, 3, port, '/sibling')
                    if not reset:
                        request(h2, 5, port, '/head', method='HEAD')
                if len(body) > len(FIRST):
                    assert ended >= {3, 5}, 'second event arrived before sibling and HEAD ended'
            elif isinstance(event, StreamEnded):
                ended.add(event.stream_id)
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and event.last_stream_id == (3 if reset else 5), event
                goaway = True
            elif isinstance(event, StreamReset):
                raise AssertionError(f'unexpected RST_STREAM: {event}')
        pending = h2.data_to_send()
        if pending:
            tcp.sendall(pending)
    assert started and goaway and ended == ({3} if reset else {1, 3, 5})
    expected = {1: {':status': '200', 'content-type': 'text/event-stream'}, 3: {':status': '204'}}
    if not reset:
        expected[5] = {':status': '200', 'content-type': 'text/event-stream'}
    assert heads == expected, heads
    assert body == (FIRST if reset else FIRST + SECOND), body


def run(binary, reset):
    with subprocess.Popen([binary, 'server-reset' if reset else 'server'],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            port = int(child.stdout.readline())
            with socket.create_connection(('127.0.0.1', port), timeout=12) as tcp:
                consume(tcp, port, reset)
            stdout, stderr = child.communicate(timeout=10)
            assert child.returncode == 0, stderr
            expected = f'reset=BrokenPipe body={len(FIRST)} writerClosed=1\n'.encode() if reset else b''
            assert stdout == expected, stdout
        finally:
            if child.poll() is None:
                child.kill()


def main(binary):
    run(binary, False)
    run(binary, True)
    print(f'PASS h2c SSE peer reset: cancel after {len(FIRST)} bytes; same TCP sibling, typed progress, GOAWAY, EOF')
    print('PASS h2c SSE writer: exact two-event bytes; sibling and HEAD end between events without DATA; END_STREAM, GOAWAY, EOF')


if __name__ == '__main__':
    if sys.flags.optimize:
        raise SystemExit('interop assertions require PYTHONOPTIMIZE disabled')
    main(sys.argv[1])
