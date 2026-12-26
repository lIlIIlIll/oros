"""Two warm physical HTTP/2 connections contend for one client DATA bound."""
import select
import socket
import subprocess
import sys

from h2.events import DataReceived, PingAckReceived, RequestReceived, StreamReset

from h2_drain_interop import PREFACE, receive_exact
from h2_retry_interop import Peer
from http_interop import application, expect_exit


def observe_original_prefix(peer):
    preface = receive_exact(peer.tcp, len(PREFACE))
    assert preface == PREFACE
    peer.wire.receive_data(preface)
    paths = []
    while True:
        header = receive_exact(peer.tcp, 9)
        size = int.from_bytes(header[:3], 'big')
        if header[3] == 0:
            assert header == b'\x00\x00\x03\x00\x00\x00\x00\x00\x01'
            assert receive_exact(peer.tcp, 1) == b'a'
            assert paths == ['/held'], paths
            assert not peer.wire.receive_data(header + b'a'), 'partial DATA must not be delivered by the peer codec'
            return
        for event in peer.wire.receive_data(header + receive_exact(peer.tcp, size)):
            if isinstance(event, RequestReceived):
                paths.append(dict(event.headers)[':path'])
            assert not isinstance(event, StreamReset), event
        peer.flush()


def fence_rejected_send(peer):
    echo = b'aftercap'
    peer.wire.ping(echo)
    peer.flush()
    paths = []
    while True:
        packet = peer.tcp.recv(16384)
        assert packet, 'independent connection ended while exercising its control path'
        ack = False
        for event in peer.wire.receive_data(packet):
            if isinstance(event, RequestReceived):
                paths.append(dict(event.headers)[':path'])
            elif isinstance(event, PingAckReceived):
                assert event.ping_data == echo
                ack = True
            assert not isinstance(event, (DataReceived, StreamReset)), event
        peer.flush()
        if ack:
            assert paths == ['/independent'], paths
            return


def exercise_shared_outbound(binary):
    with socket.create_server(('127.0.0.1', 0)) as first, socket.create_server(('127.0.0.1', 0)) as second:
        first.settimeout(8)
        second.settimeout(8)
        with application(binary, 'outbound-budget', str(first.getsockname()[1]), str(second.getsockname()[1]),
                         stdin=subprocess.PIPE) as child:
            with first.accept()[0] as old_socket:
                original = Peer(old_socket)
                with second.accept()[0] as next_socket:
                    independent = Peer(next_socket)
                    assert select.select([child.stdout], [], [], 7)[0], 'shared-limit refusal was not observed'
                    assert child.stdout.readline() == b'H2 OTHER REFUSED\n'
                    observe_original_prefix(original)
                    fence_rejected_send(independent)
                    child.stdin.write(b'1')
                    child.stdin.close()
                    child.stdin = None
                    assert original.until_end({1: '/held'}, sibling_seen=True) == (1, b'abc')
                    assert independent.until_end({1: '/independent'}, sibling_seen=True) == (1, b'xyz')
                    original.respond(1, b'left')
                    independent.respond(1, b'right')
                    original.await_disconnect()
                    independent.await_disconnect()
            expect_exit(child, b'PASS h2c shared outbound budget')
        assert not select.select([first, second], [], [], 0)[0], 'shared admission must reuse the existing connections'
    print('PASS exercise_shared_outbound: real TCP partial frame, independent PING ACK, exact reuse after retirement')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_outbound_budget_interop.py <h2_loopback executable>; assertions required')
    exercise_shared_outbound(sys.argv[1])
