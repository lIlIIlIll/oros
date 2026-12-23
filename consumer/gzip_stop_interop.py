#!/usr/bin/env python3
"""The peer never completes /stall. Only local client action can wake the read."""
from contextlib import ExitStack
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys

from gzip_wire_interop import LARGE, LOOP


def serve(listener, context):
    for path in ('stall', 'stall', 'stall', 'large'):
        raw, _ = listener.accept()
        with raw:
            raw.settimeout(8)
            peer = context.wrap_socket(raw, server_side=True) if context else raw
            with peer:
                request = bytearray()
                while b'\r\n\r\n' not in request:
                    chunk = peer.recv(1024)
                    assert chunk and len(request) + len(chunk) <= 4096
                    request.extend(chunk)
                lines = request.split(b'\r\n')
                assert lines[0] == f'GET /{path} HTTP/1.1'.encode()
                assert [line.lower() for line in lines if line.lower().startswith(b'accept-encoding:')] == [b'accept-encoding: gzip']
                assert lines[-2:] == [b'', b'']
                header = f'HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {len(LARGE)}\r\n\r\n'
                # A complete gzip header, then no DEFLATE block. The stopped
                # read must preserve input progress without reporting output.
                peer.sendall(header.encode() + (LARGE if path == 'large' else LARGE[:10]))
                try:
                    assert peer.recv(1) == b'', 'abandoned wire was reused'
                except ConnectionResetError:
                    pass


def main(binary):
    root = Path(os.environ['OROS_TLS_TEST_MATERIAL'])
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = tls.maximum_version = ssl.TLSVersion.TLSv1_3
    tls.load_cert_chain(root / 'leaf.pem', root / 'leaf.key')
    tls.num_tickets = 0
    with ExitStack() as stack:
        workers = stack.enter_context(ThreadPoolExecutor(2))
        env = os.environ.copy()
        pending = []
        for scheme, context in [('http', None), ('https', tls)]:
            listener = stack.enter_context(socket.socket())
            listener.bind((LOOP, 0))
            listener.listen(1)
            listener.settimeout(15)
            env['OROS_GZIP_' + scheme.upper()] = f'{scheme}://{LOOP}:{listener.getsockname()[1]}'
            pending.append(workers.submit(serve, listener, context))
        subprocess.run([binary, '--filter=nativeGzipReadStopsReleaseDecoderAndConnectionOnBothRoutes',
                        '--timeout-each=35s', '--no-progress', '--no-color'], env=env, check=True, timeout=40)
        for task in pending:
            task.result(timeout=10)
    print('PASS HTTP=4 HTTPS=4 stalled=6 pre-read=2')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('expected enabled assertions and one test binary')
    main(sys.argv[1])
