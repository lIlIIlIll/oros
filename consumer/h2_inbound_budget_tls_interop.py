"""A retired TLS HTTP/2 connection's detached body keeps its authority charge."""
import select
import ssl
import subprocess
import sys
import tempfile
from pathlib import Path

from hpack import Decoder, Encoder
from hyperframe.frame import (DataFrame, GoAwayFrame, HeadersFrame, PingFrame, RstStreamFrame,
                              SettingsFrame, WindowUpdateFrame)

from h2_drain_interop import PREFACE
from h2_interop import frame_on
from http_interop import application, expect_exit
from https_interop import client_material
from server_rotation_interop import connected
from tls_native_interop import HOST, material


def message(encoder, stream, path, authority, payload):
    fields = [(':method', 'POST'), (':scheme', 'https'), (':path', path), authority,
              ('content-length', str(len(payload)))]
    return (HeadersFrame(stream, data=encoder.encode(fields), flags=['END_HEADERS']).serialize() +
            DataFrame(stream, data=payload, pad_length=1, flags=['PADDED', 'END_STREAM']).serialize())


def old_exchange(peer):
    peer.sendall(PREFACE + SettingsFrame(0).serialize() +
                 message(Encoder(), 1, '/held', (':authority', HOST.upper() + ':443'), b'abc'))
    reply(peer, Decoder(), 1)
    disconnect(peer, 1)


def refuse_same_authority(peer, encoder):
    opaque = b'held-cap'
    peer.sendall(PREFACE + SettingsFrame(0).serialize() +
                 message(encoder, 1, '/same', ('host', HOST), b'x') +
                 PingFrame(0, opaque_data=opaque).serialize())
    resets, credits = [], []
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, RstStreamFrame):
            resets.append((frame.stream_id, frame.error_code))
        elif isinstance(frame, WindowUpdateFrame):
            credits.append((frame.stream_id, frame.window_increment))
        elif isinstance(frame, PingFrame):
            assert 'ACK' in frame.flags and frame.opaque_data == opaque
            assert resets == [(1, 7)] and credits == [(0, 3)], (resets, credits)
            return
        else:
            assert isinstance(frame, SettingsFrame), frame
    raise AssertionError('equivalent origin did not refuse while the old body owned its padded frame')


def reply(peer, decoder, stream):
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, HeadersFrame):
            assert frame.stream_id == stream and 'END_STREAM' in frame.flags and 'END_HEADERS' in frame.flags
            assert dict(decoder.decode(frame.data)) == {':status': '204'}
            return
        assert isinstance(frame, (SettingsFrame, WindowUpdateFrame)), frame
    raise AssertionError('expected a complete 204 on the admitted stream')


def disconnect(peer, last):
    goaways = []
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, GoAwayFrame):
            goaways.append((frame.last_stream_id, frame.error_code))
        else:
            assert isinstance(frame, (SettingsFrame, WindowUpdateFrame)), frame
    assert goaways == [(last, 0)], goaways
    peer.unwrap().close()


def exercise(binary, work):
    paths = [work / 'root.der', work / 'server.der', work / 'server.pk8']
    with application(binary, '--serve-inbound-budget', *paths, stdin=subprocess.PIPE) as child:
        assert select.select([child.stdout], [], [], 8)[0], 'no listener readiness'
        port = int(child.stdout.readline())
        with connected(work, port, ssl.TLSVersion.TLSv1_2, 'h2', identity=False) as old:
            old_exchange(old)
        with connected(work, port, ssl.TLSVersion.TLSv1_3, 'h2', identity=False) as fresh:
            encoder, decoder = Encoder(), Decoder()
            refuse_same_authority(fresh, encoder)
            fresh.sendall(message(encoder, 3, '/different', (':authority', 'independent.test'), b'd'))
            child.stdin.write(b'1')
            child.stdin.close()
            child.stdin = None
            reply(fresh, decoder, 3)
            assert select.select([child.stdout], [], [], 8)[0], 'missing detached read completion'
            assert child.stdout.readline() == b'OLD BODY RETIRED\n'
            fresh.sendall(message(encoder, 5, '/recovered', (':authority', HOST), b'r'))
            reply(fresh, decoder, 5)
            disconnect(fresh, 5)
        expect_exit(child, b'PASS shared TLS HTTP/2 inbound budget')
    print('PASS exercise listener: one TLS read, canonical authority across TLS 1.2/1.3, detached ownership and reuse')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_inbound_budget_tls_interop.py <https_loopback>; assertions required')
    with tempfile.TemporaryDirectory(prefix='oros-h2-server-inbound-') as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        exercise(Path(sys.argv[1]).resolve(strict=True), work)
