"""Exercise real h2c replay, with the original sibling still on its TCP connection."""
import select
import socket
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import DataReceived, RequestReceived, StreamEnded, StreamReset
from hyperframe.frame import GoAwayFrame

from http_interop import application, expect_exit


class Peer:
    def __init__(self, tcp):
        self.tcp = tcp
        tcp.settimeout(8)
        self.wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
        self.wire.initiate_connection()
        self.flush()

    def flush(self):
        emitted = self.wire.data_to_send()
        if emitted:
            self.tcp.sendall(emitted)

    def until_end(self, expected, *, sibling_seen=False, check_head=None):
        seen = set() if not sibling_seen else {1}
        bodies = {}
        while True:
            data = self.tcp.recv(16384)
            assert data, 'connection ended before a complete request'
            completed = None
            for event in self.wire.receive_data(data):
                sid = getattr(event, 'stream_id', None)
                if isinstance(event, RequestReceived):
                    assert sid not in seen
                    fields = dict(event.headers)
                    assert fields[':path'] == expected[sid]
                    if check_head is not None:
                        check_head(fields)
                    seen.add(sid)
                elif isinstance(event, DataReceived):
                    bodies[sid] = bodies.get(sid, b'') + event.data
                    self.wire.acknowledge_received_data(event.flow_controlled_length, sid)
                elif isinstance(event, StreamReset):
                    raise AssertionError(f'unexpected RST_STREAM on {sid}')
                elif isinstance(event, StreamEnded):
                    assert completed is None and seen == set(expected), seen
                    completed = sid, bodies.get(sid, b'')
            self.flush()
            if completed is not None:
                return completed

    def respond(self, sid, payload):
        self.wire.send_headers(sid, [(':status', '200'), ('content-length', str(len(payload)))])
        self.wire.send_data(sid, payload, end_stream=True)
        self.flush()

    def await_disconnect(self):
        while packet := self.tcp.recv(16384):
            for event in self.wire.receive_data(packet):
                assert not isinstance(event, (StreamReset, RequestReceived)), event

    def failed_attempt(self, mode, child):
        if mode in ('bare-reset', 'retained', 'delivered'):
            if mode == 'retained':
                self.tcp.sendall(GoAwayFrame(0, last_stream_id=3, error_code=0).serialize())
            if mode == 'delivered':
                self.wire.send_headers(3, [(':status', '200'), ('content-length', '1')])
            self.wire.reset_stream(3, error_code=7)
            self.flush()
        else:
            if mode == 'informational':
                self.wire.send_headers(3, [(':status', '103')])
                self.flush()
            if mode == 'delivered-goaway':
                self.wire.send_headers(3, [(':status', '200'), ('content-length', '1')])
                self.flush()
                assert select.select([child.stdout], [], [], 8)[0], 'missing public H2 handoff'
                assert child.stdout.readline() == b'H2 FINAL HANDOFF\n'
            # Do not close the test encoder: stream 1 stays active after the boundary.
            self.tcp.sendall(GoAwayFrame(0, last_stream_id=1, error_code=0).serialize())


def serve(listener, mode, child):
    first, _ = listener.accept()
    with first:
        old = Peer(first)
        expected = b'data' if mode in ('replay-body', 'one-shot') else b''
        assert old.until_end({1: '/sibling', 3: '/retry'}) == (3, expected)
        old.failed_attempt(mode, child)
        if mode in ('excluded', 'replay-body'):
            second, _ = listener.accept()
            with second:
                new = Peer(second)
                assert new.until_end({1: '/retry'}) == (1, expected)
                new.respond(1, b'retry')
                finish_sibling(old)
                new.await_disconnect()
        else:
            finish_sibling(old)
        old.await_disconnect()
        assert not select.select([listener], [], [], 0)[0], 'unproved attempt was replayed'


def finish_sibling(peer):
    assert peer.until_end({1: '/sibling'}, sibling_seen=True) == (1, b'sibling')
    peer.respond(1, b'old')


def exercise_h2_retry(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        with application(binary, 'retry-' + mode, str(listener.getsockname()[1])) as child:
            serve(listener, mode, child)
            expect_exit(child, f'PASS h2c retry-{mode}'.encode())
    print(f'PASS exercise_h2_retry {mode}: original sibling completed; exact replay and lease counts')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_retry_interop.py <h2_loopback executable>; assertions required')
    for selected in ('excluded', 'replay-body', 'bare-reset', 'retained', 'informational', 'delivered',
                     'delivered-goaway', 'disabled', 'post', 'one-shot'):
        exercise_h2_retry(sys.argv[1], selected)
