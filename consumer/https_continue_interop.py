"""Independent HTTPS peer for a response that overlaps the request upload."""

from http.client import parse_headers
from pathlib import Path
import socket
import ssl
import sys
import tempfile

from http_interop import application
from http1_continue_interop import CONTINUE
from tls_native_interop import HOST, LOOP, material


def exchange(peer, target, mode):
    with peer.makefile('rb') as wire:
        assert wire.readline() == f'POST {target} HTTP/1.1\r\n'.encode()
        fields = parse_headers(wire)
        assert fields['Expect'] == '100-continue' and fields['Content-Length'] == '4'
        if mode == 'reject':
            peer.sendall(b'HTTP/1.1 417 Expectation Failed\r\nContent-Length: 3\r\n\r\nno!')
        else:
            if mode == 'approve':
                peer.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n' + CONTINUE)
            else:
                peer.sendall(b'HTTP/1.1 2')
            assert wire.read(4) == b'data'
            prefix = b'HTTP/1.1 2' if mode == 'approve' else b''
            peer.sendall(prefix + b'00 OK\r\nContent-Length: 3\r\n\r\nyes')
    # For an aborted read at the soft deadline there is no clean TLS shutdown.
    # Extra application data after the final response also makes unwrap fail.
    peer.unwrap().close()


def verify(binary, work, version):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = version
    context.set_alpn_protocols(['http/1.1'])
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    with socket.create_server((LOOP, 0)) as listener:
        listener.settimeout(10)
        for mode in ('approve', 'reject', 'soft'):
            target = '/expect-rejected' if mode == 'reject' else '/expect'
            url = f'https://{HOST}:{listener.getsockname()[1]}{target}'
            with application(binary, url, work / 'root.der', work / 'hosts', 'http/1.1', separate=True) as child:
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(10)
                    with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
                        assert peer.selected_alpn_protocol() == 'http/1.1'
                        exchange(peer, target, mode)
                stdout, stderr = child.communicate(timeout=10)
                assert not child.returncode and stdout == (b'no!' if mode == 'reject' else b'yes'), stderr
    print(f'PASS HTTPS Continue {version.name}: approval, unopened refusal, split header across soft wait and close_notify')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 https_continue_interop.py <https_loopback executable>; assertions must be enabled')
    with tempfile.TemporaryDirectory(prefix='https-continue.') as tmp:
        work = Path(tmp)
        material(work)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n', encoding='ascii')
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            verify(sys.argv[1], work, version)
