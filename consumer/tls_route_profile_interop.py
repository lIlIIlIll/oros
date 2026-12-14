#!/usr/bin/env python3
"""Independent external-use proof for prepared TLS client route profiles.

The client under test is the Oros example binary in ``examples/tls_alpn_loopback``
(its ``--profile`` and ``--profile-tickets`` modes). The peer is Python's own
``ssl`` implementation plus ``hyper-h2``: a different TLS stack on a real TCP
listener, so no part of the exchange is scripted inside the client.

Every scenario is permit-gated: the peer withholds the client's next permit
until it observed the step being permitted. Retirement is therefore proven
across the peer's real raw-endpoint close, not asserted by the client alone.

Cases per TLS version:

``h1``         explicit HTTP/1.1 profile
``h2``         explicit HTTP/2 profile
``adaptive-h2``/``adaptive-h1``  h2-first adaptive profile, both selections
``tickets``    same origin/provider/port epoch partition (see below)

Each profile case asserts: one real exchange on the published profile; a sibling
lease released before use refuses its assembly with zero dials; an invalid new
trust configuration is refused by the real provider without touching the live
wire; ``retire()`` succeeds while the admitted duplex is live; that duplex still
completes an exchange; it does not claim physical retirement before the peer
closes the raw endpoint; it does claim it afterwards.

``tickets`` performs both a successful and a failed offline preparation before
the second handshake from the original epoch. It must still resume; the fresh
epoch must not. Separate mTLS cases require the exact configured client leaf.
"""
import argparse
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (ConnectionTerminated, DataReceived, RequestReceived, ResponseReceived,
                       SettingsAcknowledged, StreamEnded)
from tls_native_interop import HOST, LOOP, material  # noqa: E402  (shared fixture directory)
from https_interop import client_material

PAYLOAD = bytes([0xA5]) * 32


def version_name(version):
    return 'TLSv1.3' if version is ssl.TLSVersion.TLSv1_3 else 'TLSv1.2'


def serve_h1(peer, version, *, resume=None, count=1):
    """Answer `count` HTTP/1.1 requests on one connection without closing TLS."""
    for index in range(count):
        request = bytearray()
        while b'\r\n\r\n' not in request:
            chunk = peer.recv(2048)
            assert chunk and len(request) < 16384, 'incomplete HTTP/1.1 request'
            request.extend(chunk)
        lines = request.split(b'\r\n')
        assert lines[0] == b'GET /binary HTTP/1.1', lines[0]
        assert peer.version() == version, (peer.version(), version)
        if index == 0 and resume is not None:
            assert peer.session_reused == resume, (peer.session_reused, resume, 'peer resumption verdict')
        peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % len(PAYLOAD) + PAYLOAD)


class H2Session:
    """One server-side HTTP/2 connection that survives several exchanges.

    `respond` answers exactly `count` further requests and returns; `await_goaway`
    then requires the orderly client GOAWAY. Keeping one object is what makes a
    second exchange on the same authenticated connection observable.
    """

    def __init__(self, peer, authority):
        self.peer = peer
        self.authority = authority
        self.wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
        self.wire.initiate_connection()
        self.peer.sendall(self.wire.data_to_send())
        self.answered = set()
        self.acked = False

    def respond(self, count=1):
        done = 0
        while done < count:
            data = self.peer.recv(16384)
            assert data, 'TLS EOF before the expected HTTP/2 request'
            for event in self.wire.receive_data(data):
                if isinstance(event, RequestReceived):
                    fields = dict(event.headers)
                    assert (fields[':method'], fields[':scheme'], fields[':authority']) == (
                        'GET', 'https', self.authority)
                    assert fields.get(':path'), fields
                elif isinstance(event, SettingsAcknowledged):
                    self.acked = True
                elif isinstance(event, StreamEnded):
                    assert event.stream_id not in self.answered, event.stream_id
                    self.wire.send_headers(event.stream_id, [(':status', '200')])
                    self.wire.send_data(event.stream_id, PAYLOAD, end_stream=True)
                    self.answered.add(event.stream_id)
                    done += 1
                elif isinstance(event, ConnectionTerminated):
                    raise AssertionError('GOAWAY before the expected exchange')
            pending = self.wire.data_to_send()
            if pending:
                self.peer.sendall(pending)

    def await_goaway(self):
        while True:
            data = self.peer.recv(16384)
            assert data, 'TLS EOF before h2 GOAWAY'
            for event in self.wire.receive_data(data):
                if isinstance(event, ConnectionTerminated):
                    assert self.answered and self.acked and event.error_code == 0
                    return
            pending = self.wire.data_to_send()
            if pending:
                self.peer.sendall(pending)


class Peer:
    """One TCP listener plus the permit channel that gates the client's steps."""

    def __init__(self, binary, work, mode, alpn, version, *, mutual=False):
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.minimum_version = self.context.maximum_version = version
        self.context.load_cert_chain(work / 'server.pem', work / 'server.key')
        if alpn:
            self.context.set_alpn_protocols([alpn])
        if mutual:
            self.context.load_verify_locations(cafile=work / 'root.pem')
            self.context.verify_mode = ssl.CERT_REQUIRED
        self.listener = socket.socket()
        self.listener.settimeout(20)
        self.listener.bind((LOOP, 0))
        self.listener.listen(4)
        self.port = self.listener.getsockname()[1]
        credentials = [str(work / 'client-root.der'), str(work / 'client-root.pk8')] if mutual else []
        self.process = subprocess.Popen(
            [str(binary), '--profile-tickets' if mode == 'tickets' else '--profile',
             f'https://{HOST}:{self.port}/binary', str(work / 'root.der'), str(work / 'hosts'),
             *(('tickets',) if mode == 'tickets' else (mode.split('-')[0], 'ok')), *credentials],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        self.lines = []

    def permit(self):
        """Allow the client to continue past the step just observed."""
        # One permit line; the client's console reader is line-buffered.
        self.process.stdin.write('1\n')
        self.process.stdin.flush()

    def expect(self, marker):
        while True:
            line = self.process.stdout.readline()
            assert line, f'client exited before {marker!r}: {self.lines[-8:]}'
            self.lines.append(line.rstrip('\n'))
            if line.startswith(marker):
                return line.rstrip('\n')

    def accept(self):
        raw, _ = self.listener.accept()
        raw.settimeout(20)
        return raw

    def finish(self):
        """Drain the same buffered text stream the gates read, then judge exit.

        `communicate()` would read the raw descriptor underneath the wrapper's
        buffer and drop an already-buffered final line.
        """
        while True:
            line = self.process.stdout.readline()
            if not line:
                break
            self.lines.append(line.rstrip('\n'))
        self.process.wait(timeout=40)
        stderr = self.process.stderr.read()
        if self.process.returncode != 0:
            raise AssertionError((self.process.returncode, self.lines[-12:], stderr[-1500:]))
        return self.lines

    def no_extra_dial(self):
        self.listener.setblocking(False)
        try:
            extra, _ = self.listener.accept()
        except BlockingIOError:
            return
        extra.close()
        raise AssertionError('a second dial reached the independent peer')

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        self.listener.close()


def case(binary, work, version, kind, alpn, *, mutual=False):
    """An explicit HTTP/1.1 or HTTP/2 profile.

    `alpn` is None for the explicit HTTP/1.1 role: that profile correctly offers
    no ALPN at all, so the peer must select nothing.
    """
    peer = Peer(binary, work, kind, alpn, version, mutual=mutual)
    h2 = kind == 'h2'
    label = 'absent' if alpn is None else alpn
    try:
        prepared = peer.expect('PROFILE prepared')
        assert prepared.startswith(f'PROFILE prepared kind={kind}'), prepared
        with peer.accept() as raw:
            with peer.context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                assert tls.selected_alpn_protocol() == alpn, (tls.selected_alpn_protocol(), alpn)
                if mutual:
                    assert tls.getpeercert(binary_form=True) == (work / 'client-root.der').read_bytes()
                if h2:
                    wire = H2Session(tls, f'{HOST}:{peer.port}')
                    wire.respond()
                else:
                    serve_h1(tls, version_name(version))
                assert peer.expect('SIBLING refused=true dials=0')
                rejected = peer.expect('REJECT-INDEPENDENT')
                # The real native archive rejects the DER: status 6 is its own
                # invalid-certificate code, and preparing must not dial.
                assert ('ProviderFailure' in rejected and 'status=6' in rejected
                        and 'dials=0' in rejected), rejected
                # retire() runs here, while this admitted duplex is still live.
                peer.expect('READY retire')
                peer.permit()
                peer.expect('SEALED retired=false pending=true')
                # The admitted duplex still completes an exchange after the seal.
                if h2:
                    wire.respond()
                else:
                    serve_h1(tls, version_name(version))
                peer.expect('EXCHANGE live')
                peer.expect('READY close')
                if h2:
                    peer.expect('SHUTDOWN queued')
                    wire.await_goaway()
                peer.permit()
                # Raw endpoint close only: the wrapped socket owns the
                # descriptor, so this is a plain TCP shutdown with no TLS
                # close_notify.
                tls.shutdown(socket.SHUT_RDWR)
                peer.expect('TERMINAL physical=true')
                peer.expect('RETIRED final=true')
        peer.no_extra_dial()
        lines = peer.finish()
    finally:
        peer.close()
    assert any(line.startswith('PASS profile kind=') for line in lines), lines
    print(f'PASS prepared profile {kind} {version.name} peer_alpn={label} '
          f'exchange=live-after-seal sibling=refused-predial trust-refusal=native dials=1 '
          f'mutual={mutual} retirement=after-raw-eof', flush=True)


def case_adaptive(binary, work, version, alpn):
    """The h2-first adaptive profile: the seal happens after the selection has
    already produced the admitted duplex, and that duplex still exchanges."""
    peer = Peer(binary, work, 'adaptive', alpn, version)
    h2 = alpn == 'h2'
    try:
        assert peer.expect('PROFILE prepared').startswith('PROFILE prepared kind=adaptive')
        with peer.accept() as raw:
            with peer.context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                assert tls.selected_alpn_protocol() == alpn, (tls.selected_alpn_protocol(), alpn)
                assert peer.expect('ADAPTIVE protocol=').split('=')[1] == alpn
                peer.expect('READY retire')
                peer.permit()
                peer.expect('SEALED retired=false pending=true')
                assert peer.expect('SIBLING refused=true dials=0')
                rejected = peer.expect('REJECT-INDEPENDENT')
                assert ('ProviderFailure' in rejected and 'status=6' in rejected
                        and 'dials=0' in rejected), rejected
                if h2:
                    wire = H2Session(tls, f'{HOST}:{peer.port}')
                    wire.respond()
                else:
                    serve_h1(tls, version_name(version))
                peer.expect('EXCHANGE live')
                peer.expect('READY close')
                if h2:
                    peer.expect('SHUTDOWN queued')
                    wire.await_goaway()
                peer.permit()
                tls.shutdown(socket.SHUT_RDWR)
                peer.expect('TERMINAL physical=true')
                peer.expect('RETIRED final=true')
        peer.no_extra_dial()
        lines = peer.finish()
    finally:
        peer.close()
    assert any(line.startswith('PASS profile kind=adaptive') for line in lines), lines
    print(f'PASS prepared profile adaptive {version.name} peer_alpn={alpn} '
          'exchange=live-after-seal sibling=refused-predial trust-refusal=native dials=1 '
          'retirement=after-raw-eof', flush=True)


def tickets(binary, work, version):
    """Same origin/provider/port: the same epoch resumes, a fresh epoch does not."""
    peer = Peer(binary, work, 'tickets', None, version)
    try:
        epoch = peer.expect('PROFILE prepared kind=h1').split('epoch=')[1]
        # Both connections of the same prepared epoch are served, in order:
        # the first is a full handshake, the second must resume.
        with peer.accept() as raw:
            with peer.context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                serve_h1(tls, version_name(version), resume=False)
                tls.unwrap().close()
        line = peer.expect('TICKET conn=1')
        assert f'epoch={epoch}' in line, (line, epoch)
        fresh_epoch = peer.expect('PROFILE prepared kind=h1').split('epoch=')[1]
        assert fresh_epoch != epoch, (fresh_epoch, epoch)
        rejected = peer.expect('REJECT-INDEPENDENT kind=tickets')
        assert 'ProviderFailure' in rejected and 'status=6' in rejected and 'dials=0' in rejected, rejected
        with peer.accept() as raw:
            with peer.context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                serve_h1(tls, version_name(version), resume=True)
                tls.unwrap().close()
        line = peer.expect('TICKET conn=2')
        assert f'epoch={epoch}' in line, (line, epoch)
        peer.expect('RETIRED epoch=' + epoch)
        with peer.accept() as raw:
            with peer.context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                serve_h1(tls, version_name(version), resume=False)
                tls.unwrap().close()
        line = peer.expect('TICKET conn=3')
        assert f'epoch={fresh_epoch}' in line, (line, fresh_epoch)
        peer.expect('RETIRED epoch=' + fresh_epoch)
        peer.no_extra_dial()
        lines = peer.finish()
    finally:
        peer.close()
    assert any(line.startswith('PASS tickets') for line in lines), lines
    print(f'PASS prepared-profile tickets {version.name}: 3 fresh TCP connections on one '
          f'origin/provider/port; epoch {epoch} resumed its second connection, fresh epoch '
          f'{fresh_epoch} did not; successful and failed offline validation left old tickets reusable', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('consumer', type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='oros-route-profile-') as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        for conversion in (
            ('x509', '-in', 'client-root.pem', '-outform', 'DER', '-out', 'client-root.der'),
            ('pkcs8', '-topk8', '-nocrypt', '-in', 'client-root.key', '-outform', 'DER', '-out', 'client-root.pk8'),
        ):
            subprocess.run(['openssl', *conversion], cwd=work, stdin=subprocess.DEVNULL, capture_output=True,
                           check=True)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n', encoding='ascii')
        for version in (ssl.TLSVersion.TLSv1_3, ssl.TLSVersion.TLSv1_2):
            # The explicit HTTP/1.1 role offers no ALPN; explicit HTTP/2 strictly
            # offers h2. The adaptive profile offers the h2-first pair, and the
            # peer's own selection is pinned per case.
            case(binary, work, version, 'h1', None)
            case(binary, work, version, 'h2', 'h2')
            case_adaptive(binary, work, version, 'h2')
            case_adaptive(binary, work, version, 'http/1.1')
            case(binary, work, version, 'h1', None, mutual=True)
            case(binary, work, version, 'h2', 'h2', mutual=True)
        for version in (ssl.TLSVersion.TLSv1_3, ssl.TLSVersion.TLSv1_2):
            tickets(binary, work, version)
    print('PASS prepared TLS route profiles: published-profile exchanges, lease-sealed '
          'sibling refusal without a dial, real native trust refusal, retirement only after '
          'the raw endpoint closed, epoch-partitioned tickets', flush=True)


if __name__ == '__main__':
    sys.exit(main())
