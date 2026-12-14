"""Independent RFC 6455 server for the opt-in Oros HTTP/1.1 client."""
import base64
import hashlib
import socket
import subprocess
import sys
from http.client import parse_headers


def read_frame(stream, opcode, expected):
    assert stream.read(2) == bytes((0x80 | opcode, 0x80 | len(expected)))
    mask = stream.read(4)
    wire = stream.read(len(expected))
    assert len(mask) == 4 and len(wire) == len(expected)
    assert bytes(b ^ mask[i % 4] for i, b in enumerate(wire)) == expected


def upgrade(binary, forward=False, explicit_default=False):
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0)); listener.listen(); listener.settimeout(9)
        port = listener.getsockname()[1]
        authority = 'ws-origin.example.test' if forward else f'127.0.0.1:{port}'
        url = f'ws://{authority}/chat?room=1'
        target_path = '/chat?room=1'
        if explicit_default:
            assert forward
            target_path = '/a%2Fb?q=%23'
            url = f'ws://WS-Origin.example.test:00080{target_path}'
            authority = 'ws-origin.example.test:80'
        argv = [binary, url]
        if forward:
            argv.append(f'http://127.0.0.1:{port}')
        with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
            try:
                conn, _ = listener.accept()
                with conn, conn.makefile('rb') as stream:
                    conn.settimeout(8)
                    target = f'http://{authority}{target_path}' if forward else target_path
                    assert stream.readline(1024) == f'GET {target} HTTP/1.1\r\n'.encode('ascii')
                    headers = parse_headers(stream)
                    assert headers.get_all('Host') == [authority] and not headers.get_all('Proxy-Authorization')
                    assert headers['Connection'].lower() == 'upgrade' and headers['Upgrade'].lower() == 'websocket'
                    assert headers['Sec-WebSocket-Version'] == '13' and headers['Sec-WebSocket-Protocol'] == 'chat'
                    key, = headers.get_all('Sec-WebSocket-Key')
                    nonce = base64.b64decode(key, validate=True)
                    assert len(nonce) == 16 and base64.b64encode(nonce).decode() == key
                    accept = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode('ascii')).digest())
                    conn.sendall(b'HTTP/1.1 101 Switching Protocols\r\nConnection: keep-alive, UpGrAdE\r\nUpgrade: WebSocket\r\n'
                                 b'Sec-WebSocket-Protocol: chat\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n\x01\x01\xe2\x89\x04ping')
                    read_frame(stream, 10, b'ping')
                    conn.sendall(b'\x80\x02\x82\xac')
                    read_frame(stream, 1, '€'.encode()); read_frame(stream, 2, bytes([0,255,42]))
                    conn.sendall(b'\x88\x02\x03\xe8')
                    read_frame(stream, 8, b'\x03\xe8')
                    assert stream.read(1) == b'', 'upgraded connection not retired after close handshake'
                out, err = client.communicate(timeout=9)
                assert (client.returncode, out) == (0, b'PASS websocket-loopback\n'), err[-900:]
            finally:
                if client.poll() is None:
                    client.kill()
    variant = 'HTTP1_explicit_default' if explicit_default else ('HTTP1_forward' if forward else 'HTTP1')
    print(f'PASS upgrade {variant}: real TCP; provider nonce and RFC accept; mixed-case Upgrade and subprotocol; '
          'fragmented UTF-8, interleaved Ping/masked Pong, text and binary; masked Close 1000 and TCP EOF')


if __name__ == '__main__':
    upgrade(sys.argv[1])
    upgrade(sys.argv[1], forward=True)
    upgrade(sys.argv[1], forward=True, explicit_default=True)
