"""Use normal external IPv4 and IPv6 TCP peers for live option adoption."""

import os
import re
import selectors
import socket
import sys
from time import monotonic

from http_interop import application, expect_exit


def exchange(peer):
    peer.settimeout(8)
    with peer.makefile('rb') as incoming:
        assert incoming.read(7) == b'options' and incoming.read(1) == b'', 'live controls lost the real TCP prefix or FIN'
        peer.sendall(b'\0\xffr')
        peer.shutdown(socket.SHUT_WR)


def dial(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        with application(binary, '--tcp-live-dial', str(listener.getsockname()[1])) as child:
            peer, _ = listener.accept()
            with peer:
                exchange(peer)
            expect_exit(child, b'PASS tcp live options')
    print('PASS tcp live options dialed IPv4: update and refuse batches, preserve both traffic directions and FIN')


def listen_port(child):
    limit = monotonic() + 8
    line = bytearray()
    with selectors.DefaultSelector() as watch:
        watch.register(child.stdout, selectors.EVENT_READ)
        while not line.endswith(b'\n') and len(line) < 30:
            remaining = limit - monotonic()
            if remaining <= 0 or not watch.select(remaining):
                raise TimeoutError('missing TCP option listener port')
            chunk = os.read(child.stdout.fileno(), 1)
            if not chunk:
                break
            line.extend(chunk)
    match = re.fullmatch(rb'TCP LIVE OPTIONS (\d{1,5})\n', line)
    assert match, bytes(line)
    return int(match.group(1))


def accept(binary):
    with application(binary, '--tcp-live-accept') as child:
        port = listen_port(child)
        with socket.create_connection(('::1', port), timeout=8) as peer:
            exchange(peer)
        expect_exit(child, b'PASS tcp live options')
    print('PASS tcp live options accepted IPv6: original stream stays configurable after listener close and first SHUT_WR')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 tcp_live_options_interop.py <race_loopback executable>; assertions must be enabled')
    dial(sys.argv[1])
    accept(sys.argv[1])
