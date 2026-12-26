"""Test complete immutable SNI route selection through Python's independent TLS stack."""
import selectors
import socket
import ssl
import subprocess

from tls_native_interop import HOST, LOOP

ALT = 'alt.example.test'


def route_material(work):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, stdin=subprocess.DEVNULL, capture_output=True, check=True)
    openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
            '-keyout', 'alternate.key', '-out', 'alternate.csr', '-subj', '/CN=alternate')
    (work/'alternate.ext').write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature\n'
                                      f'extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{ALT}\n')
    openssl('x509', '-req', '-in', 'alternate.csr', '-CA', 'root.pem', '-CAkey', 'root.key', '-set_serial', '44',
            '-days', '1', '-extfile', 'alternate.ext', '-out', 'alternate.pem')
    openssl('x509', '-in', 'alternate.pem', '-outform', 'der', '-out', 'alternate.der')
    openssl('pkcs8', '-topk8', '-nocrypt', '-in', 'alternate.key', '-outform', 'der', '-out', 'alternate.pk8')


def binding(binary, work):
    proc = subprocess.run([binary, '--check-binding', work/'root.der', work/'server.der', work/'server.pk8'],
                          timeout=8, capture_output=True)
    assert (proc.returncode, proc.stdout) == (0, b'PASS binding\n'), proc.stderr[-800:]
    print('PASS binding local: same-provider client/server/routed accepted; three foreign contexts refused; '
          'closed precedes mismatch; raw reference and SNI validated separately; premature, concurrent, '
          'closed and failed native route selections checked', flush=True)


def routed(binary, work, version):
    is13 = version == ssl.TLSVersion.TLSv1_3
    cases = [(HOST, 'root', 'a/1', 'ok'), (None, 'root', 'a/1', 'MissingServerName'),
             ('unknown.example.test', 'root', 'a/1', 'NoMatchingServerName'),
             ('deep.' + HOST, 'root', 'a/1', 'NoMatchingServerName'),
             (ALT, 'untrusted', 'b/2', 'ok' if is13 else 'tls'),
             (HOST, 'untrusted', 'a/1', 'tls'), (HOST, None, 'a/1', 'tls'),
             (HOST, 'root', 'b/2', 'tls'), (ALT, 'root', 'b/2', 'tls'), (HOST, 'root', 'a/1', 'ok')]
    command = [binary, '--serve-routes', work/'root.der', work/'server.der', work/'server.pk8',
               work/'untrusted.der', work/'alternate.der', work/'alternate.pk8', str(len(cases))]
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as server:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(server.stdout, selectors.EVENT_READ)
                def line():
                    assert ready.select(9), 'route server deadline'
                    result = server.stdout.readline()
                    if not result:
                        raise RuntimeError('route server exited: ' + repr(server.stderr.read()[-800:]))
                    return result.decode().rstrip()
                port = int(line())
                for i, (host, ca, protocol, outcome) in enumerate(cases):
                    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                    ctx.minimum_version = ctx.maximum_version = version
                    ctx.check_hostname = host is not None
                    ctx.load_verify_locations(cafile=work/'root.pem'); ctx.set_alpn_protocols([protocol])
                    if ca:
                        ctx.load_cert_chain(work/f'client-{ca}.pem', work/f'client-{ca}.key')
                    with socket.create_connection((LOOP, port), timeout=6) as raw:
                        try:
                            with ctx.wrap_socket(raw, server_hostname=host, suppress_ragged_eofs=False) as peer:
                                if outcome in ('NoMatchingServerName', 'MissingServerName'):
                                    raise AssertionError(f'{outcome}: TLS handshake unexpectedly completed')
                                if outcome == 'ok':
                                    assert peer.selected_alpn_protocol() == protocol
                                    assert peer.getpeercert(binary_form=True) == (work/('alternate.der' if host == ALT else 'server.der')).read_bytes()
                                packet = bytes([i]); peer.sendall(packet)
                                data = peer.recv(1)
                                if outcome == 'ok':
                                    assert data == packet
                                    peer.unwrap().close()
                                else:
                                    assert not data, (version, host, outcome, 'unexpected application data')
                        except (ssl.SSLError, ConnectionResetError, BrokenPipeError):
                            if outcome == 'ok':
                                raise
                    local = line()
                    if outcome == 'ok':
                        assert local == f'OK {host} {protocol} TlsVersion.Tls{13 if is13 else 12}', local
                    elif outcome == 'tls':
                        assert local.startswith('TLS '), (version, i, local)
                    else:
                        assert local == 'SNI TlsServerNameErrorCode.' + outcome, (version, i, local)
            assert server.wait(timeout=6) == 0, server.stderr.read()[-800:]
        finally:
            if server.poll() is None:
                server.kill()
    print(f'PASS routed {version.name}: {len(cases)} fresh connections on one listener; cert DER, ALPN, '
          'route-specific trust/version; TLS handshake rejects absent, unknown and nested names; '
          'good connection after failures', flush=True)
