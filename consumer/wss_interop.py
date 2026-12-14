"""Authenticated WSS, including the TLS shutdown after the WebSocket Close."""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
from http.client import parse_headers
import socket
import ssl
import subprocess

from tls_native_interop import HOST, LOOP
from websocket_interop import read_frame


def check_rejection(status, out, err, marker):
    public_records = [line for line in err.splitlines() if line.startswith((b'TLS ', b'WSS transport '))]
    assert (status, out, public_records) == (3, b'', [marker]), (status, err[-600:])


def wss(binary, work, version):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = version
    context.set_alpn_protocols(['http/1.1'])
    context.load_cert_chain(work/'server.pem', work/'server.key')
    observed = []
    context.set_servername_callback(lambda _, name, __: observed.append(name))
    cases = [(HOST, 'root', 'ok'), (HOST, 'untrusted', 'trust'), ('other.example.test', 'root', 'name'),
             (HOST, 'root', 'no-alert'), (HOST, 'root', 'deadline'), (HOST, 'root', 'cancel')]
    for name, ca, mode in cases:
        with socket.socket() as listener, ThreadPoolExecutor(1) as pool:
            listener.settimeout(8); listener.bind((LOOP, 0)); listener.listen(1)
            port = listener.getsockname()[1]

            def serve():
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(7)
                    try:
                        peer = context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
                    except (ssl.SSLError, ConnectionResetError):
                        if mode not in ('name', 'trust'): raise
                        return
                    with peer:
                        if mode in ('name', 'trust'):
                            try: assert peer.recv(1) == b'', 'unverified server received application data'
                            except (ssl.SSLError, ConnectionResetError): pass
                            return
                        assert peer.version() == ('TLSv1.3' if version == ssl.TLSVersion.TLSv1_3 else 'TLSv1.2')
                        assert peer.selected_alpn_protocol() == 'http/1.1'
                        with peer.makefile('rb') as stream:
                            assert stream.readline(512) == b'GET /chat?secure=1 HTTP/1.1\r\n'
                            head = parse_headers(stream)
                            assert head['Host'] == f'{name}:{port}' and head['Connection'].lower() == 'upgrade'
                            assert head['Upgrade'].lower() == 'websocket' and head['Sec-WebSocket-Version'] == '13'
                            assert head['Sec-WebSocket-Protocol'] == 'chat'
                            key, = head.get_all('Sec-WebSocket-Key'); nonce = base64.b64decode(key, validate=True)
                            assert len(nonce) == 16 and base64.b64encode(nonce).decode() == key
                            accept = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode('ascii')).digest())
                            peer.sendall(b'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
                                         b'Sec-WebSocket-Protocol: chat\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n\x82\x03\x00\xff*')
                            read_frame(stream, 2, b'\x00\xff*'); peer.sendall(b'\x88\x02\x03\xe8'); read_frame(stream, 8, b'\x03\xe8')
                        if mode == 'ok':
                            peer.unwrap().close()
                        else:
                            assert peer.recv(1) == b'', 'TLS shutdown did not start'
                            with socket.socket(fileno=peer.detach()) as tcp:
                                tcp.settimeout(3)
                                if mode == 'no-alert':
                                    tcp.shutdown(socket.SHUT_WR)
                                elif mode == 'cancel':
                                    client.stdin.write(b'1'); client.stdin.close(); client.stdin = None
                                try:
                                    assert tcp.recv(1) == b'', 'client did not retire the TCP connection'
                                except TimeoutError as error:
                                    raise AssertionError(f'{version.name} {mode}: TCP did not retire after the client sent its alert') from error

            command = 'wss-' + mode if mode in ('deadline', 'cancel') else 'wss'
            with subprocess.Popen([binary, f'wss://{name}:{port}/chat?secure=1', work/f'{ca}.der', work/'hosts', command],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
                try:
                    pool.submit(serve).result(timeout=12)
                    out, err = client.communicate(timeout=3)
                    if mode == 'ok': assert (client.returncode, out) == (0, b'PASS wss\n'), err[-600:]
                    else:
                        marker = {'trust': b'TLS certificate untrusted', 'name': b'TLS identity mismatch',
                                  'no-alert': b'WSS transport TlsErrorCode.PeerClosedWithoutCloseNotify 0',
                                  'deadline': b'WSS transport IOErrorKind.TimedOut 0',
                                  'cancel': b'WSS transport IOErrorKind.Cancelled 0'}[mode]
                        check_rejection(client.returncode, out, err, marker)
                finally:
                    if client.poll() is None: client.kill()
    assert observed == [name for name, _, _ in cases]
    print(f'PASS wss {version.name}: verified SNI, exact HTTP/1.1 ALPN and RFC Upgrade, masked binary and Close; '
          'close_notify verified by unwrap; wrong CA/name no application bytes; typed EOF, deadline and cancellation '
          'after observed client alert', flush=True)
