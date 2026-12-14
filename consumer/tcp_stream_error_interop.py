"""Independent Linux peer for data followed by FIN or RST, plus empty RST."""
import selectors
import socket
import struct
import subprocess
import sys


def stream_errors(binary):
    for mode in ('fin', 'reset', 'prefix'):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            listener.settimeout(6)
            with subprocess.Popen([binary, '--stream-error', str(listener.getsockname()[1]), mode], bufsize=0,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                try:
                    with listener.accept()[0] as peer, selectors.DefaultSelector() as readable:
                        peer.settimeout(5)
                        readable.register(proc.stdout, selectors.EVENT_READ)
                        assert readable.select(5) and proc.stdout.readline() == b'CONNECTED\n'
                        if mode != 'reset':
                            peer.sendall(b'ab')
                        if mode == 'fin':
                            peer.shutdown(socket.SHUT_WR)
                        else:
                            peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                            peer.close()
                        proc.stdin.write(b'1')
                        proc.stdin.close()
                        proc.stdin = None
                        if mode == 'fin':
                            assert peer.recv(1) == b''
                    out, err = proc.communicate(timeout=8)
                    assert (proc.returncode, out) == (0, f'PASS stream-error {mode}\n'.encode()), err[-1200:]
                except Exception as error:
                    if proc.poll() is None:
                        proc.kill()
                    _, err = proc.communicate(timeout=2)
                    raise RuntimeError(f'{mode}: stream exchange failed: {error}; consumer: {err[-1400:]!r}') from error
    print('PASS stream_errors socket_data: exact TCP prefix then FIN or RST, empty RST, actual socket EPIPE, '
          'untouched suffix and repeated Async observation')


if __name__ == '__main__':
    stream_errors(sys.argv[1])
