#!/usr/bin/env python3
"""Exercise one real h2c socket with an independent hyper-h2 server (h2 >= 4)."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import selectors
import socket
import subprocess

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (ConnectionTerminated, DataReceived, InformationalResponseReceived, RequestReceived,
                       PingAckReceived, ResponseReceived, SettingsAcknowledged, StreamEnded, StreamReset, WindowUpdated)
from h2.settings import SettingCodes, Settings
from hpack import Decoder, Encoder
from hyperframe.frame import DataFrame, Frame, GoAwayFrame, HeadersFrame, PingFrame, SettingsFrame
from h2_drain_interop import PREFACE, receive_exact


def serve(listener):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(10)
        wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
        wire.initiate_connection()
        peer.sendall(wire.data_to_send())
        paths, ended = {}, set()
        acked = reset_sent = answered = False
        while True:
            data = peer.recv(16384)
            assert data, 'EOF before graceful GOAWAY'
            for event in wire.receive_data(data):
                if isinstance(event, RequestReceived):
                    headers = dict(event.headers)
                    assert headers[':method'] == 'GET' and headers[':scheme'] == 'http'
                    assert headers[':authority'] == f'127.0.0.1:{listener.getsockname()[1]}'
                    paths[event.stream_id] = headers[':path']
                elif isinstance(event, StreamEnded):
                    ended.add(event.stream_id)
                elif isinstance(event, SettingsAcknowledged):
                    acked = True
                elif isinstance(event, ConnectionTerminated):
                    assert answered and acked and event.error_code == 0 and event.last_stream_id == 0, event
                    return
            if ended == {1, 3, 5} and not reset_sent:
                assert paths == {1: '/first', 3: '/reset', 5: '/last'}
                wire.send_headers(5, [(':status', '201')]); wire.send_headers(1, [(':status', '200')])
                wire.send_data(1, b'\x00\x81', pad_length=7); wire.send_data(5, b'\xff\x00')
                wire.reset_stream(3, error_code=8)
                reset_sent = True
            elif 7 in ended and not answered:
                assert reset_sent and paths[7] == '/after-reset'
                wire.send_headers(7, [(':status', '202')])
                wire.send_data(7, b'\xfd\x07', end_stream=True)
                wire.send_data(5, b'\r\n', end_stream=True, pad_length=5)
                wire.send_data(1, b'\x01\xfe', end_stream=True)
                answered = True
            pending = wire.data_to_send()
            if pending:
                peer.sendall(pending)


def serve_rollback(listener):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(8)
        wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
        wire.local_settings = Settings(client=False, initial_values={SettingCodes.MAX_CONCURRENT_STREAMS: 1})
        wire.initiate_connection()
        peer.sendall(wire.data_to_send())
        seen, resets, credit, delayed = [], [], 0, b''
        while True:
            packet = peer.recv(16384)
            assert packet, 'EOF before GOAWAY'
            for event in wire.receive_data(packet):
                if isinstance(event, RequestReceived):
                    paths = {3: '/accepted', 5: '/unread', 7: '/after-close'}
                    assert event.stream_id == [3, 5, 7][len(seen)] and dict(event.headers)[':path'] == paths[event.stream_id]
                    seen.append(event.stream_id)
                elif isinstance(event, StreamReset):
                    resets.append((event.stream_id, event.error_code))
                    assert resets == [(5, 8)]
                elif isinstance(event, WindowUpdated):
                    assert event.stream_id == 0, event
                    credit += event.delta
                elif isinstance(event, StreamEnded):
                    sid = event.stream_id
                    if sid == 3:
                        wire.send_headers(3, [(':status', '200')])
                        wire.send_data(3, b'\xab\xcd', end_stream=True)
                    elif sid == 5:
                        wire.send_headers(5, [(':status', '200')])
                        wire.send_data(5, b'ABC')
                        peer.sendall(wire.data_to_send())
                        # These bytes were queued before the peer observed RST. Deliver
                        # them after the successor arrives, without reopening stream 5.
                        wire.send_data(5, b'X' * 16376, pad_length=7)
                        wire.send_data(5, b'Y' * 16384)
                        delayed = wire.data_to_send()
                    else:
                        assert sid == 7 and delayed and resets == [(5, 8)]
                        peer.sendall(delayed)
                        wire.send_headers(7, [(':status', '202')])
                        wire.send_data(7, b'\xef', end_stream=True)
                elif isinstance(event, ConnectionTerminated):
                    assert seen == [3, 5, 7] and resets == [(5, 8)] and credit == 2 + 3 + 32768 + 1, (seen, resets, credit)
                    assert event.error_code == 0 and event.last_stream_id == 0
                    return
            pending = wire.data_to_send()
            if pending:
                peer.sendall(pending)


def serve_window(listener):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(8)
        wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
        wire.local_settings = Settings(client=False, initial_values={SettingCodes.INITIAL_WINDOW_SIZE: 1})
        wire.initiate_connection()
        peer.sendall(wire.data_to_send())
        chunks = {1: [], 3: []}
        acked = sibling_done = granted = False
        ended = set()
        while True:
            packet = peer.recv(16384)
            assert packet, 'EOF before GOAWAY'
            for event in wire.receive_data(packet):
                if isinstance(event, RequestReceived):
                    assert dict(event.headers)[':path'] == {1: '/slow', 3: '/sibling'}[event.stream_id]
                elif isinstance(event, DataReceived) and event.data:
                    sid = event.stream_id
                    chunks[sid].append(event.data)
                    if sid == 1 and len(chunks[1]) == 1:
                        assert event.data == b'A'
                        wire.ping(b'zerowind')
                    elif sid == 1:
                        assert granted
                        if len(chunks[1]) == 2:
                            assert event.data == b'BC'
                            wire.increment_flow_control_window(1, stream_id=1)
                elif isinstance(event, PingAckReceived):
                    assert event.ping_data == b'zerowind'
                    acked = True
                elif isinstance(event, StreamEnded):
                    sid = event.stream_id
                    ended.add(sid)
                    if sid == 3:
                        assert chunks[3] == [b'S']
                        sibling_done = True
                        wire.send_headers(3, [(':status', '200')])
                        wire.send_data(3, b'\xfa', end_stream=True)
                    else:
                        assert chunks[1] == [b'A', b'BC', b'D']
                        wire.send_headers(1, [(':status', '204')], end_stream=True)
                elif isinstance(event, ConnectionTerminated):
                    assert ended == {1, 3} and event.error_code == 0
                    return
            if acked and sibling_done and not granted:
                assert chunks[1] == [b'A']
                wire.increment_flow_control_window(2, stream_id=1)
                granted = True
            if pending := wire.data_to_send():
                peer.sendall(pending)


def client(binary):
    with subprocess.Popen([binary, 'server'], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as server:
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                assert selector.select(10), 'Oros listener not ready'
                port = int(server.stdout.readline())
            with socket.create_connection(('127.0.0.1', port), timeout=10) as peer:
                wire = H2Connection(config=H2Configuration(client_side=True, header_encoding='ascii'))
                wire.initiate_connection()
                def request(stream, path, end=True):
                    wire.send_headers(stream, [(':method', 'GET'), (':scheme', 'http'),
                                               (':authority', f'127.0.0.1:{port}'), (':path', path)], end_stream=end)
                request(1, '/reset', False)
                wire.send_headers(1, [('x-final', 'complete')], end_stream=True)
                request(3, '/binary')
                peer.sendall(wire.data_to_send())
                statuses, ended, data, interim = {}, set(), bytearray(), []
                reset = acked = sent = done = False
                while not done:
                    packet = peer.recv(16384)
                    assert packet, 'server EOF before GOAWAY'
                    for event in wire.receive_data(packet):
                        if isinstance(event, InformationalResponseReceived):
                            interim.append((event.stream_id, dict(event.headers)[':status']))
                        elif isinstance(event, ResponseReceived):
                            fields = dict(event.headers)
                            statuses[event.stream_id] = fields[':status']
                            if event.stream_id == 3:
                                assert fields['x-order'] == 'second'
                        elif isinstance(event, DataReceived):
                            assert event.stream_id == 3
                            data.extend(event.data)
                        elif isinstance(event, StreamEnded):
                            ended.add(event.stream_id)
                        elif isinstance(event, StreamReset):
                            assert event.stream_id == 1 and event.error_code == 8 and not reset
                            reset = True
                        elif isinstance(event, SettingsAcknowledged):
                            acked = True
                        elif isinstance(event, ConnectionTerminated):
                            assert event.error_code == 0 and event.last_stream_id == 5
                            done = True
                    if reset and 3 in ended and not sent:
                        request(5, '/after')
                        sent = True
                    pending = wire.data_to_send()
                    if pending:
                        peer.sendall(pending)
                assert acked and sent and statuses == {3: '200', 5: '204'} and ended == {3, 5}
                assert interim == [(3, '103')] and data == b'\x00\xfe'
            assert server.wait(timeout=10) == 0, server.stderr.read()[-1000:]
        finally:
            if server.poll() is None:
                server.kill()
                server.wait()
    print('PASS h2c server: ordered acceptance 1/3, 103 and binary DATA on 3, RST 1, request 5, GOAWAY last=5')


def frame_on(peer):
    header = receive_exact(peer, 9, first=True)
    if header is None:
        return None
    frame, size = Frame.parse_frame_header(memoryview(header))
    frame.parse_body(memoryview(receive_exact(peer, size)))
    return frame


def sealed_requests(peer, address, running):
    port = address[1]
    encoder, decoder = Encoder(), Decoder()

    def request(stream, path, end=False):
        fields = [(':method', 'POST'), (':scheme', 'http'), (':authority', f'127.0.0.1:{port}'), (':path', path)]
        return HeadersFrame(stream, data=encoder.encode(fields), flags=['END_HEADERS'] + (['END_STREAM'] if end else []))

    if running:
        admitted = DataFrame(1, data=b'!')
        peer.sendall(PREFACE + SettingsFrame(0).serialize() + request(1, '/held').serialize() +
                     request(3, '/pending', end=True).serialize() + admitted.serialize())
    else:
        peer.sendall(PREFACE + SettingsFrame(0).serialize() + request(1, '/must-not-run', end=True).serialize() +
                     PingFrame(0, opaque_data=b'cutoff00').serialize())
    initial = frame_on(peer)
    assert isinstance(initial, SettingsFrame) and 'ACK' not in initial.flags
    cutoff = None
    responses = []
    witnessed = False
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, GoAwayFrame):
            assert cutoff is None and frame.error_code == 0
            cutoff = frame.last_stream_id
            assert cutoff == (3 if running else 0)
            if running:
                # A higher HEADERS block reaches the same socket before the
                # admitted upload ends. A third accept would be observable.
                continued = DataFrame(1, data=b'kept', flags=['END_STREAM'])
                peer.sendall(request(5, '/must-not-run', end=True).serialize() + continued.serialize())
        elif isinstance(frame, PingFrame):
            assert not running and cutoff == 0 and not witnessed
            assert 'ACK' in frame.flags and frame.opaque_data == b'cutoff00'
            witnessed = True
            with socket.create_connection(address, timeout=10):
                pass
        elif isinstance(frame, HeadersFrame):
            assert cutoff == 3 and 'END_STREAM' in frame.flags
            responses.append((frame.stream_id, dict(decoder.decode(frame.data))[':status']))
    assert cutoff == (3 if running else 0)
    assert witnessed != running
    assert responses == ([(1, '204'), (3, '202')] if running else [])


def server_seal(binary, running):
    mode = 'seal-server' if running else 'sealed-server'
    with subprocess.Popen([binary, mode], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as server:
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                assert selector.select(10), 'Oros listener not ready'
                address = ('127.0.0.1', int(server.stdout.readline()))
            with socket.create_connection(address, timeout=10) as peer:
                sealed_requests(peer, address, running)
            assert server.wait(timeout=10) == 0, server.stderr.read()[-1000:]
        finally:
            if server.poll() is None:
                server.kill()
                server.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('consumer', type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(12)
        listener.bind(('127.0.0.1', 0)); listener.listen(1)
        server = pool.submit(serve, listener)
        result = subprocess.run([binary, str(listener.getsockname()[1])], capture_output=True, timeout=12)
        if result.returncode or result.stdout != b'PASS h2c four streams\n':
            raise RuntimeError(f'client exit={result.returncode}: {result.stderr[:1200]!r}')
        server.result(timeout=12)
    print('PASS h2c one TCP; SETTINGS ACK; concurrent streams 1/5; isolated RST 3; new stream 7 before siblings finish; padded DATA; GOAWAY last=0')
    with socket.create_server(('127.0.0.1', 0)) as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(10)
        server = pool.submit(serve_rollback, listener)
        result = subprocess.run([binary, 'rollback', str(listener.getsockname()[1])], capture_output=True, timeout=12)
        assert result.returncode == 0 and result.stdout == b'PASS h2c admission rollback\n', result.stderr[:600]
        server.result(timeout=10)
    print('PASS h2c max-concurrent=1: rollback skips ID 1; unread 3 survives opening 5; one RST 5; padded late DATA; 32774 connection credit; 7 survives')
    with socket.create_server(('127.0.0.1', 0)) as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(10)
        server = pool.submit(serve_window, listener)
        result = subprocess.run([binary, 'window', str(listener.getsockname()[1])], capture_output=True, timeout=12)
        assert result.returncode == 0 and result.stdout == b'PASS h2c window\n', result.stderr[:600]
        server.result(timeout=10)
    print('PASS h2c zero stream window: sibling DATA and PING ACK before grant; resumed DATA prefixes 2+1')
    client(binary)
    server_seal(binary, running=False)
    server_seal(binary, running=True)
    print('PASS h2c server seals: SETTINGS first; GOAWAY 0 excludes actual startup HEADERS before PING ACK; GOAWAY 3 preserves held/queued streams, excludes 5, then EOF')


if __name__ == '__main__':
    main()
