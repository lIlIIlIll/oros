#!/usr/bin/env python3
"""Compare the DNS client's error coordinates with actual UDP and TCP source ports."""
from concurrent.futures import ThreadPoolExecutor
import os
import re
import socket
import subprocess
import sys

from dns_interop import LOOP, exact, question, response


def serve(udp, tcp):
    first, source = udp.recvfrom(512)
    question(first, 1)
    second, sender = udp.recvfrom(512)
    question(second, 1)
    udp.sendto(response(second, 0x8380), sender)
    stream, remote = tcp.accept()
    with stream:
        stream.settimeout(5)
        assert exact(stream, int.from_bytes(exact(stream, 2), 'big')) == second
        stream.sendall(b'\x00')
    third, sender = udp.recvfrom(512)
    question(third, 1)
    tcp.close()
    udp.sendto(response(third, 0x8380), sender)
    return source[1], remote[1]


def main(binary):
    with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp, ThreadPoolExecutor(1) as pool:
        tcp.bind((LOOP, 0))
        tcp.listen(1)
        udp.bind(tcp.getsockname())
        udp.settimeout(6)
        tcp.settimeout(6)
        env = dict(os.environ, OROS_DNS_PEER_PORT=str(udp.getsockname()[1]),
                   OROS_LOOP_INDEX=str(socket.if_nametoindex('lo')))
        peer = pool.submit(serve, udp, tcp)
        result = subprocess.run([binary, '--no-progress', '--no-color', '--no-capture-output', '--timeout-each=15s'],
                                text=True, stdout=subprocess.PIPE, env=env, timeout=35)
        print(result.stdout, end='')
        result.check_returncode()
        udp_port, tcp_port = peer.result(timeout=7)
        assert re.findall(r'DNS (udp|tcp) port=(\d+)', result.stdout) == [('udp', str(udp_port)), ('tcp', str(tcp_port))]
        udp.setblocking(False)
        try:
            udp.recvfrom(512)
        except BlockingIOError:
            print('PASS DNS source ports udp=matched tcp=matched dial=refused extra=0')
        else:
            raise AssertionError('unexpected extra DNS attempt')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('expected one test binary with assertions enabled')
    main(sys.argv[1])
