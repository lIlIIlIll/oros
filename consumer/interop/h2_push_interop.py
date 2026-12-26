#!/usr/bin/env python3
"""Observe explicit server push, or its refusal, with independent hyper-h2."""
import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (
    ConnectionTerminated, DataReceived, PushedStreamReceived, RemoteSettingsChanged,
    RequestReceived, ResponseReceived, StreamEnded, StreamReset,
)
from h2.settings import SettingCodes


def get(authority, path):
    return [(':method', 'GET'), (':scheme', 'http'), (':authority', authority), (':path', path)]


def exchange(tcp, port, enabled):
    authority = f'127.0.0.1:{port}'
    h2 = H2Connection(config=H2Configuration(client_side=True, header_encoding='ascii'))
    h2.initiate_connection()
    h2.update_settings({SettingCodes.ENABLE_PUSH: int(enabled)})
    h2.send_headers(1, get(authority, '/parent' if enabled else '/disabled'), end_stream=True)
    tcp.sendall(h2.data_to_send())
    heads, ended, bodies = {}, set(), {}
    promised = goaway = False
    while data := tcp.recv(16384):
        assert not goaway, 'frame arrived after graceful GOAWAY'
        for event in h2.receive_data(data):
            if isinstance(event, PushedStreamReceived):
                assert enabled and not promised and event.parent_stream_id == 1 and event.pushed_stream_id == 2, event
                assert dict(event.headers) == dict(get(authority, '/pushed') + [('x-push', '1')]), event.headers
                promised = True
                h2.send_headers(3, get(authority, '/sibling'), end_stream=True)
            elif isinstance(event, ResponseReceived):
                assert event.stream_id not in heads
                if event.stream_id == 2:
                    assert promised and ended >= {1, 3}, 'push started before parent and sibling completed'
                heads[event.stream_id] = dict(event.headers)[':status']
            elif isinstance(event, DataReceived):
                bodies.setdefault(event.stream_id, bytearray()).extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamEnded):
                ended.add(event.stream_id)
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and event.last_stream_id == (3 if enabled else 1), event
                goaway = True
            elif isinstance(event, StreamReset):
                raise AssertionError(f'unexpected reset: {event}')
        pending = h2.data_to_send()
        if pending:
            tcp.sendall(pending)
    assert goaway
    if enabled:
        assert promised and ended == {1, 2, 3} and heads == {1: '200', 2: '200', 3: '204'}, (heads, ended)
        assert bodies == {1: b'parent', 2: b'\xff\x00'}, bodies
    else:
        assert not promised and ended == {1} and heads == {1: '204'} and not bodies


def main(binary):
    for enabled in (False, True):
        with subprocess.Popen([binary, 'push-server'], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                port = int(child.stdout.readline())
                with socket.create_connection(('127.0.0.1', port), timeout=10) as tcp:
                    exchange(tcp, port, enabled)
                _, stderr = child.communicate(timeout=10)
                assert child.returncode == 0, stderr
            finally:
                if child.poll() is None:
                    child.kill()
        outcome = 'PUSH_PROMISE, independent parent and sibling completion, exact pushed body' if enabled else 'no promise'
        print(f'PASS main h2c_push_{int(enabled)}: {outcome}; GOAWAY and TCP EOF', flush=True)


def serve_push(tcp, port):
    authority = f'127.0.0.1:{port}'
    server = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    server.initiate_connection()
    tcp.sendall(server.data_to_send())
    advertised = False
    resets = []
    requests = set()
    goaway = False
    while data := tcp.recv(16384):
        assert not goaway
        for event in server.receive_data(data):
            if isinstance(event, RemoteSettingsChanged) and SettingCodes.ENABLE_PUSH in event.changed_settings:
                advertised = event.changed_settings[SettingCodes.ENABLE_PUSH].new_value == 1
            elif isinstance(event, RequestReceived):
                path = dict(event.headers)[':path']
                assert advertised and path not in requests
                requests.add(path)
                if path == '/parent':
                    server.push_stream(event.stream_id, 2, get(authority, '/reject'))
                    server.push_stream(event.stream_id, 4, get(authority, '/pushed'))
                    server.send_headers(event.stream_id, [(':status', '200')])
                    server.send_data(event.stream_id, b'parent', end_stream=True)
                    server.send_headers(4, [(':status', '200'), ('content-length', '2')])
                    server.send_data(4, b'\xff\x00', end_stream=True)
                else:
                    assert path == '/sibling', path
                    server.send_headers(event.stream_id, [(':status', '204')], end_stream=True)
            elif isinstance(event, StreamReset):
                resets.append((event.stream_id, event.error_code))
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and event.last_stream_id == 4, event
                goaway = True
        pending = server.data_to_send()
        if pending:
            tcp.sendall(pending)
    assert goaway and requests == {'/parent', '/sibling'} and resets == [(2, 8)], (goaway, requests, resets)


def receive(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(10)
        port = listener.getsockname()[1]
        with subprocess.Popen([binary, 'push', str(port)], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                tcp, _ = listener.accept()
                with tcp:
                    tcp.settimeout(10)
                    serve_push(tcp, port)
                stdout, stderr = child.communicate(timeout=10)
                assert child.returncode == 0 and stdout == b'PASS h2c received Push\n', (stdout, stderr)
            finally:
                if child.poll() is None:
                    child.kill()
    print('PASS main h2c_push_client: opt-in SETTINGS, only the declined child reset, retained binary response, sibling and TCP EOF')


if __name__ == '__main__':
    if sys.flags.optimize:
        raise SystemExit('interop assertions require PYTHONOPTIMIZE disabled')
    main(sys.argv[1])
    receive(sys.argv[1])
