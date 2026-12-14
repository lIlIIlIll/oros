"""Verify strict H2 retry policy against authenticated TLS and a real CONNECT peer."""
from http.client import parse_headers
from pathlib import Path
import socket
import ssl
import sys
import tempfile

from h2_tls_pool_interop import no_pending, serve_h2
from http_interop import application, expect_exit
from tls_native_interop import HOST, LOOP, material


def proxy_head(tcp, mode):
    expected = f'{HOST}:443'
    with tcp.makefile('rb') as wire:
        assert wire.readline(256) == f'CONNECT {expected} HTTP/1.1\r\n'.encode('ascii')
        fields = parse_headers(wire)
        assert fields.get_all('Host') == [expected]
        if mode == 'proxy-refused':
            tcp.sendall(b'HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n')
            assert wire.read(1) == b'', 'TLS bytes followed a rejected CONNECT'
            return False
    tcp.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
    return True


def witness_connection(listener, tls, authority, mode, proxied):
    tcp, _ = listener.accept()
    with tcp:
        tcp.settimeout(8)
        if proxied and not proxy_head(tcp, mode):
            return
        if mode == 'success':
            serve_h2(tcp, tls, authority, {1: ('/retry', b'R')})
        else:
            try:
                with tls.wrap_socket(tcp, server_side=True) as peer:
                    assert peer.recv(1) == b'', 'an unauthenticated/rejected connection sent H2 application data'
            except (ssl.SSLError, ConnectionResetError):
                pass


def exercise_tls_opening(binary, work, version, mode, proxied):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = tls.maximum_version = version
    tls.load_cert_chain(work / 'server.pem', work / 'server.key')
    tls.set_alpn_protocols(['http/1.1'] if mode == 'alpn' else ['h2'])
    names = []
    tls.set_servername_callback(lambda _, name, __: names.append(name))
    with socket.create_server((LOOP, 0)) as listener, socket.socket() as refused:
        listener.settimeout(8)
        refused.bind((LOOP, 0))
        port = listener.getsockname()[1]
        host = 'wrong.example.test' if mode == 'identity' else HOST
        authority = host if proxied else f'{host}:{port}'
        source = refused.getsockname()[1] if mode == 'success' else 0
        root = work / ('untrusted.der' if mode == 'trust' else 'root.der')
        with application(binary, '--h2-opening', f'https://{authority}/retry', str(source),
                         str(port) if proxied else 'direct', str(root), mode) as child:
            witness_connection(listener, tls, authority, mode, proxied)
            expect_exit(child, f'PASS h2 TLS opening {mode}'.encode())
        no_pending(listener)
    assert names == ([] if mode == 'proxy-refused' else [host])
    print(f'PASS exercise_tls_opening {version.name}-{mode}-{"connect" if proxied else "direct"}: exact dial and TLS/CONNECT witnesses')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_tls_opening_interop.py <https_loopback executable>; assertions required')
    with tempfile.TemporaryDirectory(prefix='oros-h2-opening-') as storage:
        work = Path(storage)
        material(work, include_ip=False)
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            for mode, proxied in [('success', False), ('success', True), ('proxy-refused', True),
                                  ('trust', False), ('identity', False), ('alpn', False)]:
                exercise_tls_opening(sys.argv[1], work, version, mode, proxied)
