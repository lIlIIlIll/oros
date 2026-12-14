"""Independent TLS peer for the test-only live AWS-LC pending signature witness."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import selectors
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile

from tls_external_key_interop import HOST, prepare


def line(process):
    with selectors.DefaultSelector() as ready:
        ready.register(process.stdout, selectors.EVENT_READ)
        assert ready.select(10), 'the managed witness did not respond'
        return process.stdout.readline()


def observe_peer(port, work, version):
    context = ssl.create_default_context(cafile=str(work / 'root.pem'))
    context.minimum_version = context.maximum_version = version
    with socket.create_connection(('127.0.0.1', port), timeout=12) as raw:
        with context.wrap_socket(raw, server_hostname=HOST, do_handshake_on_connect=False) as tls:
            try:
                tls.do_handshake()
            except (ssl.SSLEOFError, ConnectionResetError):
                return
    raise AssertionError('the stopped handshake was published or did not end with a transport terminal')


def cancel_after_request(app, control, peer):
    pending = control.recv(1)
    assert pending in (b'P', b'p'), 'no real pending AWS-LC signature request'
    app.stdin.write(b'C')
    app.stdin.close()
    app.stdin = None
    assert line(app) == b'CANCELLED\n', 'owner had not published cancellation when the native call was released'
    control.sendall(b'C')
    assert control.recv(1) == b'F', 'missing successful native refusal'
    assert control.recv(1) == b'D', 'missing native engine destruction'
    # Engine disposal is held in the live process. A peer terminal here cannot
    # be caused by later network shutdown, process exit or peer-side close.
    peer.result(timeout=12)
    control.sendall(b'R')
    output, error = app.communicate(timeout=10)
    assert (app.returncode, output, error) == (0, b'RETIRED Cancelled(0) callbacks=0\n', b'')
    return 'nonzero' if pending == b'P' else 'zero'


def qualify_one(binary, openssl, work, version):
    paths = [str(work / name) for name in ('server.key', 'leaf.der', 'server.spki')]
    with ThreadPoolExecutor(max_workers=1) as peers:
        driver, witness = socket.socketpair()
        with driver, witness:
            driver.settimeout(10)
            env = os.environ | {'OROS_TLS_PENDING_WITNESS_FD': str(witness.fileno())}
            with subprocess.Popen([binary, 'pending-key', openssl, *paths], env=env, pass_fds=(witness.fileno(),),
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  bufsize=0) as app:
                try:
                    witness.close()
                    port = int(line(app))
                    peer = peers.submit(observe_peer, port, work, version)
                    buffered = cancel_after_request(app, driver, peer)
                finally:
                    if app.poll() is None:
                        # EOF wakes any native gate on the failure path.
                        driver.close()
                        app.kill()
    print(f'PASS qualify_one {version.name}: native refused once, no callback, peer terminated before host shutdown; '
          f'pending-ciphertext={buffered}')


def qualify(binary):
    openssl = shutil.which('openssl')
    if openssl is None:
        raise RuntimeError('OpenSSL fixture tool unavailable')
    with tempfile.TemporaryDirectory(prefix='tls-pending-key.') as tmp:
        work = Path(tmp)
        prepare(work, openssl)
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            qualify_one(binary, openssl, work, version)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 tls_pending_key_interop.py <wrapped TLS consumer>; assertions must be enabled')
    qualify(str(Path(sys.argv[1]).resolve(strict=True)))
