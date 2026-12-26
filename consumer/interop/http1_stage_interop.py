"""Prove HTTP/1 stage ownership over real TCP, TLS 1.2 and TLS 1.3."""

from http.client import parse_headers
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

from http1_continue_interop import CONTINUE
from http_interop import application, expect_exit
from tls_native_interop import HOST, LOOP, material


def expire_with_peer(peer, child, target):
    with peer.makefile('rb') as wire:
        method = 'GET' if target == '/headers' else 'POST'
        assert wire.readline(128) == f'{method} {target} HTTP/1.1\r\n'.encode()
        headers = parse_headers(wire)
        if target != '/headers':
            assert headers['Content-Length'] == '4'
            if target == '/overlap':
                assert headers['Expect'] == '100-continue'
                peer.sendall(CONTINUE)
            assert wire.read(2) == b'da'
        child.stdin.write(b'1')
        child.stdin.close()
        child.stdin = None
        try:
            assert wire.read(1) == b'', 'payload after the stage stopped'
        except (ConnectionResetError, ssl.SSLEOFError):
            pass  # The failed HTTP exchange aborts the underlying stream.


def verify(binary, work, version):
    if version is None:
        scheme, identity, context = 'http', LOOP, None
    else:
        scheme, identity = 'https', HOST
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = context.maximum_version = version
        context.set_alpn_protocols(['http/1.1'])
        context.load_cert_chain(work / 'server.pem', work / 'server.key')
    with socket.create_server((LOOP, 0)) as listener:
        listener.settimeout(10)
        for target in ('/write', '/headers', '/overlap'):
            url = f'{scheme}://{identity}:{listener.getsockname()[1]}{target}'
            with application(binary, '--http1-stage', url, work / 'root.der', work / 'hosts',
                             stdin=subprocess.PIPE) as child:
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(10)
                    if context is None:
                        expire_with_peer(raw, child, target)
                    else:
                        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
                            assert peer.selected_alpn_protocol() == 'http/1.1'
                            expire_with_peer(peer, child, target)
                expect_exit(child, f'PASS stage={target}'.encode())
    protocol = 'TCP' if version is None else version.name
    print(f'PASS HTTP/1 staged {protocol}: write prefix=2, headers prefix=0, overlap upload=2; peer retired')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_stage_interop.py <https_loopback executable>; assertions must be enabled')
    with tempfile.TemporaryDirectory(prefix='http1-stage.') as tmp:
        work = Path(tmp)
        material(work)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n', encoding='ascii')
        for version in (None, ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            verify(sys.argv[1], work, version)
