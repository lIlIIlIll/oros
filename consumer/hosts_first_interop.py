#!/usr/bin/env python3
"""Check the complete question sequence of the explicit hosts/DNS route."""
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile

from dns_interop import LOOP, answer, response


def serve(peer):
    peer.settimeout(10)
    for suffix, address in [(b'\x06search\x04test', '192.0.2.41'), (b'', '192.0.2.42')]:
        name = b'\x07missing\x04test' + suffix + b'\x00'
        for family in (1, 28):
            query, source = peer.recvfrom(65535)
            assert query[4:12] == struct.pack('!4H', 1, 0, 0, 0)
            assert query[12:] == name + struct.pack('!HH', family, 1), query
            payload = answer(query, family, 30, address) if family == 1 else response(query, 0x8180)
            peer.sendto(payload, source)


def main(binary):
    case = 'exactHostsHitPrecedesSuffixAndMissPreservesRootDot'
    with tempfile.TemporaryDirectory() as folder, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as peer:
        path = Path(folder) / 'hosts'
        path.write_text('127.0.0.21 precedence.test PRECEDENCE.TEST.\n', encoding='ascii')
        peer.bind((LOOP, 0))
        env = dict(os.environ, OROS_HOSTS_FIXTURE=str(path), OROS_HOSTS_DNS_PORT=str(peer.getsockname()[1]))
        with subprocess.Popen([binary, '--filter=' + case, '--no-progress', '--no-color', '--timeout-each=15s'],
                              env=env) as child:
            try:
                serve(peer)
                if child.wait(timeout=10):
                    raise RuntimeError('hosts consumer failed')
            finally:
                if child.poll() is None:
                    child.kill()
        peer.setblocking(False)
        try:
            extra, _ = peer.recvfrom(65535)
        except BlockingIOError:
            print('PASS hosts=local suffix=A,AAAA absolute=A,AAAA extra=0')
        else:
            raise AssertionError(f'unexpected DNS query: {extra!r}')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('expected one test binary and enabled assertions')
    main(sys.argv[1])
