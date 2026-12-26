#!/usr/bin/env python3
"""Independent peer proof for client TLS generation publication (D-028).

The client under test is the Oros ``examples/https_loopback`` binary, driven only
through its public production surface:

``HttpTlsRouteProfile.prepareHttp11(...).prepareBinding()``, a raw
``HttpRoute``, ``HttpClient(route, binding, ...)`` and
``HttpClient.rotateTls(binding, mode: ...)``.

The peer is Python's own ``ssl`` stack on a real TCP listener. It records, per
accepted connection, the negotiated TLS version and the SNI it received; the
explicit HTTP/1.1 role offers no ALPN, and the peer asserts that none was
selected rather than accepting a fallback. Payload bytes answering each ``GET``
are tagged per generation (``0xA1``/``0xA2``/``0xA3``) and requested by the
client path ``?g=``, so a body held across a publication can only be the exact
older generation's bytes.

Scenarios (one client run each, permit-gated both ways):

``graceful``          Handshake-first race: the old TLS 1.2 generation answers a
                      body that is held open, so publication is only permitted
                      after its handshake and prefix are real. A newer
                      StrictTls13 generation is published; the held body must
                      finish with exact bytes, and only then does the old
                      generation's retirement receipt settle.
``buffered:<hex>``    The peer writes head, the whole body and a random trailing
                      sentinel in one write. The client consumes 4 body bytes
                      and must later reproduce the exact sentinel through
                      ``body.messageRemainder``: for a fixed-length body that
                      property comes only from the head parser's prefetched
                      tail, never from a fallback body read (which is bounded to
                      the remaining body length).
``security:<hex>``    Both older generations answer chunked bodies whose final
                      chunk and trailer arrive before the payload is consumed.
                      Each reader therefore holds a verified trailer with its
                      body still incomplete, so unread payload is demonstrably
                      client-side before the SecurityReplacement. Both must then
                      fail ``Closed(0)`` with no delivered byte, and the first
                      Graceful receipt must settle only at that replacement.
``connect:<port>``    Strict H1 prepared TLS through a foreign CONNECT proxy with
                      a live authenticated body at the Graceful cutover: the
                      tunneled body finishes exactly, the tunnel closes through
                      a peer-observed close_notify, and the replacement reopens
                      a new authenticated tunnel on TLS 1.3.
``connect-secure:<port>``  The same live authenticated tunnel, but the cutover
                      is a SecurityReplacement: the held body is revoked with
                      zero delivery and the peer observes an abrupt (not
                      close_notify) origin termination.
``publication-first`` An idle old connection is retired at publication time;
                      the next request uses the replacement generation.
``upgrade``           A real TLS-backed protocol switch: the upgraded duplex
                      stays the sole owner across publication and this client's
                      close, and the generation receipt settles only after that
                      owner's own final echo and EOF.
"""
from pathlib import Path
import os
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

from https_interop import client_material
from tls_native_interop import HOST, LOOP, material

PAYLOAD = bytes([0xA5]) * 32
# The proxy relays to an address the client cannot reach directly, so a direct
# origin dial would fail rather than silently pass.
ORIGIN_LOOP = '127.0.0.2'
VERSIONS = {'1.2': ssl.TLSVersion.TLSv1_2, '1.3': ssl.TLSVersion.TLSv1_3}
WITNESS_HEADER = 'X-Publication-Witness'


def body(fill, count=len(PAYLOAD)):
    return bytes([fill]) * count


def fixed_head(length=len(PAYLOAD)):
    return b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % length


def chunked_body(fill, witness, count=len(PAYLOAD)):
    """One chunk plus the final chunk and a witness trailer, in a single write."""
    return (b'%x\r\n' % count) + body(fill, count) + b'\r\n0\r\n' + \
        WITNESS_HEADER.encode() + b': ' + witness.encode() + b'\r\n\r\n'


def read_request(peer):
    """Read one GET and return its exact generation tag from `?g=`."""
    request = bytearray()
    while b'\r\n\r\n' not in request:
        chunk = peer.recv(2048)
        assert chunk and len(request) < 16384, 'incomplete HTTP/1.1 request'
        request.extend(chunk)
    lines = request.split(b'\r\n')
    assert lines[0] in (b'GET /binary?g=1 HTTP/1.1', b'GET /binary?g=2 HTTP/1.1',
                        b'GET /binary?g=3 HTTP/1.1'), lines[0]
    assert any(line.lower().startswith(b'host: ' + HOST.encode() + b':') for line in lines), lines
    return int(lines[0].split(b'=')[1].split(b' ')[0])


def assert_eof(tls, label):
    """The client destroyed this connection without close_notify: the peer sees
    a zero-length read or the provider's own abrupt-close classification."""
    try:
        assert tls.recv(1) == b'', f'{label}: bytes after destruction'
    except (ssl.SSLEOFError, ConnectionResetError):
        pass


def classify_close(tls):
    """Return the peer's own classification of how this TLS endpoint ended."""
    try:
        tls.unwrap().close()
        return 'close-notify'
    except ssl.SSLEOFError:
        return 'abrupt-eof'
    except ssl.SSLError as exc:
        return f'tls-error:{exc.reason}'
    except (ConnectionResetError, BrokenPipeError):
        return 'reset'


class Client:
    """The Oros binary plus the permit channel that gates each step."""

    def __init__(self, binary, work, mode, scenario, port):
        self.process = subprocess.Popen(
            [str(binary), mode, f'https://{HOST}:{port}/binary', str(work / 'root.der'), str(work / 'hosts'),
             scenario, 'ok'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        self.lines = []

    def permit(self):
        self.process.stdin.write('1\n')
        self.process.stdin.flush()

    def expect(self, marker):
        while True:
            line = self.process.stdout.readline()
            assert line, f'client exited before {marker!r}: {self.lines[-10:]}'
            self.lines.append(line.rstrip('\n'))
            if line.startswith(marker):
                return line.rstrip('\n')

    def finish(self):
        while True:
            line = self.process.stdout.readline()
            if not line:
                break
            self.lines.append(line.rstrip('\n'))
        self.process.wait(timeout=60)
        stderr = self.process.stderr.read()
        if self.process.returncode != 0:
            raise AssertionError((self.process.returncode, self.lines[-14:], stderr[-2000:]))
        return self.lines

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()


class Peer:
    """A real TLS listener that records what each connection actually negotiated."""

    def __init__(self, work):
        self.work = work
        self.listener = socket.socket()
        self.listener.settimeout(30)
        self.listener.bind((LOOP, 0))
        self.listener.listen(8)
        # One context per exact version: the first generation must negotiate
        # TLS 1.2 and every replacement TLS 1.3, and each is recorded as the
        # version the handshake really used.
        self.contexts = {}
        for name, version in VERSIONS.items():
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = context.maximum_version = version
            context.load_cert_chain(work / 'server.pem', work / 'server.key')
            context.set_servername_callback(self._sni)
            self.contexts[name] = context
        self.sni = []
        self.observed = []
        self.errors = []
        self.terminations = []

    def _sni(self, _socket, server_name, _context):
        self.sni.append(server_name)

    def accept(self, version, fill):
        raw, _ = self.listener.accept()
        raw.settimeout(30)
        name = '1.2' if version == 'TLSv1.2' else '1.3'
        assert name == ('1.2' if fill == 0xA1 else '1.3'), (version, fill)
        tls = self.contexts[name].wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
        assert tls.version() == version, (tls.version(), version, 'TLS 1.2/1.3 selection')
        # The explicit HTTP/1.1 role offers no ALPN at all; the peer must
        # select nothing rather than a fallback.
        assert tls.selected_alpn_protocol() is None, tls.selected_alpn_protocol()
        assert self.sni[-1] == HOST, self.sni
        self.observed.append((version, fill, tls))
        return tls

    def spawn_close(self, tls):
        """Answer the client's close_notify on a separate thread.

        A graceful client retirement sends close_notify and waits for ours, so
        the peer must be reading while the client retires. The peer's own
        classification is recorded, never inferred from a swallowed exception.
        """

        def run():
            try:
                self.terminations.append(classify_close(tls))
            except Exception as exc:  # noqa: BLE001  (recorded for the verdict)
                self.errors.append(exc)

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread

    def require_clean(self):
        assert not self.errors, self.errors

    def no_extra_dial(self):
        self.listener.setblocking(False)
        try:
            extra, _ = self.listener.accept()
        except BlockingIOError:
            return
        extra.close()
        raise AssertionError('a second dial reached the independent peer')

    def close(self):
        self.listener.close()


def serve_held(peer, fill, prefix):
    """Answer one GET, deliver only `prefix` bytes and hold the rest until released."""
    release = threading.Event()
    started = threading.Event()
    seen = {'terminations': []}
    errors = []

    def run():
        try:
            seen['generation'] = read_request(peer)
            peer.sendall(fixed_head())
            peer.sendall(body(fill, prefix))
            started.set()
            if not release.wait(25):
                return
            peer.sendall(body(fill, len(PAYLOAD) - prefix))
            # A graceful client release sends close_notify and waits for ours.
            if 'terminations' in seen:
                seen['terminations'].append(classify_close(peer))
        except (ssl.SSLError, OSError) as exc:
            if not isinstance(exc, (ssl.SSLEOFError, ConnectionResetError)):
                errors.append(exc)
        except Exception as exc:  # noqa: BLE001  (recorded for the verdict)
            errors.append(exc)
        finally:
            started.set()

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    assert started.wait(25), 'held body did not start'
    return release, thread, seen, errors


def serve_whole(listener, peer, fill, *, keep_open=False):
    generation = read_request(peer)
    assert generation == fill - 0xA0, (generation, fill)
    peer.sendall(fixed_head())
    peer.sendall(body(fill))
    return None if keep_open else listener.spawn_close(peer)


# ---- scenarios --------------------------------------------------------------


def scenario_graceful(binary, work):
    peer = Peer(work)
    client = Client(binary, work, '--client-tls-publication', 'graceful', peer.listener.getsockname()[1])
    try:
        client.expect('PROFILE old epoch=')
        client.expect('PROFILE new epoch=')
        old = peer.accept('TLSv1.2', 0xA1)
        release, thread, seen, held_errors = serve_held(old, 0xA1, 4)
        client.expect('HELD first bytes=4')
        assert seen['generation'] == 1, seen
        client.expect('READY rotate')
        client.permit()
        line = client.expect('GRACEFUL generation=2')
        assert 'previousRetired=false' in line, line
        client.expect('READY remainder')
        client.permit()
        release.set()
        thread.join(10)
        client.expect('BODY exact=true bytes=32')
        # Graceful publication seals the old generation: its held body still
        # finished exactly, but the connection is not reusable afterwards.
        assert client.expect('RELEASED outcome=') == 'RELEASED outcome=discarded', 'sealed generation was reused'
        client.expect('RETIRED previous=')
        client.expect('SNAPSHOT')
        client.expect('READY next')
        client.permit()
        new = peer.accept('TLSv1.3', 0xA2)
        serve_whole(peer, new, 0xA2, keep_open=True)
        client.expect('EXCHANGE replacement exact=true bytes=32')
        client.expect('RELEASED replacement=')
        client.expect('READY reuse')
        client.permit()
        close_thread = serve_whole(peer, new, 0xA2)
        client.expect('REUSE same-socket exact=true bytes=32')
        client.expect('RELEASED reuse=')
        close_thread.join(10)
        assert not held_errors, held_errors
        peer.require_clean()
        peer.no_extra_dial()
        lines = client.finish()
        assert any(line.startswith('PASS client-tls-publication graceful') for line in lines), lines
        assert [entry[0] for entry in peer.observed] == ['TLSv1.2', 'TLSv1.3'], peer.observed
        assert peer.terminations and peer.terminations[-1] == 'close-notify', peer.terminations
    finally:
        client.close()
        peer.close()
    print('PASS client TLS publication graceful: a TLS 1.2 generation kept its exact held body '
          'across a graceful publication; retirement settled only after the body finished; the '
          'replacement negotiated TLS 1.3 on a new connection under a new epoch', flush=True)


def scenario_buffered(binary, work):
    """Prove the unread remainder is HTTP-layer prefetch, not TLS/kernel residue.

    Head, body and a random sentinel leave in one write. After the body is
    consumed, ``body.messageRemainder`` must be exactly the sentinel: for a
    fixed-length body that property is populated only by the head parser's
    prefetched tail, while a fallback transport read is bounded to the remaining
    body length. A transport-level buffer therefore cannot forge it.
    """
    sentinel = os.urandom(16)
    peer = Peer(work)
    client = Client(binary, work, '--client-tls-publication', f'buffered:{sentinel.hex()}',
                    peer.listener.getsockname()[1])
    try:
        client.expect('PROFILE old epoch=')
        client.expect('PROFILE new epoch=')
        old = peer.accept('TLSv1.2', 0xA1)
        read_request(old)
        old.sendall(fixed_head() + body(0xA1) + sentinel)
        client.expect('HEAD g=1 status=200')
        client.expect('HELD first bytes=4')
        client.expect('BUFFERED read=4 unread=28 complete=false')
        client.expect('READY rotate')
        client.permit()
        line = client.expect('GRACEFUL generation=2')
        assert 'previousRetired=false' in line, line
        client.expect('READY remainder')
        client.permit()
        client.expect('BODY prefetched=28 exact=true sentinel=exact bytes=16')
        client.expect('REMAINDER sentinel=exact bytes=16')
        client.expect('ABORTED buffered=true')
        client.expect('RETIRED previous=buffered')
        client.expect('SNAPSHOT')
        client.expect('READY next')
        client.permit()
        new = peer.accept('TLSv1.3', 0xA2)
        close_thread = serve_whole(peer, new, 0xA2)
        client.expect('EXCHANGE replacement exact=true bytes=32')
        client.expect('RELEASED replacement=')
        close_thread.join(10)
        peer.require_clean()
        peer.no_extra_dial()
        lines = client.finish()
        assert any(line.startswith('PASS client-tls-publication buffered') for line in lines), lines
        assert [entry[0] for entry in peer.observed] == ['TLSv1.2', 'TLSv1.3'], peer.observed
    finally:
        client.close()
        peer.close()
    print('PASS client TLS publication buffered: the exact random sentinel reappeared through '
          'body.messageRemainder after a graceful publication, which only prefetched HTTP bytes '
          'can supply, and the replacement used TLS 1.3', flush=True)


def scenario_security(binary, work):
    """Revoke readers that demonstrably hold unread payload.

    Each older generation answers a chunked body whose final chunk and witness
    trailer arrive with the payload, so the client observes a verified trailer
    while ``isComplete`` is still false: unread payload is already client-side
    before the cutover. SecurityReplacement must then deliver zero bytes.
    """
    witness = os.urandom(12).hex()
    peer = Peer(work)
    client = Client(binary, work, '--client-tls-publication', f'security:{witness}',
                    peer.listener.getsockname()[1])
    try:
        client.expect('PROFILE old epoch=')
        client.expect('PROFILE mid epoch=')
        client.expect('PROFILE new epoch=')
        first = peer.accept('TLSv1.2', 0xA1)
        read_request(first)
        first.sendall(b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n' + chunked_body(0xA1, witness))
        client.expect('HELD first bytes=2 trailer=verified unread=30')
        client.expect('READY graceful')
        client.permit()
        line = client.expect('GRACEFUL generation=2')
        assert 'previousRetired=false' in line, line
        client.expect('READY second')
        client.permit()
        second = peer.accept('TLSv1.3', 0xA2)
        read_request(second)
        second.sendall(b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n' + chunked_body(0xA2, witness))
        client.expect('HELD second bytes=2 trailer=verified unread=30')
        client.expect('READY security')
        client.permit()
        line = client.expect('SECURITY generation=3')
        assert 'firstGracefulRetired=true' in line, line
        client.expect('DESTROYED first kind=Closed transferred=0 buffered=false')
        client.expect('DESTROYED second kind=Closed transferred=0 buffered=false')
        # Both older endpoints are really gone, without delivering a byte.
        assert_eof(first, 'first')
        assert_eof(second, 'second')
        client.expect('RETIRED older old=true mid=true')
        client.expect('SNAPSHOT')
        client.expect('READY replacement')
        client.permit()
        third = peer.accept('TLSv1.3', 0xA3)
        close_thread = serve_whole(peer, third, 0xA3)
        client.expect('EXCHANGE replacement exact=true bytes=32')
        client.expect('RELEASED replacement=')
        close_thread.join(10)
        peer.require_clean()
        peer.no_extra_dial()
        lines = client.finish()
        assert any(line.startswith('PASS client-tls-publication security') for line in lines), lines
        assert [entry[0] for entry in peer.observed] == ['TLSv1.2', 'TLSv1.3', 'TLSv1.3'], peer.observed
        assert peer.terminations[-1] == 'close-notify', peer.terminations
    finally:
        client.close()
        peer.close()
    print('PASS client TLS publication security: both readers held a verified chunked trailer with '
          'unread payload before the replacement, delivered zero bytes afterwards, the first '
          'Graceful receipt settled at that replacement, and the replacement exchanged TLS 1.3',
          flush=True)


def scenario_publication_first(binary, work):
    peer = Peer(work)
    client = Client(binary, work, '--client-tls-race', 'publication-first', peer.listener.getsockname()[1])
    try:
        client.expect('PROFILE old epoch=')
        client.expect('PROFILE new epoch=')
        warm = peer.accept('TLSv1.2', 0xA1)
        assert read_request(warm) == 1
        warm.sendall(fixed_head())
        warm.sendall(body(0xA1))
        # Publication closes the idle old connection gracefully.
        warm_close = peer.spawn_close(warm)
        client.expect('WARM released=reusable bytes=32')
        client.expect('READY publish')
        client.permit()
        line = client.expect('PUBLISHED generation=2')
        assert 'previousRetired=true' in line, line
        client.expect('SNAPSHOT publication-first')
        client.expect('READY next')
        client.permit()
        fresh = peer.accept('TLSv1.3', 0xA2)
        close_thread = serve_whole(peer, fresh, 0xA2)
        client.expect('EXCHANGE after-publication exact=true bytes=32')
        client.expect('RELEASED replacement=')
        warm_close.join(10)
        close_thread.join(10)
        peer.require_clean()
        peer.no_extra_dial()
        lines = client.finish()
        assert any(line.startswith('PASS client-tls-race publication-first') for line in lines), lines
        assert [entry[0] for entry in peer.observed] == ['TLSv1.2', 'TLSv1.3'], peer.observed
    finally:
        client.close()
        peer.close()
    print('PASS client TLS publication publication-first: an idle generation retired at '
          'publication time and the next request used only the replacement', flush=True)


class ProxyPeer:
    """A foreign CONNECT proxy plus the origin TLS listener it relays to.

    It never speaks TLS itself: the tunnel is opaque bytes. It records every
    CONNECT head it received, so the client's authority, Host and credential
    prefix are the peer's own observation, not a client claim. Both ends are
    classified from what actually happened, and worker exceptions are kept and
    judged rather than swallowed.
    """

    def __init__(self, work, host):
        self.work = work
        self.host = host
        self.proxy = socket.socket()
        self.proxy.settimeout(30)
        self.proxy.bind((LOOP, 0))
        self.proxy.listen(8)
        self.origin = socket.socket()
        self.origin.settimeout(30)
        self.origin.bind((ORIGIN_LOOP, 0))
        self.origin.listen(8)
        self.origin_port = self.origin.getsockname()[1]
        self.contexts = {}
        for name, version in VERSIONS.items():
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = context.maximum_version = version
            context.load_cert_chain(work / 'server.pem', work / 'server.key')
            context.set_servername_callback(self._sni)
            self.contexts[name] = context
        self.sni = []
        self.connects = []
        self.connect_heads = []
        self.origin_versions = []
        self.origin_sni = []
        self.origin_end = []
        self.relay_end = []
        self.errors = []
        # Set when the proxy's client-facing socket observes its terminal event.
        self.client_terminal = threading.Event()
        self.origin_terminal = threading.Event()

    def _sni(self, _socket, server_name, _context):
        self.sni.append(server_name)

    def serve_connect(self):
        """One proxy connection: validate CONNECT, relay to the origin.

        Every failure, including a refusal raised by this raw worker, is
        recorded for `require_clean` instead of dying in a thread.
        """
        try:
            raw, _ = self.proxy.accept()
            with raw:
                self._serve_connect(raw)
        except Exception as exc:  # noqa: BLE001  (recorded and judged)
            self.errors.append(exc)

    def _serve_connect(self, raw):
        raw.settimeout(30)
        head = bytearray()
        while b'\r\n\r\n' not in head:
            chunk = raw.recv(2048)
            if not chunk:
                raise AssertionError('proxy saw EOF before a CONNECT head')
            head.extend(chunk)
            assert len(head) < 8192, 'oversized CONNECT head'
        lines = head.split(b'\r\n')
        authority = f'{self.host}:{self.origin_port}'.encode()
        assert lines[0] == b'CONNECT ' + authority + b' HTTP/1.1', lines[0]
        fields = {}
        for line in lines[1:]:
            if not line:
                break
            name, _, value = line.partition(b':')
            key = bytes(name.strip()).lower()
            fields.setdefault(key, []).append(bytes(value.strip()))
        assert fields.get(b'host') == [authority], fields.get(b'host')
        assert fields.get(b'proxy-authorization') == [b'Basic publication-fixture'], fields
        assert b'authorization' not in fields, 'origin credentials leaked to the proxy'
        self.connects.append(lines[0])
        self.connect_heads.append({'line': lines[0], 'authority': authority, 'fields': fields})
        target = socket.create_connection((ORIGIN_LOOP, self.origin_port), timeout=30)
        try:
            raw.sendall(b'HTTP/1.1 204 No Content\r\n\r\n')
            self._relay(raw, target)
        finally:
            target.close()

    def _relay(self, client, target):
        import selectors
        with selectors.DefaultSelector() as ready:
            ready.register(client, selectors.EVENT_READ, ('client', target))
            ready.register(target, selectors.EVENT_READ, ('origin', client))
            while ready.get_map():
                for key, _ in ready.select(30):
                    side, other = key.data
                    terminal = 'eof'
                    try:
                        data = key.fileobj.recv(65536)
                    except ConnectionResetError:
                        terminal = 'reset'
                        data = b''
                    if data:
                        other.sendall(data)
                    else:
                        self.relay_end.append((side, terminal))
                        if side == 'client':
                            self.client_terminal.set()
                        ready.unregister(key.fileobj)
                        try:
                            other.shutdown(socket.SHUT_WR)
                        except OSError:
                            pass

    def serve_origin(self, version, fill, *, prefix=None, release=None, chunked=None):
        """One origin TLS connection.

        `prefix` with a release event sends a held fixed-length body. `chunked`
        sends a body whose trailer arrives with its payload. Without either the
        whole fixed body is sent. The endpoint's own classification is recorded.
        """
        raw, _ = self.origin.accept()
        raw.settimeout(30)
        tls = self.contexts['1.2' if version == 'TLSv1.2' else '1.3'].wrap_socket(raw, server_side=True)
        try:
            assert tls.version() == version, (tls.version(), version)
            assert tls.selected_alpn_protocol() is None, tls.selected_alpn_protocol()
            assert self.sni[-1] == self.host, self.sni
            self.origin_sni.append(self.sni[-1])
            generation = read_request(tls)
            if chunked is not None:
                assert generation == chunked - 0xA0, (generation, chunked)
                tls.sendall(b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n')
                return
            assert generation == (fill - 0xA0), (generation, fill)
            if prefix is not None:
                tls.sendall(fixed_head())
                tls.sendall(body(fill, prefix))
                if not release.wait(30):
                    self.errors.append(AssertionError('held tunneled body never released'))
                    return
                tls.sendall(body(fill, len(PAYLOAD) - prefix))
            else:
                tls.sendall(fixed_head())
                tls.sendall(body(fill))
            self.origin_versions.append(version)
            self.origin_end.append(classify_close(tls))
            self.origin_terminal.set()
        except Exception as exc:  # noqa: BLE001  (recorded and judged)
            self.errors.append(exc)
            self.origin_end.append(f'error:{type(exc).__name__}')
        finally:
            raw.close()

    def serve_origin_abandoned(self, version, fill, prefix):
        """Send a live body prefix, then wait for the client's own termination."""
        raw, _ = self.origin.accept()
        raw.settimeout(30)
        tls = self.contexts['1.2' if version == 'TLSv1.2' else '1.3'].wrap_socket(raw, server_side=True)
        try:
            assert tls.version() == version, (tls.version(), version)
            assert tls.selected_alpn_protocol() is None, tls.selected_alpn_protocol()
            assert self.sni[-1] == self.host, self.sni
            self.origin_sni.append(self.sni[-1])
            assert read_request(tls) == fill - 0xA0
            tls.sendall(fixed_head())
            tls.sendall(body(fill, prefix))
            self.origin_versions.append(version)
            # Classify how this already-holding body ended. This blocks until
            # the retirement closes it, i.e. before any client abort call.
            self.origin_end.append(classify_close(tls))
            self.origin_terminal.set()
        except Exception as exc:  # noqa: BLE001  (recorded and judged)
            self.errors.append(exc)
            self.origin_end.append(f'error:{type(exc).__name__}')
        finally:
            raw.close()

    def require_clean(self):
        assert not self.errors, self.errors

    def require_terminal_before_abort(self):
        """Both tunnel terminals must already be recorded while the client is
        still gated, so the cutover - not the client's own abort - ended them."""
        assert self.client_terminal.wait(20), 'the client-facing relay never terminated'
        assert self.origin_terminal.wait(20), 'the origin never terminated'
        assert any(side == 'client' and end in ('eof', 'reset')
                   for side, end in self.relay_end), self.relay_end
        assert len(self.origin_end) == 1 and self.origin_end[0] in ('abrupt-eof', 'reset'), self.origin_end

    def close(self):
        self.proxy.close()
        self.origin.close()


def scenario_connect(binary, work, *, secure):
    """Authenticated CONNECT with a live body at the cutover, in one mode.

    Both modes assert the proxy's own view of every CONNECT: exact authority,
    `Host`, the fixed credential prefix, no origin `Authorization`, and the
    origin's received SNI.
    """
    peer = ProxyPeer(work, HOST)
    token = f'connect-secure:{peer.proxy.getsockname()[1]}' if secure else \
        f'connect:{peer.proxy.getsockname()[1]}'
    client = Client(binary, work, '--client-tls-publication', token, peer.origin_port)
    release = threading.Event()
    workers = []
    try:
        client.expect('PROFILE old epoch=')
        workers.append(threading.Thread(target=peer.serve_connect, daemon=True))
        if secure:
            workers.append(threading.Thread(target=peer.serve_origin_abandoned,
                                            args=('TLSv1.2', 0xA1, 4), daemon=True))
        else:
            workers.append(threading.Thread(target=peer.serve_origin,
                                            args=('TLSv1.2', 0xA1),
                                            kwargs={'prefix': 4, 'release': release}, daemon=True))
        for worker in workers:
            worker.start()
        client.expect('HEAD g=1 status=200')
        client.expect('HELD tunnel bytes=4')
        client.expect('READY cutover')
        client.permit()
        if secure:
            line = client.expect('SECURITY generation=2')
            assert 'previousRetired=true' in line, line
            # The client is still gated: the retirement alone must have ended
            # both the client-facing relay and the origin TLS endpoint.
            client.expect('READY observe')
            peer.require_terminal_before_abort()
            client.permit()
            client.expect('DESTROYED tunnel kind=Closed transferred=0 buffered=false')
            # A fresh authenticated TLS 1.3 counterpart, same authority and
            # credential, no origin credential.
            second_proxy = threading.Thread(target=peer.serve_connect, daemon=True)
            second_origin = threading.Thread(target=peer.serve_origin, args=('TLSv1.3', 0xA2), daemon=True)
            second_proxy.start()
            second_origin.start()
            client.expect('READY reopen')
            client.permit()
            client.expect('HEAD g=2 status=200')
            client.expect('EXCHANGE reopened exact=true bytes=32')
            client.expect('RELEASED reopened=')
            client.expect('READY close')
            client.permit()
            for worker in (second_proxy, second_origin):
                worker.join(30)
                assert not worker.is_alive(), 'the replacement tunnel did not terminate'
        else:
            line = client.expect('GRACEFUL generation=2')
            assert 'previousRetired=false' in line, line
            client.expect('READY remainder')
            client.permit()
            release.set()
            client.expect('BODY tunneled exact=true bytes=32')
            client.expect('RELEASED tunneled=')
            client.expect('RETIRED previous=tunnel')
            for worker in workers:
                worker.join(30)
                assert not worker.is_alive(), 'the graceful tunnel did not terminate'
            assert peer.origin_end and peer.origin_end[0] == 'close-notify', peer.origin_end
            # The replacement reopens an authenticated tunnel on TLS 1.3.
            second_proxy = threading.Thread(target=peer.serve_connect, daemon=True)
            second_origin = threading.Thread(target=peer.serve_origin, args=('TLSv1.3', 0xA2), daemon=True)
            second_proxy.start()
            second_origin.start()
            client.expect('READY reopen')
            client.permit()
            client.expect('HEAD g=2 status=200')
            client.expect('EXCHANGE reopened exact=true bytes=32')
            client.expect('RELEASED reopened=')
            client.expect('READY close')
            client.permit()
            for worker in (second_proxy, second_origin):
                worker.join(30)
                assert not worker.is_alive(), 'the replacement tunnel did not terminate'
            assert peer.origin_end[-1] == 'close-notify', peer.origin_end
        # Wait for the proxy threads so their recorded verdicts are complete.
        for worker in workers:
            worker.join(30)
            assert not worker.is_alive(), 'the old tunnel worker did not terminate'
        peer.require_clean()
        # Every CONNECT the proxy received matched the route exactly.
        assert len(peer.connect_heads) == 2, peer.connect_heads
        authority = f'{HOST}:{peer.origin_port}'.encode()
        for head in peer.connect_heads:
            assert head['line'] == b'CONNECT ' + authority + b' HTTP/1.1', head['line']
            assert head['fields'].get(b'host') == [authority], head['fields']
            assert head['fields'].get(b'proxy-authorization') == [b'Basic publication-fixture'], head['fields']
            assert b'authorization' not in head['fields'], 'origin credentials leaked to the proxy'
        assert peer.origin_versions == ['TLSv1.2', 'TLSv1.3'], peer.origin_versions
        assert peer.origin_sni == [HOST, HOST], peer.origin_sni
        lines = client.finish()
        marker = 'PASS client-tls-publication connect-secure' if secure else \
            'PASS client-tls-publication connect'
        assert any(line.startswith(marker) for line in lines), lines
    finally:
        release.set()
        client.close()
        peer.close()
    if secure:
        print('PASS client TLS publication connect-secure: a live authenticated CONNECT tunnel was '
              'revoked with zero delivery at SecurityReplacement, the client-facing relay and the '
              'origin both terminated before any client abort, and a fresh authenticated TLS 1.3 '
              'tunnel reused the exact authority and credential', flush=True)
    else:
        print('PASS client TLS publication connect: a live authenticated CONNECT tunnel finished '
              'its exact body across a Graceful replacement, both ends closed with close_notify, '
              'and the replacement reopened an authenticated TLS 1.3 tunnel', flush=True)


def scenario_upgrade(binary, work):
    """A real TLS-backed protocol switch whose owner outlives the pool.

    The upgraded duplex is the only owner of that charge: publication must not
    retire it, `client.close()` must not revoke or join it, and the generation
    receipt may settle only after that owner's own final echo and close.
    """
    peer = Peer(work)
    client = Client(binary, work, '--client-tls-publication', 'upgrade',
                    peer.listener.getsockname()[1])
    try:
        client.expect('PROFILE old epoch=')
        tls = peer.accept('TLSv1.2', 0xA1)
        head = bytearray()
        while b'\r\n\r\n' not in head:
            chunk = tls.recv(2048)
            assert chunk and len(head) < 16384, 'incomplete upgrade request'
            head.extend(chunk)
        lines = head.split(b'\r\n')
        assert lines[0] == b'GET /binary HTTP/1.1', lines[0]
        fields = {}
        for line in lines[1:]:
            if not line:
                break
            name, _, value = line.partition(b':')
            key = bytes(name.strip()).lower()
            fields.setdefault(key, []).append(bytes(value.strip()))
        assert fields.get(b'connection') == [b'Upgrade'], fields.get(b'connection')
        assert fields.get(b'upgrade') == [b'oros-review/1'], fields.get(b'upgrade')
        tls.sendall(b'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n'
                    b'Upgrade: oros-review/1\r\n\r\n')
        client.expect('SWITCHED protocol=oros-review/1')

        def exchange(length=4):
            got = b''
            while len(got) < length:
                chunk = tls.recv(length - len(got))
                assert chunk, 'switched stream ended before the token'
                got += chunk
            return got

        assert exchange() == b'ping', 'the switched stream did not send its first token'
        tls.sendall(b'pong')
        client.expect('ECHO before=exact bytes=4')
        client.expect('READY rotate')
        client.permit()
        line = client.expect('GRACEFUL generation=2')
        assert 'previousRetired=false' in line, line
        client.expect('CLIENT closed=true')
        # The owner (not the closed client) is still the only party on this wire.
        assert exchange() == b'even', 'client close revoked the transferred stream'
        tls.sendall(b'echo')
        client.expect('ECHO after-close=exact bytes=4')
        client.expect('READY final')
        client.permit()
        # The only owner closes last; the receipt settles afterwards.
        assert classify_close(tls) == 'close-notify', 'the switched stream did not close cleanly'
        client.expect('SWITCHED closed=true')
        client.expect('RETIRED previous=upgrade')
        peer.no_extra_dial()
        lines = client.finish()
        assert any(line.startswith('PASS client-tls-publication upgrade') for line in lines), lines
        assert peer.observed[0][0] == 'TLSv1.2', peer.observed
    finally:
        client.close()
        peer.close()
    print('PASS client TLS publication upgrade: a TLS 1.2 switched stream stayed the sole '
          'owner across publication and client close, echoed exactly after that close, and '
          'the generation receipt settled only after the owner closed', flush=True)


def main(binary):
    with tempfile.TemporaryDirectory(prefix='oros-client-tls-publication-') as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n{LOOP} proxy.example.test\n', encoding='ascii')
        scenario_graceful(binary, work)
        scenario_buffered(binary, work)
        scenario_security(binary, work)
        scenario_publication_first(binary, work)
        scenario_connect(binary, work, secure=False)
        scenario_connect(binary, work, secure=True)
        scenario_upgrade(binary, work)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 client_tls_publication_interop.py <https_loopback executable>; '
                         'assertions required')
    main(Path(sys.argv[1]).resolve(strict=True))
