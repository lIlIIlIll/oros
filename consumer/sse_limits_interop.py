"""SSE header rebuilding uses client limits; malformed chunk bytes never trigger a second GET."""
import select
import socket
import sys

from http_interop import application, expect_exit
from sse_interop import expect_event_source, fixed_sse


def wide_headers(peer, port):
    expected = {f'x-review-{i}'.encode(): b'value' for i in range(120)}
    expected.update({b'x-review-long': b'a' * 9000, b'accept': b'text/event-stream',
                     b'host': f'127.0.0.1:{port}'.encode()})
    with peer.makefile('rb') as request:
        assert request.readline(512) == b'GET /events HTTP/1.1\r\n'
        for _ in range(len(expected)):
            line = request.readline(12289)
            assert line.endswith(b'\r\n')
            name, sep, value = line[:-2].partition(b': ')
            assert sep and value == expected.pop(name.lower())
        assert request.readline(3) == b'\r\n' and not expected
    peer.sendall(fixed_sse(b'data: ack\n\n'))


def exercise_sse_limits(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(7)
        port = listener.getsockname()[1]
        with application(binary, '--sse-interop', f'http://127.0.0.1:{port}', f'get-{mode}') as child:
            peer, _ = listener.accept()
            with peer:
                peer.settimeout(6)
                if mode == 'wide':
                    wide_headers(peer, port)
                else:
                    expect_event_source(peer, None)
                    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n'
                                 b'Transfer-Encoding: chunked\r\n\r\nzz\r\n')
                assert peer.recv(1) == b'', 'the client kept or reused the terminal HTTP exchange'
            expect_exit(child, f'PASS sse get-{mode}'.encode())
        assert not select.select([listener], [], [], 0)[0], 'SSE issued another GET'
    print(f'PASS exercise_sse_limits {mode}: exact request, terminal legacy framing, and original TCP retirement')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 sse_limits_interop.py <http_loopback executable>; assertions required')
    for mode in ('wide', 'chunk'):
        exercise_sse_limits(sys.argv[1], mode)
