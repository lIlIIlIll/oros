"""Stop the same borrowed upload from four different sources after actual DNS publication."""
import select
import socket
import sys

from h2.events import DataReceived, RequestReceived
from hyperframe.frame import DataFrame, Frame, GoAwayFrame, HeadersFrame, RstStreamFrame

from h2_drain_interop import PREFACE, receive_exact
from h2_retry_interop import Peer
from http_interop import application, expect_exit


def next_frame(peer):
    header = receive_exact(peer.tcp, 9, first=True)
    if header is None:
        return None
    frame, size = Frame.parse_frame_header(memoryview(header))
    payload = receive_exact(peer.tcp, size)
    frame.parse_body(memoryview(payload))
    return frame, header + payload


def original_upload(peer):
    assert receive_exact(peer.tcp, len(PREFACE)) == PREFACE
    peer.wire.receive_data(PREFACE)
    request = False
    while item := next_frame(peer):
        frame, raw = item
        assert not isinstance(frame, (GoAwayFrame, RstStreamFrame)), frame
        for event in peer.wire.receive_data(raw):
            if isinstance(event, RequestReceived):
                assert not request and event.stream_id == 1
                fields = dict(event.headers)
                assert (fields[':authority'], fields[':method'], fields[':path']) == (
                    'authority.example.test', 'PUT', '/borrowed')
                request = True
            elif isinstance(event, DataReceived):
                assert request and event.stream_id == 1 and not event.stream_ended and event.data == b'a', event
                peer.flush()
                return
        peer.flush()
    raise AssertionError('original upload did not write one byte')


def require_retirement(peer, mode):
    drains = []
    resets = []
    while item := next_frame(peer):
        frame, _ = item
        assert not isinstance(frame, (DataFrame, HeadersFrame)), frame
        if isinstance(frame, GoAwayFrame):
            drains.append((frame.last_stream_id, frame.error_code))
        if isinstance(frame, RstStreamFrame):
            resets.append(frame.stream_id)
    assert drains == [(0, 0)], drains
    assert resets in ([], [1]) and (mode != 'peer' or not resets), resets


def exercise(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        with application(binary, 'resolver-upload', mode, str(listener.getsockname()[1])) as child:
            with listener.accept()[0] as connection:
                peer = Peer(connection)
                original_upload(peer)
                assert select.select([child.stdout], [], [], 8)[0], 'borrowed producer did not reach DNS publication'
                assert child.stdout.readline() == b'H2 DNS UPLOAD SEALED\n'
                if mode == 'peer':
                    peer.wire.reset_stream(1, error_code=8)
                    peer.flush()
                require_retirement(peer, mode)
            expect_exit(child, f'PASS resolver upload {mode}'.encode('ascii'))
        assert not select.select([listener], [], [], 0)[0], 'stopped request unexpectedly redialed'
    print(f'PASS exercise DNS upload {mode}: one retired byte, exact callback rejects self-wait, no replay')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_resolver_upload_interop.py <h2_loopback>; assertions required')
    for case in ('deadline', 'peer', 'token', 'token-capped'):
        exercise(sys.argv[1], case)
