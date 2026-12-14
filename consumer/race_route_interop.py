"""A real two-address TCP race may send HTTP/TLS bytes on only its winner."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from http.client import parse_headers
import socket
import ssl
import subprocess
from threading import Event

from tls_native_interop import HOST, PAYLOAD, material


def race_routes(binary, work, serve_h2):
    fixture = work / 'race-routes'
    fixture.mkdir()
    material(fixture, include_ip=False)
    addresses = ('127.0.0.1', '127.0.0.2')
    (fixture/'hosts').write_text(''.join(f'{address} {HOST}\n' for address in addresses))
    for mode, rejected in [('clear', False), ('h1', False), ('h2', False), ('h1', True)]:
        sni = []
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
        ctx.load_cert_chain(fixture/'server.pem', fixture/'server.key')
        protocol = 'h2' if mode == 'h2' else 'http/1.1'
        ctx.set_alpn_protocols([protocol])
        ctx.set_servername_callback(lambda _, name, __: sni.append(name))
        loser_retired = Event()
        with ExitStack() as stack:
            one, two = [stack.enter_context(socket.socket()) for _ in addresses]
            one.bind((addresses[0], 0))
            port = one.getsockname()[1]
            two.bind((addresses[1], port))
            for listener in (one, two):
                listener.listen(2); listener.settimeout(10)
            authority = f'{HOST}:{port}'

            def http1(peer):
                with peer.makefile('rb') as stream:
                    assert stream.readline(1024) == b'GET /race HTTP/1.1\r\n'
                    assert parse_headers(stream)['Host'] == authority
                peer.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(PAYLOAD)}\r\n\r\n'.encode() + PAYLOAD)

            def peer(listener):
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(8)
                    first = raw.recv(1, socket.MSG_PEEK)
                    if first == b'':
                        loser_retired.set()
                        return 'zero-byte EOF'
                    assert loser_retired.wait(6), 'the other native connection did not close'
                    if mode == 'clear':
                        http1(raw)
                    else:
                        assert first == b'\x16', 'secure route emitted plaintext instead of a TLS handshake record'
                        try:
                            with ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as tls:
                                if rejected:
                                    assert tls.recv(1) == b'', 'application bytes on untrusted TLS'
                                else:
                                    assert tls.version() == 'TLSv1.3'
                                    assert tls.selected_alpn_protocol() == protocol
                                    if mode == 'h2': serve_h2(tls, authority)
                                    else: http1(tls)
                                    tls.unwrap().close()
                        except (ssl.SSLError, ConnectionResetError):
                            if not rejected: raise
                    return 'winner'

            with ThreadPoolExecutor(2) as pool:
                jobs = [pool.submit(peer, listener) for listener in (one, two)]
                url = f'{"http" if mode == "clear" else "https"}://{authority}/race'
                root = 'untrusted.der' if rejected else 'root.der'
                got = subprocess.run([binary, url, fixture/root, fixture/'hosts', f'race:{mode}'],
                                     capture_output=True, timeout=12)
                assert sorted(job.result() for job in jobs) == ['winner', 'zero-byte EOF']
            if rejected:
                outcome = (got.returncode, got.stdout, [line for line in got.stderr.splitlines() if line.startswith(b'TLS ')])
                assert outcome == (3, b'', [b'TLS certificate untrusted']), (outcome, got.stderr[-800:])
            else:
                assert (got.returncode, got.stdout) == (0, PAYLOAD), got.stderr[-800:]
            assert sni == ([] if mode == 'clear' else [HOST])
            for listener in (one, two):
                listener.setblocking(False)
                try: extra, _ = listener.accept()
                except BlockingIOError: continue
                with extra: raise AssertionError('a fresh TCP connection was attempted after the winner')
        proof = ('typed certificate rejection; no HTTP or plaintext fallback' if rejected else
                 'Host verified' if mode == 'clear' else f'TLSv1.3 {protocol}, SNI and original authority verified')
        print(f'PASS race_routes {mode}{"-untrusted" if rejected else ""}: two started/accepted TCP attempts, '
              f'loser zero-byte EOF; {proof}; no fresh TCP attempt', flush=True)
