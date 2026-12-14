"""Real independent H2 peer: draining keeps the admitted stream, revocation does not."""
import select
import socket
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import RequestReceived, StreamReset
from h2.settings import SettingCodes, Settings
from hyperframe.frame import Frame, GoAwayFrame

from h2_drain_interop import PREFACE, receive_exact
from http_interop import application, expect_exit


def finish_old(codec):
    codec.send_data(1, b'\x00\xffk')
    codec.send_headers(1, [('x-final', 'kept')], end_stream=True)


def handle_head(event, codec, seen, security):
    path = dict(event.headers)[':path']
    identity = (event.stream_id, path)
    seen.append(identity)
    if identity == (1, '/old'):
        codec.send_headers(1, [(':status', '200'), ('content-length', '3')])
        if security:
            finish_old(codec)
    elif security and identity == (3, '/sibling'):
        codec.send_headers(3, [(':status', '204')], end_stream=True)
    else:
        raise AssertionError(f'unexpected admitted request: {identity}')


def serve(peer, security):
    codec = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    codec.local_settings = Settings(client=False, initial_values={SettingCodes.MAX_CONCURRENT_STREAMS: 1})
    assert receive_exact(peer, len(PREFACE)) == PREFACE
    codec.receive_data(PREFACE)
    codec.initiate_connection()
    peer.sendall(codec.data_to_send())
    seen = []
    drained = False
    try:
        while (header := receive_exact(peer, 9, first=True)) is not None:
            frame, size = Frame.parse_frame_header(memoryview(header))
            payload = receive_exact(peer, size)
            if isinstance(frame, GoAwayFrame):
                frame.parse_body(memoryview(payload))
                assert not drained and seen == [(1, '/old')]
                assert (frame.last_stream_id, frame.error_code) == (0, 0)
                assert not security
                # hyper-h2 treats received GOAWAY as full connection shutdown.
                # Parse it above but retain its codec for the admitted stream.
                finish_old(codec)
                drained = True
            else:
                for event in codec.receive_data(header + payload):
                    if isinstance(event, RequestReceived):
                        assert not drained
                        handle_head(event, codec, seen, security)
                    if isinstance(event, StreamReset):
                        assert security and event.stream_id == 3, event
            pending = codec.data_to_send()
            if pending:
                peer.sendall(pending)
    except ConnectionResetError:
        assert security, 'graceful retirement reset the connection'
    assert seen == ([(1, '/old'), (3, '/sibling')] if security else [(1, '/old')])
    assert drained == (not security)


def verify(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, f'generation-{mode}', str(port)) as child:
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(8)
                serve(connection, mode == 'security')
            expect_exit(child, f'PASS h2c generation-{mode}'.encode())
        assert not select.select([listener], [], [], 0)[0], 'a replacement socket hid the old connection state'
    print(f'PASS h2 generation {mode}: exact stream IDs, no replacement dial and real TCP terminal')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_generation_interop.py <h2_loopback executable>; assertions must be enabled')
    for selected in ('graceful', 'security'):
        verify(sys.argv[1], selected)
