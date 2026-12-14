"""Verify the bound shared by two TLS HTTP/2 server admission generations."""
import select
import ssl
import subprocess
import sys
import tempfile
from pathlib import Path

from hpack import Decoder, Encoder
from hyperframe.frame import DataFrame, GoAwayFrame, HeadersFrame, SettingsFrame

from h2_drain_interop import PREFACE, receive_exact
from h2_interop import frame_on
from http_interop import application, expect_exit
from https_interop import client_material
from server_rotation_interop import connected
from tls_native_interop import HOST, material


def request(encoder, stream, path, authority):
    fields = [(':method', 'GET'), (':scheme', 'https'), (':path', path), authority]
    return HeadersFrame(stream, data=encoder.encode(fields), flags=['END_HEADERS', 'END_STREAM']).serialize()


def held_prefix(peer):
    peer.sendall(PREFACE + SettingsFrame(0).serialize() + request(Encoder(), 1, '/held',
                                                               (':authority', HOST.upper() + ':443')))
    decoder = Decoder()
    responded = False
    while True:
        header = receive_exact(peer, 9)
        size = int.from_bytes(header[:3], 'big')
        if header[3] == 0:
            assert responded and header == b'\x00\x00\x03\x00\x00\x00\x00\x00\x01'
            assert receive_exact(peer, 1) == b'a'
            return
        body = receive_exact(peer, size)
        if header[3] == 1:
            assert not responded and dict(decoder.decode(body)) == {':status': '200'}
            responded = True


def successor_before_permit(peer):
    encoder, decoder = Encoder(), Decoder()
    peer.sendall(PREFACE + SettingsFrame(0).serialize() + request(encoder, 1, '/same', ('host', HOST)) +
                 request(encoder, 3, '/different', (':authority', 'other.example.test')))
    opened, data = [], bytearray()
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, HeadersFrame):
            assert dict(decoder.decode(frame.data)) == {':status': '200'}
            opened.append(frame.stream_id)
        elif isinstance(frame, DataFrame):
            assert frame.stream_id == 3, 'equivalent authority sent DATA before the old receipt retired'
            data.extend(frame.data)
            if 'END_STREAM' in frame.flags:
                assert opened == [1, 3] and data == b'xyz', (opened, data)
                return
        else:
            assert isinstance(frame, SettingsFrame), frame
    raise AssertionError('successor closed without servicing the independent authority')


def final_frames(peer, stream, body, last_stream):
    data, ended, goaways = bytearray(), False, []
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, DataFrame):
            assert frame.stream_id == stream and not ended
            data.extend(frame.data)
            ended = 'END_STREAM' in frame.flags
        elif isinstance(frame, GoAwayFrame):
            goaways.append((frame.last_stream_id, frame.error_code))
        else:
            assert isinstance(frame, SettingsFrame), frame
    assert data == body and ended and goaways == [(last_stream, 0)], (data, ended, goaways)
    peer.unwrap().close()


def exercise(binary, work):
    paths = [work / 'root.der', work / 'server.der', work / 'server.pk8']
    with application(binary, '--serve-outbound-budget', *paths, stdin=subprocess.PIPE) as child:
        assert select.select([child.stdout], [], [], 8)[0], 'no listener readiness'
        port = int(child.stdout.readline())
        with connected(work, port, ssl.TLSVersion.TLSv1_2, 'h2', identity=False) as old:
            held_prefix(old)
            with connected(work, port, ssl.TLSVersion.TLSv1_3, 'h2', identity=False) as fresh:
                successor_before_permit(fresh)
                child.stdin.write(b'1')
                child.stdin.close()
                child.stdin = None
                assert receive_exact(old, 2) == b'bc'
                final_frames(fresh, 1, b'new', 3)
            final_frames(old, 1, b'', 1)
        expect_exit(child, b'PASS shared TLS HTTP/2 outbound budget')
    print('PASS server outbound: TLS 1.2/1.3 on one listener, canonical :authority/Host shared cap, '
          'different authority completes before permit, same authority succeeds after actual retirement')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_outbound_budget_tls_interop.py <https_loopback>; assertions required')
    with tempfile.TemporaryDirectory(prefix='oros-h2-server-outbound-') as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        exercise(Path(sys.argv[1]).resolve(strict=True), work)
