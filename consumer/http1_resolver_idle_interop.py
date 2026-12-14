"""One old idle TCP owner retires on each of 100 resolver replacements."""
import select
import socket
import sys

from http_interop import application, expect_exit, parse_headers


def exchange(listener, index):
    with listener.accept()[0] as peer:
        peer.settimeout(5)
        with peer.makefile('rb') as wire:
            sample = f'/echo/{index}' if index else '/seed'
            cookies = ['session=rotation'] if index else []
            request = wire.readline(256)
            assert request == f'GET {sample} HTTP/1.1\r\n'.encode('ascii'), (index, request)
            fields = parse_headers(wire)
            assert fields.get_all('Host') == ['authority.example.test']
            assert fields.get_all('Cookie', []) == cookies, (index, fields.get_all('Cookie'))
            assert not select.select([listener], [], [], 0)[0], 'a dial bypassed the live single-slot HTTP owner'
            body = cookies[0].encode('ascii') if index else b'none'
            seed = b'' if index else b'Set-Cookie: session=rotation; Path=/; HttpOnly\r\n'
            peer.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n'.encode('ascii') + seed + b'\r\n' + body)
            assert wire.read(1) == b'', ('old idle generation did not retire', index)


def exercise(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(5)
        port = str(listener.getsockname()[1])
        with application(binary, '--http1-rotate-resolver', port, port, 'idle') as child:
            for index in range(101):
                exchange(listener, index)
            expect_exit(child, b'PASS http1-rotate-resolver-idle')
        assert not select.select([listener], [], [], 0)[0], 'an unrequested connection was admitted'
    print('PASS exercise idle_rotation: 101 actual HTTP/1.1 sockets, cookies and exclusive checkouts')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_resolver_idle_interop.py <http_loopback>; assertions required')
    exercise(sys.argv[1])
