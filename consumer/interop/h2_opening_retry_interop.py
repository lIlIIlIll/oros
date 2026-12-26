"""Native refused TCP and real DNS lookups before strict HTTP/2 stream admission."""
import select
import socket
import sys

from hyperframe.frame import GoAwayFrame

from h2_retry_interop import Peer
from http1_retry_interop import LOOP, exchange_dns
from http_interop import application, expect_exit


def answer_request(listener, port, *, exclude=False):
    tcp, _ = listener.accept()
    with tcp:
        peer = Peer(tcp)

        def check_head(fields):
            assert fields[':authority'] == f'attempt.example.test:{port}'
            assert fields[':method'] == 'PUT' and fields['content-length'] == '4'

        assert peer.until_end({1: '/retry'}, check_head=check_head) == (1, b'data')
        if exclude:
            tcp.sendall(GoAwayFrame(0, last_stream_id=0, error_code=0).serialize())
        else:
            peer.respond(1, b'ok')
        peer.await_disconnect()


def exercise_h2_opening(binary, mode):
    use_dns = mode.startswith('dns')
    with socket.socket(type=socket.SOCK_DGRAM if use_dns else socket.SOCK_STREAM) as source, \
            socket.create_server((LOOP, 0)) as listener:
        source.bind((LOOP, 0))  # No listen for TCP: the native connection must be refused.
        source.settimeout(8)
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, 'opening', str(source.getsockname()[1]), str(port), mode) as child:
            if use_dns:
                exchange_dns(source, listener, 'dns-explicit' if mode == 'dns' else 'dns-disabled')
            if mode.startswith('tcp-goaway'):
                answer_request(listener, port, exclude=True)
            if mode in ('tcp', 'dns', 'tcp-goaway-replayed'):
                answer_request(listener, port)
            expect_exit(child, f'PASS h2c opening-{mode}'.encode())
        watched = [source, listener] if use_dns else [listener]
        assert not select.select(watched, [], [], 0)[0], 'unexpected submission after exact attempt budget'
    print(f'PASS exercise_h2_opening {mode}: exact phase, original deadline and admission count')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_opening_retry_interop.py <h2_loopback executable>; assertions required')
    for mode in ('tcp', 'dns', 'tcp-disabled', 'dns-disabled', 'one-attempt', 'post', 'one-shot',
                 'tcp-goaway-exhausted', 'tcp-goaway-replayed'):
        exercise_h2_opening(sys.argv[1], mode)
