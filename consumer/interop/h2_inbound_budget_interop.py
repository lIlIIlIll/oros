"""Two physical connections share an H2 receive DATA allowance."""
import select
import socket
import sys

from h2.events import ConnectionTerminated, DataReceived, PingAckReceived, RequestReceived, StreamEnded, WindowUpdated

from h2_drain_interop import receive_exact
from h2_retry_interop import Peer
from http_interop import application, expect_exit


def expect_refusal_and_next_request(peer, stream, expected_code, next_path, *, check_head=None):
    # Coalesce HEADERS, DATA and PING into a single application write. The
    # refused DATA includes a pad octet and one padding byte, so exact flow
    # credit is three even though its body comprises one byte.
    declared = '1' if expected_code == 7 else '2'
    peer.wire.send_headers(stream, [(':status', '200'), ('content-length', declared)])
    peer.wire.send_data(stream, b'x', pad_length=1, end_stream=True)
    echo = stream.to_bytes(8, 'big')
    peer.wire.ping(echo)
    peer.flush()
    # A reset wakes the caller before the reader necessarily processes PING.
    # Consume the next request exactly once, on either side of its ACK.
    next_stream = stream + 2
    received = ended = fenced = False
    resets = []
    credits = []
    while not (fenced and ended):
        header = receive_exact(peer.tcp, 9)
        size = int.from_bytes(header[:3], 'big')
        payload = receive_exact(peer.tcp, size)
        if header[3] == 3:
            assert size == 4 and not fenced
            resets.append((int.from_bytes(header[5:9], 'big'), int.from_bytes(payload, 'big')))
            continue
        for event in peer.wire.receive_data(header + payload):
            assert not isinstance(event, (ConnectionTerminated, DataReceived)), event
            if isinstance(event, RequestReceived):
                assert not received and event.stream_id == next_stream, event
                fields = dict(event.headers)
                assert fields[':path'] == next_path, event
                if check_head is not None:
                    check_head(fields)
                received = True
            elif isinstance(event, StreamEnded):
                assert received and not ended and event.stream_id == next_stream, event
                ended = True
            elif isinstance(event, WindowUpdated):
                assert not fenced, event
                credits.append((event.stream_id, event.delta))
            elif isinstance(event, PingAckReceived):
                assert not fenced and event.ping_data == echo
                assert resets == [(stream, expected_code)], resets
                assert credits == [(0, 3)], credits
                fenced = True
        peer.flush()


def exercise_shared_inbound(binary):
    with socket.create_server(('127.0.0.1', 0)) as first, socket.create_server(('127.0.0.1', 0)) as second:
        first.settimeout(8)
        second.settimeout(8)
        with application(binary, 'inbound-budget', str(first.getsockname()[1]), str(second.getsockname()[1])) as child:
            with first.accept()[0] as old_socket:
                original = Peer(old_socket)
                assert original.until_end({1: '/held'}) == (1, b'')
                original.wire.send_headers(1, [(':status', '200'), ('content-length', '3')])
                original.wire.send_data(1, b'abc', pad_length=1, end_stream=True)
                original.flush()
                with second.accept()[0] as new_socket:
                    sibling = Peer(new_socket)
                    assert sibling.until_end({1: '/denied'}) == (1, b'')
                    expect_refusal_and_next_request(sibling, 1, 7, '/bad-length')
                    expect_refusal_and_next_request(sibling, 3, 1, '/control')
                    sibling.wire.send_headers(5, [(':status', '204')], end_stream=True)
                    sibling.flush()
                    assert sibling.until_end({7: '/recovered'}) == (7, b'')
                    sibling.respond(7, b'ok')
                    original.await_disconnect()
                    sibling.await_disconnect()
            expect_exit(child, b'PASS h2c shared inbound budget')
        assert not select.select([first, second], [], [], 0)[0], 'recovery must reuse the two physical connections'
    print('PASS exercise_shared_inbound: padded prefix kept its full charge, exact credit, same-wire reuse')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_inbound_budget_interop.py <h2_loopback executable>; assertions required')
    exercise_shared_inbound(sys.argv[1])
