#!/usr/bin/env python3
"""Exercise Oros RFC 8441 server over Linux TCP without a TLS or crypto provider."""
import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, DataReceived, RemoteSettingsChanged, RequestReceived, ResponseReceived
from h2.events import StreamEnded, StreamReset
from h2.settings import SettingCodes, Settings

from http_interop import application, expect_exit


MASK = bytes.fromhex('10203040')


def masked(opcode, payload):
    encoded = bytes(byte ^ MASK[index % len(MASK)] for index, byte in enumerate(payload))
    return bytes([0x80 | opcode, 0x80 | len(payload)]) + MASK + encoded


def connect_head(authority, version):
    return [(':method', 'CONNECT'), (':protocol', 'websocket'), (':scheme', 'http'),
            (':authority', authority), (':path', '/chat'), ('sec-websocket-version', version),
            ('sec-websocket-protocol', 'other, chat'), ('sec-websocket-extensions', 'example; flag="abc"')]


class Peer:
    def __init__(self, port):
        self.authority = f'127.0.0.1:{port}'
        self.h2 = H2Connection(config=H2Configuration(client_side=True, header_encoding='ascii'))
        self.enabled = False
        self.ended = set()
        self.heads = {}
        self.data = {3: bytearray(), 5: bytearray()}
        self.goaway = None
        self.h2.initiate_connection()

    def receive(self, event):
        if isinstance(event, RemoteSettingsChanged) and not self.enabled:
            setting = event.changed_settings.get(SettingCodes.ENABLE_CONNECT_PROTOCOL)
            if setting and setting.new_value == 1:
                self.enabled = True
                self.h2.send_headers(1, connect_head(self.authority, '12'))
        elif isinstance(event, ResponseReceived):
            self.response(event.stream_id, dict(event.headers))
        elif isinstance(event, DataReceived):
            self.data[event.stream_id].extend(event.data)
            self.h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
        elif isinstance(event, StreamEnded):
            self.stream_end(event.stream_id)
        elif isinstance(event, StreamReset):
            raise AssertionError(f'unexpected RST_STREAM: {event}')
        elif isinstance(event, ConnectionTerminated):
            assert event.error_code == 0 and event.last_stream_id == 5, event
            self.goaway = event

    def response(self, stream, fields):
        assert stream not in self.heads, fields
        self.heads[stream] = fields
        if stream == 1:
            assert fields[':status'] == '400', fields
            self.h2.end_stream(1)
            self.h2.send_headers(3, connect_head(self.authority, '13'))
        elif stream == 3:
            assert fields == {':status': '200', 'sec-websocket-protocol': 'chat'}, fields
            ping = masked(9, b'x')
            self.h2.send_data(3, ping[:1])
            self.h2.send_data(3, ping[1:] + masked(2, b'\x00\xff'))
            self.h2.send_headers(5, [(':method', 'GET'), (':scheme', 'http'), (':authority', self.authority),
                                     (':path', '/sibling')], end_stream=True)
        elif stream == 5:
            assert fields[':status'] == '200', fields
        else:
            raise AssertionError((stream, fields))

    def stream_end(self, stream):
        assert stream not in self.ended, stream
        self.ended.add(stream)
        if stream == 5:
            assert 3 not in self.ended and self.data[5] == b'ok', self.data
            assert self.data[3] == b'\x8a\x01x\x82\x02\xff\x00', self.data
            self.h2.send_data(3, masked(8, b'\x03\xe8'), end_stream=True)

    def exchange(self, tcp):
        tcp.sendall(self.h2.data_to_send())
        while data := tcp.recv(16384):
            assert self.goaway is None, 'data followed GOAWAY'
            for event in self.h2.receive_data(data):
                self.receive(event)
            pending = self.h2.data_to_send()
            if pending:
                tcp.sendall(pending)
        assert self.enabled and self.ended == {1, 3, 5} and self.goaway is not None
        assert self.data[3] == b'\x8a\x01x\x82\x02\xff\x00\x88\x02\x03\xe8', self.data


def main(binary):
    with subprocess.Popen([binary, 'websocket-server'], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            port = int(child.stdout.readline())
            with socket.create_connection(('127.0.0.1', port), timeout=10) as tcp:
                Peer(port).exchange(tcp)
            _, err = child.communicate(timeout=10)
            assert child.returncode == 0, err
        finally:
            if child.poll() is None:
                child.kill()
    print('PASS main h2c_websocket: refused version, masked Ping and binary, sibling during session, Close and both FINs without reset, GOAWAY then TCP EOF')


def verify_client_authority(tcp):
    peer = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    # The client can open CONNECT as soon as it receives the first SETTINGS frame.
    peer.local_settings = Settings(client=False, initial_values={SettingCodes.ENABLE_CONNECT_PROTOCOL: 1})
    peer.initiate_connection()
    tcp.sendall(peer.data_to_send())
    stream, ended, goaway = None, False, False
    while packet := tcp.recv(16384):
        for event in peer.receive_data(packet):
            if isinstance(event, RequestReceived):
                assert stream is None
                stream = event.stream_id
                assert dict(event.headers) == {
                    ':method': 'CONNECT', ':protocol': 'websocket', ':scheme': 'http',
                    ':authority': '[2001:0db8:0:0::0001]:80', ':path': '/path?', 'sec-websocket-version': '13'}
                peer.send_headers(stream, [(':status', '403'), ('content-length', '6')])
                peer.send_data(stream, b'denied', end_stream=True)
            elif isinstance(event, StreamEnded):
                assert event.stream_id == stream and not ended
                ended = True
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and ended and not goaway
                goaway = True
            elif isinstance(event, DataReceived):
                assert event.stream_id == stream and not event.data
            else:
                assert not isinstance(event, StreamReset), event
        if pending := peer.data_to_send():
            tcp.sendall(pending)
    assert stream is not None and ended and goaway


def exercise_client_authority(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        with application(binary, 'websocket-authority', str(listener.getsockname()[1])) as child:
            tcp, _ = listener.accept()
            with tcp:
                tcp.settimeout(8)
                verify_client_authority(tcp)
            expect_exit(child, b'PASS h2c websocket authority')
    print('PASS exercise_client_authority h2c: exact IPv6 authority with explicit default, empty query, refusal body and FINs')


if __name__ == '__main__':
    if sys.flags.optimize:
        raise SystemExit('interop assertions require PYTHONOPTIMIZE disabled')
    main(sys.argv[1])
    exercise_client_authority(sys.argv[1])
