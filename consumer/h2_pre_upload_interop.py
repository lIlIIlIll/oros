"""Strict H2 GOAWAY wins a request whose written HEADERS have not released its producer."""
import select
import socket
import sys

from h2.events import DataReceived, RequestReceived, StreamReset
from hyperframe.frame import GoAwayFrame

from h2_retry_interop import Peer
from http_interop import application, expect_exit


def exclude_unopened_upload(peer):
    expected = {1: ('GET', '/sibling'), 3: ('PUT', '/retry')}
    while expected:
        packet = peer.tcp.recv(16384)
        assert packet, 'connection closed before the two request headers'
        for event in peer.wire.receive_data(packet):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert (fields[':method'], fields[':path']) == expected.pop(event.stream_id)
            assert not isinstance(event, (DataReceived, StreamReset)), event
        peer.flush()
    peer.tcp.sendall(GoAwayFrame(0, last_stream_id=1, error_code=0).serialize())
    peer.respond(1, b'old')


def exercise_h2_pre_upload(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as server:
        server.settimeout(8)
        with application(binary, f'retry-pre-upload{mode}', str(server.getsockname()[1])) as child:
            original, _ = server.accept()
            with original:
                old = Peer(original)
                exclude_unopened_upload(old)
                if not mode:
                    replacement, _ = server.accept()
                    with replacement:
                        new = Peer(replacement)
                        assert new.until_end({1: '/retry'}) == (1, b'data')
                        new.respond(1, b'ok')
                        new.await_disconnect()
                while packet := old.tcp.recv(16384):
                    assert not any(isinstance(event, (DataReceived, RequestReceived, StreamReset))
                                   for event in old.wire.receive_data(packet)), 'the excluded stream wrote again'
            expect_exit(child, f'PASS h2c retry-pre-upload{mode}'.encode())
        assert not select.select([server], [], [], 0)[0], 'unexpected additional TCP connection'
    print(f'PASS exercise_h2_pre_upload {"disabled" if mode else "replay"}: no old upload, sibling served, exact attempt count')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_pre_upload_interop.py <h2_loopback executable>; assertions required')
    for suffix in ('', '-disabled'):
        exercise_h2_pre_upload(sys.argv[1], suffix)
