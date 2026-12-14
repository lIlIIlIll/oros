#!/usr/bin/env python3
"""Qualify bound private-key services against an independent TLS implementation."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import selectors
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile

from tls_native_interop import HOST, LOOP, material

REJECT = 'reject.example.test'
RSA = 'rsa.example.test'
STATIC_RSA = 'AES128-GCM-SHA256'
ECDHE_RSA = 'ECDHE-RSA-AES128-GCM-SHA256'


def prepare(work, openssl):
    material(work)
    extensions = work / 'extensions'
    extensions.write_text('basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n'
                          'authorityKeyIdentifier=keyid,issuer\nsubjectKeyIdentifier=hash\n'
                          f'extendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:{HOST},DNS:{REJECT}\n')

    def run(*args):
        subprocess.run([openssl, *args], cwd=work, check=True, capture_output=True, timeout=10)

    run('x509', '-req', '-in', 'server.csr', '-CA', 'root.pem', '-CAkey', 'root.key', '-set_serial', '3',
        '-days', '1', '-extfile', 'extensions', '-out', 'server.pem')
    run('x509', '-in', 'server.pem', '-outform', 'der', '-out', 'leaf.der')
    extensions.write_text('basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\n'
                          'authorityKeyIdentifier=keyid,issuer\nsubjectKeyIdentifier=hash\n'
                          f'extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{RSA}\n')
    run('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'rsa.key', '-out', 'rsa.csr',
        '-subj', '/CN=external-rsa')
    run('x509', '-req', '-in', 'rsa.csr', '-CA', 'root.pem', '-CAkey', 'root.key', '-set_serial', '4',
        '-days', '1', '-extfile', 'extensions', '-outform', 'der', '-out', 'rsa.der')
    for key, out in [('server.key', 'server.spki'), ('root.key', 'different.spki'), ('rsa.key', 'rsa.spki')]:
        run('pkey', '-in', key, '-pubout', '-outform', 'der', '-out', out)


def exchange(port, work, version, host, cipher=None):
    ctx = ssl.create_default_context(cafile=str(work / 'root.pem'))
    ctx.minimum_version = ctx.maximum_version = version
    if cipher:
        ctx.set_ciphers(cipher)
    with socket.create_connection((LOOP, port), timeout=8) as raw:
        raw.settimeout(8)
        try:
            secure = ctx.wrap_socket(raw, server_hostname=host)
        except (ssl.SSLError, ConnectionResetError) as error:
            if host != REJECT or isinstance(error, ssl.SSLCertVerificationError):
                raise
            return
        with secure:
            assert host != REJECT, 'SNI route with throwing signing service unexpectedly established'
            if cipher:
                assert secure.cipher()[0] == cipher, secure.cipher()
            secure.sendall(b'\xa5')
            assert secure.recv(1) == b'\xa5'
            secure.unwrap().close()


def require_client_identity(binary, openssl, work, version, version_arg):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_verify_locations(cafile=str(work / 'root.pem'))
    ctx.load_cert_chain(str(work / 'server.pem'), str(work / 'server.key'))

    def handle(listener):
        raw, _ = listener.accept()
        with raw:
            raw.settimeout(8)
            with ctx.wrap_socket(raw, server_side=True) as peer:
                assert peer.getpeercert(binary_form=True) == (work / 'leaf.der').read_bytes()
                assert peer.recv(1) == b'\xa5'
                peer.sendall(b'\xa5')
                peer.unwrap().close()

    with socket.create_server((LOOP, 0)) as listener, ThreadPoolExecutor(max_workers=1) as worker:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        checked = worker.submit(handle, listener)
        names = ('server.key', 'leaf.der', 'server.spki', 'root.der')
        result = subprocess.run([binary, 'client', openssl, *(str(work / name) for name in names),
                                 str(port), version_arg], timeout=12, capture_output=True, text=True)
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert result.stdout.splitlines() == [f'OK TlsVersion.Tls{version_arg}', 'CLIENT 1'], result.stdout
        checked.result()



def qualify(binary):
    openssl = shutil.which('openssl')
    if not openssl:
        raise RuntimeError('OpenSSL signing oracle is unavailable')
    with tempfile.TemporaryDirectory(prefix='tls-external-key.') as temp:
        work = Path(temp)
        prepare(work, openssl)
        fixtures = ('server.key', 'leaf.der', 'server.spki', 'different.spki', 'rsa.key', 'rsa.der', 'rsa.spki')
        with subprocess.Popen([binary, openssl, *(str(work / name) for name in fixtures)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as server:
            try:
                with selectors.DefaultSelector() as ready:
                    ready.register(server.stdout, selectors.EVENT_READ)
                    # A bounded, unbuffered two-line readiness protocol: no listener exists at preflight.
                    assert ready.select(timeout=10), 'server did not publish key preflight result'
                    assert server.stdout.readline() == b'KEY-PREFLIGHT duplicate=InvalidHook spki=IdentityMismatch callbacks=0\n'
                    assert ready.select(timeout=10), 'server did not publish the listening port'
                    port = int(server.stdout.readline())
                for version in [ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3]:
                    exchange(port, work, version, HOST)
                    exchange(port, work, version, REJECT)
                exchange(port, work, ssl.TLSVersion.TLSv1_2, RSA, STATIC_RSA)
                exchange(port, work, ssl.TLSVersion.TLSv1_2, RSA, ECDHE_RSA)
                exchange(port, work, ssl.TLSVersion.TLSv1_3, RSA)
                out, err = server.communicate(timeout=12)
                tls12, tls13, refused = b'OK TlsVersion.Tls12', b'OK TlsVersion.Tls13', b'REJECT PrivateKeyFailure'
                expected = [tls12, refused, tls13, refused, tls12, tls12, tls13, b'COUNTS 2 2 2 1']
                assert server.returncode == 0 and out.splitlines() == expected, (server.returncode, out, err)
            finally:
                if server.poll() is None:
                    server.kill()
                    server.communicate(timeout=5)
        require_client_identity(binary, openssl, work, ssl.TLSVersion.TLSv1_2, '12')
        require_client_identity(binary, openssl, work, ssl.TLSVersion.TLSv1_3, '13')
    print('PASS qualify routed_ec: TLS 1.2/1.3 same-leaf dispatch; correct echo, throwing service rejected, wrong SPKI refused')
    print('PASS qualify raw_rsa: static TLS 1.2 decrypted once; ECDHE-RSA TLS 1.2 and TLS 1.3 only signed')
    print('PASS qualify client_mtls: independent server requires the external client certificate in TLS 1.2 and 1.3')
    print('PASS qualify identity_preflight: duplicate schemes and mismatched/mutated SPKI refused before any signing callback')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 tls_external_key_interop.py <consumer>; assertions must be enabled')
    qualify(str(Path(sys.argv[1]).resolve(strict=True)))
