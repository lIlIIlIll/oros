"""The DNS leg changes without opening a second physical H2 pool slot."""
import select
import socket
import sys

from h2.events import RequestReceived, StreamReset
from hyperframe.frame import Frame, GoAwayFrame

from h2_drain_interop import receive_exact
from h2_retry_interop import Peer
from http_interop import application, expect_exit


def check_authority(fields):
    assert fields[':authority'] == 'authority.example.test', fields


def drain_frames(peer):
    while (header := receive_exact(peer.tcp, 9, first=True)) is not None:
        frame, size = Frame.parse_frame_header(memoryview(header))
        payload = receive_exact(peer.tcp, size)
        if isinstance(frame, GoAwayFrame):
            frame.parse_body(memoryview(payload))
            assert (frame.last_stream_id, frame.error_code) == (0, 0), frame
            yield frame
        else:
            assert not any(isinstance(event, (RequestReceived, StreamReset))
                           for event in peer.wire.receive_data(header + payload)), frame
            peer.flush()


def exercise(binary):
    with socket.create_server(('127.0.0.1', 0)) as original, socket.create_server(('127.0.0.1', 0)) as replacement:
        original.settimeout(8)
        replacement.settimeout(8)
        with application(binary, 'resolver-generation', str(original.getsockname()[1]), str(replacement.getsockname()[1])) as child:
            with original.accept()[0] as old_socket:
                old = Peer(old_socket)
                assert old.until_end({1: '/old'}, check_head=check_authority) == (1, b'')
                old.wire.send_headers(1, [(':status', '200'), ('content-length', '3')])
                old.flush()
                draining = drain_frames(old)
                assert isinstance(next(draining), GoAwayFrame)
                assert not select.select([replacement], [], [], 0)[0], 'replacement connected before original receipt'
                old.wire.send_data(1, b'old', end_stream=True)
                old.flush()
                assert list(draining) == [], 'duplicate GOAWAY on the same retired connection'
            with replacement.accept()[0] as new_socket:
                fresh = Peer(new_socket)
                assert fresh.until_end({1: '/new'}, check_head=check_authority) == (1, b'')
                fresh.respond(1, b'new')
                fresh.await_disconnect()
            expect_exit(child, b'PASS h2c resolver generation')
        assert not select.select([original, replacement], [], [], 0)[0], 'unexpected additional connections'
    print('PASS exercise original-slot: stable authority, one GOAWAY, stopped close still retires before redial')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_resolver_generation_interop.py <h2_loopback>; assertions required')
    exercise(sys.argv[1])
