"""Real H2 sibling stays live while GOAWAY races a borrowed producer read."""
import select
import socket
import sys

from h2.events import DataReceived, RequestReceived, StreamReset
from hyperframe.frame import GoAwayFrame

from h2_retry_interop import Peer
from http_interop import application, expect_exit


def await_original_prefix(peer):
    heads = {1: ('GET', '/sibling'), 3: ('PUT', '/retry')}
    seen = b''
    while seen != b'ab':
        packet = peer.tcp.recv(16384)
        assert packet, 'the original connection ended during the admitted prefix'
        for event in peer.wire.receive_data(packet):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert (fields[':method'], fields[':path']) == heads.pop(event.stream_id)
            elif isinstance(event, DataReceived):
                assert event.stream_id == 3 and event.stream_ended is None
                seen += event.data
                assert len(seen) <= 2, seen
            else:
                assert not isinstance(event, StreamReset), event
        peer.flush()
    assert not heads


def exercise_h2_late_upload(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as server:
        server.settimeout(8)
        with application(binary, f'retry-late-{mode}', str(server.getsockname()[1])) as child:
            original, _ = server.accept()
            with original:
                old = Peer(original)
                await_original_prefix(old)
                assert select.select([child.stdout], [], [], 7)[0], 'missing live producer receipt'
                assert child.stdout.readline() == b'H2 BORROW ARMED\n'
                assert not select.select([server], [], [], 0)[0], 'the old producer still owns the attempt'
                original.sendall(GoAwayFrame(0, last_stream_id=1, error_code=0).serialize())
                old.respond(1, b'old')
                if mode in ('data', 'eof'):
                    replacement, _ = server.accept()
                    with replacement:
                        new = Peer(replacement)
                        assert new.until_end({1: '/retry'}) == (1, b'abcd')
                        new.respond(1, b'ok')
                        new.await_disconnect()
                while packet := original.recv(16384):
                    assert not any(isinstance(event, (DataReceived, RequestReceived, StreamReset))
                                   for event in old.wire.receive_data(packet)), 'post-GOAWAY work on the old stream'
            expect_exit(child, f'PASS h2c retry-late-{mode}'.encode())
        assert not select.select([server], [], [], 0)[0], 'opened a connection outside the replay policy'
    print(f'PASS exercise_h2_late_upload {mode}: known old prefix, actual reader stop, intact sibling and exact retry count')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_late_upload_interop.py <h2_loopback executable>; assertions required')
    for variant in ('data', 'eof', 'exhausted', 'cancelled'):
        exercise_h2_late_upload(sys.argv[1], variant)
