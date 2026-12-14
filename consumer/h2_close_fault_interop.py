"""Prove H2 pool retirement after real close(2) plus a qualification-only late EIO."""

import os
from pathlib import Path
import selectors
import socket
import subprocess
import sys

from h2_pool_interop import serve


def receive_exact(channel, count):
    received = bytearray()
    while len(received) < count:
        data = channel.recv(count - len(received))
        assert data, 'the native witness closed early'
        received.extend(data)
    return bytes(received)


def verify_pool(binary, shim):
    with (socket.create_server(('0.0.0.0', 0)) as listener,
          selectors.DefaultSelector() as ready):
        driver, app = socket.socketpair()
        with driver, app:
            driver.settimeout(10)
            listener.settimeout(10)
            port = listener.getsockname()[1]
            env = os.environ | dict(LD_PRELOAD=shim, CONFIG_HTTP_WITNESS_FD=str(app.fileno()),
                                    CONFIG_HTTP_PORT_A=str(port), CONFIG_HTTP_PORT_B=str(port),
                                    CONFIG_HTTP_NO_ROUTE='0', CONFIG_HTTP_CLOSE_FAULT='1')
            with subprocess.Popen([binary, 'pool-close-fault', str(port)], env=env, pass_fds=(app.fileno(),),
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    app.close()
                    assert receive_exact(driver, 2) == b'LA'
                    peer, _ = listener.accept()
                    with peer:
                        peer.settimeout(10)
                        serve(peer, f'127.0.0.1:{port}', {1: ('/first', b'', 200, b'\x01')}, 1)
                    assert receive_exact(driver, 1) == b'E', 'the first peer EOF was not caused by the real close'
                    ready.register(child.stdout, selectors.EVENT_READ)
                    assert ready.select(10) and child.stdout.readline() == b'RETIRED EIO(5,0)\n'
                    ready.unregister(child.stdout)
                    ready.register(listener, selectors.EVENT_READ)
                    ready.register(driver, selectors.EVENT_READ)
                    assert not ready.select(0), 'the failing replacement attempt made a TCP connect or accepted a peer'
                    child.stdin.write(b'1')
                    child.stdin.close()
                    child.stdin = None
                    assert receive_exact(driver, 1) == b'B', 'missing or nonunique successor connect attempt'
                    ready.unregister(driver)
                    peer, _ = listener.accept()
                    with peer:
                        peer.settimeout(10)
                        serve(peer, f'127.0.0.2:{port}', {1: ('/second', b'', 202, b'\x02')}, 1)
                    assert receive_exact(driver, 1) == b'Q', 'unexpected extra native terminal or dial'
                    driver.sendall(b'R')
                    output, error = child.communicate(timeout=10)
                    assert child.returncode == 0 and output == b'PASS h2c pool-close-fault\n', error
                    assert not ready.select(0), 'unexpected third TCP accept'
                finally:
                    if child.poll() is None:
                        child.kill()
    print('PASS verify_pool late_eio: one successful native close then EIO, failed request did not dial, next request reused the slot')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit('Usage: python3 h2_close_fault_interop.py <h2_loopback> <close witness .so>; assertions must be enabled')
    verify_pool(*(str(Path(name).resolve(strict=True)) for name in sys.argv[1:]))
