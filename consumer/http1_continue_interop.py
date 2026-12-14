"""Independent TCP peer for HTTP/1.1 server-side Expect: 100-continue."""

from http.client import HTTPResponse, parse_headers
import re
import selectors
import socket
import sys

from http_interop import application, expect_exit


POST = b'POST %s HTTP/1.1\r\nHost: localhost\r\nExpect: 100-ConTinue\r\n%s\r\n'
CONTINUE = b'HTTP/1.1 100 Continue\r\n\r\n'


def verify_server(binary):
    with application(binary, '--listen', '127.0.0.1:0', '--requests', '4') as child:
        with selectors.DefaultSelector() as ready:
            ready.register(child.stdout, selectors.EVENT_READ)
            if not ready.select(10):
                raise TimeoutError('HTTP server did not report its bound endpoint')
        line = child.stdout.readline()
        port = re.fullmatch(rb'LISTEN port=(\d+)\n', line)
        if not port:
            raise RuntimeError(f'expected assigned port; got {line!r}')
        address = ('127.0.0.1', int(port[1]))
        with socket.create_connection(address, timeout=10) as peer:
            for framing, body in ((b'Content-Length: 13\r\n', b'request-chunk'),
                                  (b'Transfer-Encoding: chunked\r\n', b'8\r\nrequest-\r\n5\r\nchunk\r\n0\r\n\r\n')):
                peer.sendall(POST % (b'/echo', framing))
                with peer.makefile('rb') as wire:
                    assert wire.read(len(CONTINUE)) == CONTINUE
                peer.sendall(body)
                with HTTPResponse(peer) as response:
                    response.begin()
                    assert response.status == 200 and response.getheader('X-Echo') == 'chunked'
                    assert response.read() == b'response-chunk'
            peer.sendall(b'GET /fixed HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
            with HTTPResponse(peer) as response:
                response.begin()
                assert response.status == 200 and response.read() == b'ABCDE'
            assert peer.recv(1) == b''
        with socket.create_connection(address, timeout=10) as peer:
            peer.sendall(POST % (b'/fixed', b'Content-Length: 13\r\n'))
            with peer.makefile('rb') as wire:
                assert wire.readline() == b'HTTP/1.1 200 OK\r\n', 'a final response must not wait for or approve the upload'
                assert wire.read() == b'Content-Length: 5\r\nConnection: close\r\n\r\nABCDE'
        expect_exit(child, b'PASS http-serve requests=4 accepts=2')
    print('PASS verify_server continue: complete 100 before fixed and chunked uploads, same socket reused, final response without upload closes')

def verify_client(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(10)
        url = f'http://127.0.0.1:{listener.getsockname()[1]}/expect'
        for mode in ('approve', 'reject', 'soft'):
            with application(binary, '--http1-continue-interop', url, separate=True) as child:
                peer, _ = listener.accept()
                with peer, peer.makefile('rb') as wire:
                    peer.settimeout(10)
                    assert wire.readline() == b'POST /expect HTTP/1.1\r\n'
                    fields = parse_headers(wire)
                    assert fields['Expect'] == '100-continue' and fields['Content-Length'] == '4'
                    if mode == 'reject':
                        peer.sendall(b'HTTP/1.1 417 Expectation Failed\r\nContent-Length: 3\r\n\r\nno!')
                        assert wire.read() == b'', 'the client uploaded a body after the final response'
                        expect_exit(child, b'PASS http-client status=417 bytes=3', body=b'no!')
                    else:
                        if mode == 'approve':
                            peer.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n' + CONTINUE)
                        else:
                            peer.sendall(b'HTTP/1.1 20')
                        assert wire.read(4) == b'data'
                        prefix = b'HTTP/1.1 20' if mode == 'approve' else b''
                        peer.sendall(prefix + b'4 No Content\r\n\r\n')
                        assert wire.read() == b'', 'the client uploaded more than its declared body'
                        expect_exit(child, b'PASS http-client status=204 bytes=0', body=b'')
    print('PASS verify_client continue: exact approval upload, final rejection sends no body, soft wait preserves a split response')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_continue_interop.py <http_loopback executable>; assertions must be enabled')
    verify_server(sys.argv[1])
    verify_client(sys.argv[1])
