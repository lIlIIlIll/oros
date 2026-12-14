"""Bidirectional resumption probes. Observe ordinary, unmodified ClientHellos."""
import selectors
import socket
import ssl
import subprocess

from tls_native_interop import HOST, LOOP


def offered_ticket(hello, version):
    # This private fixture sends the library-generated ClientHello unchanged.
    assert hello[0] == 22 and hello[5] == 1 and len(hello) == 5 + int.from_bytes(hello[3:5], 'big')
    off = 9 + 2 + 32
    def vector(width):
        nonlocal off
        assert off + width <= len(hello)
        n = int.from_bytes(hello[off:off+width], 'big'); off += width
        assert off + n <= len(hello)
        v = hello[off:off+n]; off += n
        return v
    vector(1); vector(2); vector(1)
    extensions = vector(2)
    assert off == len(hello)
    wanted = 35 if version == ssl.TLSVersion.TLSv1_2 else 41
    cursor = 0
    while cursor < len(extensions):
        code = int.from_bytes(extensions[cursor:cursor+2], 'big')
        n = int.from_bytes(extensions[cursor+2:cursor+4], 'big'); cursor += 4
        assert cursor + n <= len(extensions)
        if code == wanted:
            if not n:
                return None
            data = extensions[cursor:cursor+n]
            if wanted == 35:
                return data
            # First PSK identity inside the identities vector, not its encrypted binder.
            k = int.from_bytes(data[2:4], 'big'); assert 0 < k <= len(data) - 8
            return data[4:4+k]
        cursor += n
    return None


def drive_tls(action, transport, incoming, outgoing, observe=None):
    while True:
        try:
            value = action()
            done = True
        except ssl.SSLWantReadError:
            done = False
        data = outgoing.read()
        if data:
            if observe:
                observe(data)
            transport.sendall(data)
        if done:
            return value
        packet = transport.recv(16384)
        if not packet:
            raise EOFError('unexpected EOF before TLS completed')
        incoming.write(packet)


def exchange(ctx, port, version, index, ticket):
    read_bio, write_bio = ssl.MemoryBIO(), ssl.MemoryBIO()
    peer = ctx.wrap_bio(read_bio, write_bio, server_hostname=HOST, session=ticket)
    observed = []
    with socket.create_connection((LOOP, port), timeout=8) as transport:
        def observe(data):
            if not observed:
                observed.append(offered_ticket(data, version))
        def drive(action):
            return drive_tls(action, transport, read_bio, write_bio, observe)
        drive(peer.do_handshake)
        assert peer.selected_alpn_protocol() == 'ticket-probe'
        assert peer.session_reused == (index in (1, 5)), (version, index, peer.session_reused)
        assert bool(observed[0]) == (ticket is not None), (version, index, 'actual offer')
        payload = bytes([index])
        assert drive(lambda: peer.write(payload)) == 1 and drive(lambda: peer.read(1)) == payload
        new = peer.session
        if index in (0, 2, 3):
            assert new.has_ticket, (version, index, 'no ticket issued')
        drive(peer.unwrap)
        return new, observed[0]


def server_tickets(binary, work, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_verify_locations(cafile=work/'root.pem')
    ctx.load_cert_chain(work/'client-root.pem', work/'client-root.key')
    ctx.set_alpn_protocols(['ticket-probe'])
    with subprocess.Popen([binary, '--serve-tickets', work/'root.der', work/'server.der', work/'server.pk8'],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as server:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(server.stdout, selectors.EVENT_READ)
                assert ready.select(8), 'ticket listener not ready'
                port = int(server.stdout.readline())
            with socket.create_connection((LOOP, port), timeout=8) as closed:
                closed.shutdown(socket.SHUT_WR)
                assert closed.recv(1) == b'', 'abandoned server handshake did not retire raw TCP'
            sessions, offers = [], []
            for i, original in enumerate((None, 0, None, None, 2, 3)):
                new, sent = exchange(ctx, port, version, i, None if original is None else sessions[original])
                sessions.append(new)
                if sent:
                    offers.append(sent)
            assert len(set(offers)) == 3, 'one fresh ticket per offered session'
            assert server.wait(timeout=8) == 0, server.stderr.read()[-1000:]
        except BaseException:
            server.kill(); server.wait()
            raise
    print(f'PASS server tickets {version.name}: abandoned ClientHello retired; 6 negotiated TCP sessions; '
          '3 distinct offers; invalid preflight leaves A resumable; prepared B full handshake, A still resumes; mTLS and clean close',
          flush=True)


def client_tickets(binary, work, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.set_alpn_protocols(['http/1.1'])
    ctx.load_cert_chain(work/'server.pem', work/'server.key')
    with socket.create_server((LOOP, 0)) as first, socket.create_server((LOOP, 0)) as other:
        first.settimeout(8); other.settimeout(8)
        url = lambda listener: f'https://{LOOP}:{listener.getsockname()[1]}/ticket'
        with subprocess.Popen([binary, '--client-tickets', url(first), url(other), work/'root.der'],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
            try:
                for i in range(12):
                    listener = other if i == 4 else first
                    with listener.accept()[0] as raw:
                        raw.settimeout(8)
                        def read_exact(n):
                            data = bytearray()
                            while len(data) < n:
                                part = raw.recv(n - len(data))
                                if not part:
                                    raise EOFError('EOF in peer ClientHello')
                                data.extend(part)
                            return data
                        head = read_exact(5)
                        size = int.from_bytes(head[3:5], 'big')
                        assert head[0] == 22 and 4 <= size <= 16384
                        hello = head + read_exact(size)
                        reused = i in (1, 3, 5, 11)
                        assert bool(offered_ticket(hello, version)) == reused, (version, i, 'offer')
                        incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
                        incoming.write(hello)
                        peer = ctx.wrap_bio(incoming, outgoing, server_side=True)
                        def drive(action):
                            return drive_tls(action, raw, incoming, outgoing)
                        drive(peer.do_handshake)
                        assert peer.selected_alpn_protocol() == 'http/1.1' and peer.session_reused == reused, (version, i, 'reuse')
                        if i < 9:
                            request = bytearray()
                            while b'\r\n\r\n' not in request:
                                packet = drive(lambda: peer.read(1024))
                                assert packet and len(request) < 4096
                                request.extend(packet)
                            assert request.startswith(b'GET /ticket HTTP/1.1\r\n')
                            response = b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n' + bytes([i, 255-i])
                        else:
                            response = bytes([i])
                            assert drive(lambda: peer.read(1)) == response
                        assert drive(lambda: peer.write(response)) == len(response)
                        drive(peer.unwrap)
                stdout, stderr = client.communicate(timeout=8)
                assert client.returncode == 0 and stdout == bytes(b for i in range(9) for b in (i, 255-i)), stderr[-1000:]
            finally:
                if client.poll() is None:
                    client.kill()
    print(f'PASS client tickets {version.name}: 12 fresh connections; 4 offers/resumptions; '
          'isolated epochs/ports/providers, disabled and absent port never offer, '
          'active engine exchanges after provider close; exact bodies and close_notify', flush=True)
