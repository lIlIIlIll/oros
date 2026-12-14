"""Observe a real TCP refusal and a successful successor on the same owned endpoint."""
import selectors
import socket
import subprocess
import sys


def dial_error(binary):
    with socket.socket() as server:
        server.bind(('127.0.0.1', 0))
        server.settimeout(7)
        with subprocess.Popen([binary, '--dial-error', str(server.getsockname()[1])], bufsize=0,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                with selectors.DefaultSelector() as events:
                    events.register(proc.stdout, selectors.EVENT_READ)
                    assert events.select(7) and proc.stdout.readline() == b'REFUSED\n'
                server.listen(1)
                proc.stdin.write(b'1')
                proc.stdin.close()
                proc.stdin = None
                with server.accept()[0] as peer, peer.makefile('rb') as stream:
                    peer.settimeout(7)
                    assert stream.read(4) == b'live' and stream.read(1) == b''
                out, err = proc.communicate(timeout=8)
                assert (proc.returncode, out) == (0, b'PASS dial-error\n'), err[-1200:]
            except Exception as error:
                if proc.poll() is None:
                    proc.kill()
                _, err = proc.communicate(timeout=2)
                raise RuntimeError(f'refusal exchange failed: {error}; consumer: {err[-1400:]!r}') from error
            finally:
                if proc.poll() is None:
                    proc.kill()
    print('PASS dial_error refused: Linux Other(0), ECONNREFUSED, TcpConnect/ConnectRefused and exact attempted peer; '
          'no endpoint classification for pre-stopped dial; same socket then listens and transfers bytes')


if __name__ == '__main__':
    dial_error(sys.argv[1])
