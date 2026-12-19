"""Rotate a running Oros listener with a separate TCP control handshake."""
import selectors
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path

from hpack import Decoder, Encoder
from hyperframe.frame import GoAwayFrame, HeadersFrame, PingFrame, SettingsFrame

from h2_drain_interop import PREFACE
from h2_interop import frame_on

from https_interop import client_material
from tls_native_interop import HOST, LOOP, material


def tls_context(work, version, protocol, *, identity=True):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = context.maximum_version = version
    context.load_verify_locations(cafile=work / 'root.pem')
    if identity:
        context.load_cert_chain(work / 'client-root.pem', work / 'client-root.key')
    context.set_alpn_protocols([protocol])
    return context


@contextmanager
def connected(work, port, version, protocol='http/1.1', *, identity=True):
    context = tls_context(work, version, protocol, identity=identity)
    with socket.create_connection((LOOP, port), timeout=8) as raw:
        with context.wrap_socket(raw, server_hostname=HOST, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == protocol
            yield peer


def request(path, *, close=False):
    return (f'GET {path} HTTP/1.1\r\nHost: {HOST}\r\n' + ('Connection: close\r\n' if close else '') + '\r\n').encode('ascii')


def read_head(wire):
    assert wire.readline(128) == b'HTTP/1.1 204 No Content\r\n'
    headers = []
    while (line := wire.readline(256)) != b'\r\n':
        assert line
        headers.append(line.lower())
    return headers


def read_terminal(peer):
    with peer.makefile('rb') as wire:
        assert b'connection: close\r\n' in read_head(wire)
        assert wire.read(1) == b''
    peer.unwrap().close()


def removed_protocol(work, endpoint):
    try:
        with connected(work, endpoint, ssl.TLSVersion.TLSv1_2) as stale:
            stale.sendall(request('/forbidden', close=True))
            assert stale.recv(1) == b'', 'removed TLS version gained HTTP authority'
    except (ssl.SSLError, ConnectionResetError):
        pass
    else:
        raise AssertionError('removed TLS version completed a handshake')


def peer_ports(child):
    with selectors.DefaultSelector() as ready:
        ready.register(child.stdout, selectors.EVENT_READ)
        assert ready.select(9), 'server did not publish the two bound ports'
    return map(int, child.stdout.readline().split())


def control_command(command, peer, wire, expected):
    peer.sendall(command)
    actual = wire.readline(128)
    assert actual == expected + b'\n', (command, expected, actual)


def wait_admission(probe, wire, count, generation):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        probe.sendall(b'B')
        state, connections, _, _, current = wire.readline(128).split()
        assert state == b'LIVE' and int(current) == generation
        if int(connections) == count:
            return
    raise AssertionError(f'listener did not account for {count} accepted sockets')


def finish_sealed_peer(peer, wire):
    # A seal can interrupt the pending request read, or precede that read
    # and start a graceful TLS shutdown. In the latter case the server owns
    # the slot until it receives our reciprocal close_notify.
    try:
        assert wire.read(1) == b'', 'sealed connection survived rotation'
    except (ssl.SSLEOFError, ConnectionResetError):
        return
    peer.unwrap().close()


def finish_idle_http1(work, endpoint, probe, control):
    with connected(work, endpoint, ssl.TLSVersion.TLSv1_3) as fresh, fresh.makefile('rb') as wire:
        fresh.sendall(request('/fresh'))
        assert b'connection: close\r\n' not in read_head(wire)
        control_command(b'G', probe, control, b'ROTATED 3')
        finish_sealed_peer(fresh, wire)
        wait_admission(probe, control, 0, 3)

def exercise_http1(binary, work, command):
    args = [binary, '--serve-rotating', work / 'root.der', work / 'server.der', work / 'server.pk8']
    with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            endpoint, control = peer_ports(child)
            with socket.create_connection((LOOP, control), timeout=9) as probe, probe.makefile('rb') as wire:
                with connected(work, endpoint, ssl.TLSVersion.TLSv1_2) as held:
                    held.sendall(request('/hold') + request('/forbidden'))
                    control_command(b'H', probe, wire, b'HELD')
                    control_command(command, probe, wire, b'ROTATED 2')
                    removed_protocol(work, endpoint)
                    with connected(work, endpoint, ssl.TLSVersion.TLSv1_3) as fresh:
                        fresh.sendall(request('/fresh', close=True))
                        read_terminal(fresh)
                    if command == b'G':
                        control_command(b'R', probe, wire, b'RELEASED')
                        read_terminal(held)
                    else:
                        control_command(b'C', probe, wire, b'CANCELLED')
                        try:
                            assert held.recv(1) == b'', 'revoked handler sent a response'
                        except (ssl.SSLEOFError, ConnectionResetError):
                            pass
                        finish_idle_http1(work, endpoint, probe, wire)
                ending = b'CLOSED 0 0 0 2' if command == b'G' else b'CLOSED 0 0 0 3'
                control_command(b'Q', probe, wire, ending)
            assert child.wait(timeout=9) == 0, child.stderr.read()[-2000:]
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    mode = 'security' if command == b'S' else 'graceful'
    print(f'PASS exercise_http1 {mode}: pinned TLS 1.2, fresh TLS 1.3 on same listener, sealed pipeline, zero returned owners')


def h2_head(encoder, sid, path):
    fields = [(':method', 'GET'), (':scheme', 'https'), (':authority', HOST), (':path', path)]
    return HeadersFrame(sid, data=encoder.encode(fields), flags=['END_HEADERS', 'END_STREAM'])


def drain_http2(held, encoder, probe, control):
    decoder = Decoder()
    while True:
        frame = frame_on(held)
        assert frame is not None, 'connection ended before graceful GOAWAY'
        if isinstance(frame, GoAwayFrame):
            assert frame.last_stream_id == 1 and frame.error_code == 0
            break
        assert not isinstance(frame, HeadersFrame), 'held handler responded early'
    held.sendall(h2_head(encoder, 3, '/forbidden').serialize() + PingFrame(0, opaque_data=b'rotation').serialize())
    while True:
        frame = frame_on(held)
        assert frame is not None and not isinstance(frame, HeadersFrame)
        if isinstance(frame, PingFrame):
            assert 'ACK' in frame.flags and frame.opaque_data == b'rotation'
            break
    control_command(b'R', probe, control, b'RELEASED')
    responses = []
    while (frame := frame_on(held)) is not None:
        if isinstance(frame, HeadersFrame):
            assert 'END_STREAM' in frame.flags
            responses.append((frame.stream_id, dict(decoder.decode(frame.data))[':status']))
    assert responses == [(1, '204')]
    held.unwrap().close()


def request_h2(peer):
    peer.sendall(PREFACE + SettingsFrame(0).serialize() + h2_head(Encoder(), 1, '/fresh').serialize())
    while (frame := frame_on(peer)) is not None:
        if isinstance(frame, HeadersFrame):
            assert frame.stream_id == 1 and 'END_STREAM' in frame.flags
            assert dict(Decoder().decode(frame.data))[':status'] == '204'
            return True
    return False


def verify_required_auth(work, endpoint):
    try:
        with connected(work, endpoint, ssl.TLSVersion.TLSv1_3, 'h2', identity=False) as denied:
            assert not request_h2(denied), 'required mTLS accepted an anonymous HTTP/2 request'
    except (ssl.SSLError, ConnectionResetError, BrokenPipeError):
        pass
    with connected(work, endpoint, ssl.TLSVersion.TLSv1_3, 'h2') as authenticated:
        assert request_h2(authenticated)


def verify_restored_auth(work, endpoint, probe, control):
    control_command(b'A', probe, control, b'ROTATED 3')
    with connected(work, endpoint, ssl.TLSVersion.TLSv1_3, 'h2', identity=False) as restored:
        assert request_h2(restored)


def exercise_http2(binary, work, command):
    args = [binary, '--serve-rotating', work / 'root.der', work / 'server.der', work / 'server.pk8']
    with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            endpoint, control = peer_ports(child)
            with socket.create_connection((LOOP, control), timeout=9) as probe, probe.makefile('rb') as wire:
                with connected(work, endpoint, ssl.TLSVersion.TLSv1_2, 'h2', identity=False) as held:
                    encoder = Encoder()
                    held.sendall(PREFACE + SettingsFrame(0).serialize() + h2_head(encoder, 1, '/hold').serialize())
                    control_command(b'H', probe, wire, b'HELD')
                    control_command(command, probe, wire, b'ROTATED 2')
                    if command == b'G':
                        verify_required_auth(work, endpoint)
                        drain_http2(held, encoder, probe, wire)
                    else:
                        control_command(b'C', probe, wire, b'CANCELLED')
                        try:
                            while (frame := frame_on(held)) is not None:
                                assert not isinstance(frame, HeadersFrame), 'revoked stream received response headers'
                        except (ssl.SSLEOFError, ConnectionResetError):
                            pass
                removed_protocol(work, endpoint)
                if command == b'G':
                    verify_restored_auth(work, endpoint, probe, wire)
                    control_command(b'Q', probe, wire, b'CLOSED 0 0 0 3')
                else:
                    with connected(work, endpoint, ssl.TLSVersion.TLSv1_3, 'h2') as fresh:
                        assert request_h2(fresh)
                    control_command(b'Q', probe, wire, b'CLOSED 0 0 0 2')
            assert child.wait(timeout=9) == 0, child.stderr.read()[-2000:]
        except (AssertionError, OSError) as failure:
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                raise failure
            raise AssertionError(child.stderr.read()[-3000:].decode(errors='replace')) from failure
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    mode = 'security' if command == b'S' else 'graceful'
    print(f'PASS exercise_http2 {mode}: pinned TLS 1.2 stream, fresh TLS 1.3 on same listener, zero returned owners')


@contextmanager
def rotating_peer(binary, work, mode='--serve-rotating'):
    args = [binary, mode, work / 'root.der', work / 'server.der', work / 'server.pk8']
    with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            endpoint, control = peer_ports(child)
            with socket.create_connection((LOOP, control), timeout=9) as probe, probe.makefile('rb') as wire:
                yield endpoint, probe, wire
            assert child.wait(timeout=9) == 0, child.stderr.read()[-2000:]
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


def confirmed_abort(wire):
    try:
        assert wire.recv(1) == b'', 'uncompleted TLS peer received data'
    except ConnectionResetError:
        pass


def exercise_pending(binary, work):
    with rotating_peer(binary, work) as (endpoint, probe, control), ExitStack() as owners:
        raw = owners.enter_context(socket.create_connection((LOOP, endpoint), timeout=8))
        wait_admission(probe, control, 1, 1)
        control_command(b'G', probe, control, b'ROTATED 2')
        revoked = owners.enter_context(socket.create_connection((LOOP, endpoint), timeout=8))
        wait_admission(probe, control, 2, 2)
        context = tls_context(work, ssl.TLSVersion.TLSv1_2, 'http/1.1')
        with context.wrap_socket(raw, server_hostname=HOST, suppress_ragged_eofs=False) as held:
            assert held.version() == 'TLSv1.2' and held.selected_alpn_protocol() == 'http/1.1'
            assert held.recv(1) == b'', 'late handshake admitted application data'
            held.unwrap().close()
        control_command(b'S', probe, control, b'ROTATED 3')
        confirmed_abort(revoked)
        with connected(work, endpoint, ssl.TLSVersion.TLSv1_3) as fresh:
            fresh.sendall(request('/fresh', close=True))
            read_terminal(fresh)
        control_command(b'Q', probe, control, b'CLOSED 0 0 0 3')
    print('PASS exercise_pending both: accepted TCP pins TLS policy; security retires a peer that sent no ClientHello')


def exercise_capacity(binary, work):
    with rotating_peer(binary, work) as (endpoint, probe, control), ExitStack() as owners:
        sockets = []
        for generation in range(1, 65):
            sockets.append(owners.enter_context(socket.create_connection((LOOP, endpoint), timeout=8)))
            wait_admission(probe, control, generation, generation)
            if generation < 64:
                control_command(b'G', probe, control, f'ROTATED {generation + 1}'.encode())
        control_command(b'L', probe, control, b'REFUSED 64 0 64 64')
        sockets.pop(0).close()
        # Rotation refusal and its later resource sample are not atomic.
        # Observe the wire's removal and then its credential's reclamation
        # without letting another rotation or accept drive either step.
        deadline = time.monotonic() + 8
        previous = 64
        while time.monotonic() < deadline:
            probe.sendall(b'B')
            answer = control.readline(128)
            if answer == b'LIVE 63 0 63 64\n':
                break
            assert answer in (b'LIVE 64 0 64 64\n', b'LIVE 63 0 64 64\n'), answer
            connections = int(answer.split()[1])
            assert connections <= previous, answer
            previous = connections
        else:
            raise AssertionError('retired credential pin did not return without another accept')
        control_command(b'L', probe, control, b'ROTATED 65')
        assert time.monotonic() < deadline, 'replacement did not complete within the reclaim budget'
        sockets.append(owners.enter_context(socket.create_connection((LOOP, endpoint), timeout=8)))
        wait_admission(probe, control, 64, 65)
        control_command(b'Q', probe, control, b'CLOSED 0 0 0 65')
        for raw in sockets:
            confirmed_abort(raw)
    print('PASS exercise_capacity reclaim: refusal at 64, reclaim without another accept, 64 held sockets retired by close')


def exercise_rejected_update(binary, work):
    with rotating_peer(binary, work) as (endpoint, probe, control):
        control_command(b'I', probe, control, b'REFUSED 0 0 1 1')
        with connected(work, endpoint, ssl.TLSVersion.TLSv1_2) as original:
            original.sendall(request('/fresh', close=True))
            read_terminal(original)
        control_command(b'Q', probe, control, b'CLOSED 0 0 0 1')
    with rotating_peer(binary, work) as (_, probe, control):
        for generation in range(2, 82):
            control_command(b'G', probe, control, f'ROTATED {generation}'.encode())
            control_command(b'B', probe, control, f'LIVE 0 0 1 {generation}'.encode())
        control_command(b'Q', probe, control, b'CLOSED 0 0 0 81')
    print('PASS exercise_rejected_update closed: rejected key left the original generation active; 80 updates retained one')


def exercise_sole_slot(binary, work):
    with rotating_peer(binary, work, '--serve-rotation-sole-slot') as (endpoint, probe, control):
        for generation in range(2, 18):
            version = ssl.TLSVersion.TLSv1_2 if generation == 2 else ssl.TLSVersion.TLSv1_3
            with connected(work, endpoint, version) as old, old.makefile('rb') as wire:
                old.sendall(request('/fresh'))
                assert b'connection: close\r\n' not in read_head(wire)
                control_command(b'G', probe, control, f'ROTATED {generation}'.encode())
                finish_sealed_peer(old, wire)
                wait_admission(probe, control, 0, generation)
        control_command(b'Q', probe, control, b'CLOSED 0 0 0 17')
    print('PASS exercise_sole_slot reuse: accept and rotation reap the original connection; 16 next-generation exchanges')


def main(binary):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        exercise_http1(binary, work, b'G')
        exercise_http1(binary, work, b'S')
        exercise_http2(binary, work, b'G')
        exercise_http2(binary, work, b'S')
        exercise_pending(binary, work)
        exercise_capacity(binary, work)
        exercise_rejected_update(binary, work)
        exercise_sole_slot(binary, work)


if __name__ == '__main__':
    main(sys.argv[1])
