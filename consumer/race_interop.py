#!/usr/bin/env python3
"""Both native TCP accepts must happen; only the transferred one may send bytes."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
import selectors
import socket
import subprocess


def receive(listener):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(8)
        payload = bytearray()
        while len(payload) != 3:
            part = peer.recv(3 - len(payload))
            if not part:
                assert not payload, 'partially transferred losing TCP stream'
                return 'closed'
            payload.extend(part)
        assert payload == b'\0\xf1M'
        peer.sendall(payload[::-1]); assert not peer.recv(1)
        return 'owned'


def listener(binary):
    with subprocess.Popen([binary, '--listener'], bufsize=0, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            with selectors.DefaultSelector() as events:
                events.register(proc.stdout, selectors.EVENT_READ)
                for backlog in (128, 1, 65535):
                    assert events.select(10), 'listener not ready'
                    ready = proc.stdout.readline().split()
                    assert len(ready) == 2 and int(ready[0]) == backlog, ready
                    for message in (b'a', b'z'):
                        with socket.create_connection(('127.0.0.1', int(ready[1])), timeout=6) as peer:
                            peer.sendall(message)
                            assert peer.recv(1) == message and peer.recv(1) == b''
            out, err = proc.communicate(timeout=9)
            assert (proc.returncode, out) == (0, b'PASS listener\n'), err[-900:]
        except Exception as error:
            if proc.poll() is None:
                proc.kill()
            _, err = proc.communicate(timeout=3)
            raise RuntimeError(f'listener exchange failed: {error}; consumer: {err[-1400:]!r}') from error
        finally:
            if proc.poll() is None:
                proc.kill()
    print('PASS listener admission: bounded backlog and stopped bind; real occupied address, cancelled post-bind '
          'and successful rebind; cancelled and expired accept, six TCP echoes and EOF')


def skipped_candidate(binary):
    with socket.create_server(('::1', 0), family=socket.AF_INET6) as primary, \
            socket.create_server(('127.0.0.1', 0)) as skipped, ThreadPoolExecutor(1) as pool:
        primary.settimeout(8)
        peer = pool.submit(receive, primary)
        ports = (str(primary.getsockname()[1]), str(skipped.getsockname()[1]))
        result = subprocess.run([binary, '--skipped', *ports], capture_output=True, timeout=10)
        assert result.returncode == 0, result.stderr[:1200]
        assert peer.result() == 'owned'
        skipped.setblocking(False)
        try:
            extra, _ = skipped.accept()
        except BlockingIOError:
            pass
        else:
            extra.close()
            raise AssertionError('the skipped IPv4 candidate reached a real listener')
    print('PASS IPv6-first: one binary exchange and explicit candidate-2 skip; live IPv4 listener saw no connect')


def main():
    if not __debug__:
        raise SystemExit('race_interop.py requires assertions')
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument('binary', type=Path)
    binary = parser.parse_args().binary.resolve(strict=True)
    with ExitStack() as stack:
        servers = [stack.enter_context(socket.socket()) for _ in range(2)]
        pool = stack.enter_context(ThreadPoolExecutor(2))
        jobs = []
        for server in servers:
            server.settimeout(8); server.bind(('127.0.0.1', 0)); server.listen(1)
            jobs.append(pool.submit(receive, server))
        result = subprocess.run([binary, *(str(s.getsockname()[1]) for s in servers)], capture_output=True, timeout=10)
        if result.returncode: raise RuntimeError(f'connector exited {result.returncode}: {result.stderr[:800]!r}')
        assert sorted(j.result() for j in jobs) == ['closed', 'owned']
    print('PASS TCP race: two successful native connects, one binary exchange, one losing peer EOF')
    listener(binary)
    skipped_candidate(binary)


if __name__ == '__main__':
    main()
