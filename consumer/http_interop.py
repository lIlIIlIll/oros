"""Exercise the shipped HTTP executable against independent HTTP/1.1 peers."""

from contextlib import contextmanager
from http.client import HTTPConnection, parse_headers
import re
import selectors
import socket
import subprocess
import sys


@contextmanager
def application(binary, *args, separate=False, stdin=None):
    child = subprocess.Popen([binary, *args], stdin=stdin, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE if separate else subprocess.STDOUT)
    try:
        yield child
    except Exception:
        if child.poll() is None:
            child.kill()
        if not child.stdout.closed:
            output, diagnostics = child.communicate()
            sys.stderr.buffer.write(diagnostics if separate else output)
        raise
    finally:
        if child.poll() is None:
            child.kill()
        child.wait()
        child.stdout.close()
        if child.stderr is not None:
            child.stderr.close()


def expect_exit(child, marker, body=None):
    output, diagnostics = child.communicate(timeout=10)
    status_lines = diagnostics if body is not None else output
    if child.returncode or marker not in status_lines.splitlines():
        raise RuntimeError(f"missing {marker!r}, status={child.returncode}: {status_lines!r}")
    if body is not None and output != body:
        raise AssertionError(f"decoded HTTP body differs: {output!r}")


def oros_as_client(binary):
    with socket.create_server(('127.0.0.1', 0)) as server:
        server.settimeout(10)
        port = server.getsockname()[1]
        with application(binary, '--url', f'http://127.0.0.1:{port}/foreign?q=1', separate=True) as child:
            peer, _ = server.accept()
            with peer, peer.makefile('rb') as request:
                peer.settimeout(10)
                assert request.readline(256) == b'GET /foreign?q=1 HTTP/1.1\r\n'
                assert parse_headers(request)['Host'] == f'127.0.0.1:{port}'
                peer.sendall(b'HTTP/1.1 207 Multi-Status\r\nTransfer-Encoding: chunked\r\n'
                             b'Connection: close\r\n\r\n5\r\nO\x00os!\r\n4\r\n\xffeer\r\n0\r\n\r\n')
            expect_exit(child, b'PASS http-client status=207 bytes=9', body=b'O\x00os!\xffeer')


def follow_redirect(binary):
    with socket.create_server(('127.0.0.1', 0)) as server:
        server.settimeout(10)
        port = server.getsockname()[1]
        with application(binary, '--follow-redirects', '--url', f'http://127.0.0.1:{port}/a/start',
                         separate=True) as child:
            peer, _ = server.accept()
            with peer, peer.makefile('rb') as request:
                peer.settimeout(10)
                for expected, response in [
                        (b'/a/start', b'302 Found\r\nLocation: ../finish?q=1\r\nContent-Length: 4\r\n\r\nskip'),
                        (b'/finish?q=1', b'200 OK\r\nContent-Length: 3\r\n\r\nyes')]:
                    assert request.readline(256) == b'GET ' + expected + b' HTTP/1.1\r\n'
                    assert parse_headers(request)['Host'] == f'127.0.0.1:{port}'
                    peer.sendall(b'HTTP/1.1 ' + response)
                expect_exit(child, b'PASS http-client status=200 bytes=3', body=b'yes')


def listener_address(child):
    with selectors.DefaultSelector() as ready:
        ready.register(child.stdout, selectors.EVENT_READ)
        if not ready.select(10):
            raise TimeoutError('HTTP server did not report its bound endpoint')
    line = child.stdout.readline()
    port = re.fullmatch(rb'LISTEN port=(\d+)\n', line)
    if not port:
        raise RuntimeError(f'expected assigned port; got {line!r}')
    return '127.0.0.1', int(port[1])


def oros_as_server(binary):
    with application(binary, '--listen', '127.0.0.1:0', '--requests', '3') as child:
        address = listener_address(child)
        head = b'POST /echo HTTP/1.1\r\nHost: localhost\r\n'
        for tail in (b'Content-Length: 1.5\r\n\r\n', b'Transfer-Encoding: gzip\r\n\r\n',
                     b'Content-Len', b'Transfer-Encoding: chunked\r\n\r\nz\r\n',
                     b'Content-Length: 2\r\n\r\nx'):
            with socket.create_connection(address, timeout=10) as peer:
                peer.sendall(head + tail)
                peer.shutdown(socket.SHUT_WR)
                assert peer.recv(1) == b'', 'malformed request was answered or leaked into the next connection'
        connection = HTTPConnection(*address, timeout=10)
        try:
            connection.request('POST', '/echo', body=b'\xff')
            invalid = connection.getresponse()
            assert invalid.status == 400 and invalid.read() == b''
            connection.request('GET', '/fixed')
            first = connection.getresponse()
            assert first.status == 200 and first.getheader('Content-Length') == '5' and first.read() == b'ABCDE'
            connection.request('POST', '/echo', body=iter((b'request-', b'chunk')), encode_chunked=True)
            second = connection.getresponse()
            assert second.status == 200 and second.chunked and second.getheader('X-Echo') == 'chunked'
            assert second.read() == b'response-chunk'
            # The request bound, not closing the peer, must stop the server.
            expect_exit(child, b'PASS http-serve requests=3 accepts=6')
        finally:
            connection.close()


def sealed_server(binary):
    with application(binary, '--listen', '127.0.0.1:0', '--requests', '2') as child:
        address = listener_address(child)
        with socket.create_connection(address, timeout=10) as peer, peer.makefile('rb') as wire:
            peer.sendall(b'GET /seal HTTP/1.1\r\nHost: localhost\r\n\r\n'
                         b'GET /must-not-answer HTTP/1.1\r\nHost: localhost\r\n\r\n')
            assert wire.readline(256) == b'HTTP/1.1 200 OK\r\n'
            headers = parse_headers(wire)
            assert headers['Connection'] == 'close' and headers['Content-Length'] == '5'
            assert wire.read(5) == b'ABCDE'
            assert wire.read(1) == b'', 'sealed connection answered a second request or did not retire'
        with socket.create_connection(address, timeout=10) as peer, peer.makefile('rb') as wire:
            peer.sendall(b'GET /fixed HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
            assert wire.readline(256) == b'HTTP/1.1 200 OK\r\n'
            assert parse_headers(wire)['Content-Length'] == '5' and wire.read(5) == b'ABCDE'
        expect_exit(child, b'PASS http-serve requests=2 accepts=2')
    print('PASS sealed server: one pipelined request answered, raw EOF, fresh request on the same listener')


if __name__ == '__main__':
    oros_as_client(sys.argv[1])
    follow_redirect(sys.argv[1])
    print('PASS http-redirect requests=2 accepts=1 intermediate=drained final=exact')
    oros_as_server(sys.argv[1])
    print('PASS http-interop client=207/9 binary=exact server=fixed,chunked rejected=5 bad-payload=400 requests=3 accepts=6')
    sealed_server(sys.argv[1])
