"""Verify normal Oros Unix datagrams against independent Linux socket peers."""

import errno
import os
from pathlib import Path
import socket
import stat
import sys
import tempfile
from time import monotonic

from http_interop import application, expect_exit


def socket_peer():
    peer = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    peer.settimeout(8)
    return peer


def await_stage(control, expected):
    marker = expected + b'\n'
    end = monotonic() + 8
    actual = bytearray()
    while len(actual) < len(marker):
        remaining = end - monotonic()
        if remaining <= 0:
            raise TimeoutError(f'missing readiness: {marker!r}, received {bytes(actual)!r}')
        control.settimeout(remaining)
        chunk = control.recv(len(marker) - len(actual))
        if not chunk:
            break
        actual.extend(chunk)
    assert actual == marker, (marker, actual)


def receive_packet(peer):
    data, address = peer.recvfrom(16)
    return data, os.fsencode(address)


def initial_packets(peer, outsider, target):
    assert peer.sendto(b'\0\xffabc', target) == 5
    assert peer.sendto(b'', target) == 0
    assert outsider.sendto(b'u', target) == 1
    assert peer.sendto(b'z', target) == 1


def send_after_filter(peer, outsider, target):
    try:
        outsider.sendto(b'x', target)
    except PermissionError as error:
        assert error.errno == errno.EPERM, error
    else:
        raise AssertionError('connected datagram kernel accepted the unselected sender')
    assert peer.sendto(b'p', target) == 1


def witness_closed(peer, own):
    try:
        peer.sendto(b'closed', own)
    except OSError as error:
        assert error.errno == errno.ECONNREFUSED, error
    else:
        raise AssertionError('closed Unix endpoint still accepts datagrams')


def verify(binary, dialect, own, remote, missing):
    tag = b'\0' if dialect == 'abstract' else b''
    target, peer_name = tag + own, tag + remote
    with socket_peer() as original, socket_peer() as replacement, socket_peer() as outsider, \
            socket.create_server(('127.0.0.1', 0)) as witness:
        original.bind(peer_name)
        witness.settimeout(8)
        with application(binary, '--unix-datagram', dialect, own.hex(), remote.hex(), missing.hex(),
                         str(witness.getsockname()[1])) as child:
            control, _ = witness.accept()
            with control:
                exchange(control, original, replacement, outsider, target, peer_name)
            expect_exit(child, f'PASS unix datagram {dialect}'.encode())
    print(f'PASS unix datagram {dialect}: exact source, copied/full lengths, empty/unnamed/filtered packets, real retirement')
    if dialect == 'pathname':
        print('PASS unix datagram peer identity: connected old owner vs explicit replacement at the same path')


def exchange(control, original, replacement, outsider, target, peer_name):
    pathname = not peer_name.startswith(b'\0')
    await_stage(control, b'UNIX DATAGRAM BOUND')
    initial_packets(original, outsider, target)
    control.sendall(b'1')
    await_stage(control, b'UNIX DATAGRAM CONNECTED')
    assert receive_packet(original) == (b'', target), 'zero send missing, or cancelled bytes reached the peer'
    send_after_filter(original, outsider, target)
    if pathname:
        os.unlink(peer_name)
        replacement.bind(peer_name)
    control.sendall(b'1')
    assert receive_packet(original) == (b'old', target), 'connected send did not retain the old kernel peer'
    if pathname:
        assert receive_packet(replacement) == (b'new', target), 'explicit send did not use the new pathname owner'
    await_stage(control, b'UNIX DATAGRAM CLOSED')
    witness_closed(original, target)
    if pathname:
        assert stat.S_ISSOCK(os.lstat(target).st_mode), 'close removed a caller-owned socket node'
    else:
        with socket_peer() as rebound:
            rebound.bind(target)
    control.sendall(b'1')


def main(binary):
    original = Path.cwd()
    with tempfile.TemporaryDirectory(prefix='oros-unix-datagram-peer.') as work:
        try:
            os.chdir(work)
            verify(binary, 'pathname', b'./local-\xff.sock', b'./peer-\xfe.sock', b'./missing.sock')
            name = os.urandom(12)
            verify(binary, 'abstract', name + b'\0\xff\0', b'p' + name + b'\xff' * 93 + b'\0', name + b'M')
        finally:
            os.chdir(original)
    with application(binary, '--unix-datagram-clock', os.urandom(12).hex(), os.urandom(12).hex()) as child:
        expect_exit(child, b'PASS unix datagram reentrant clock: staged and cleanup self-waits rejected, real socket remains reusable')
    print('PASS unix datagram reentrant clock: both self-waits rejected, original credits return and real successor packets arrive')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 unix_datagram_interop.py <race_loopback executable>; assertions must be enabled')
    main(str(Path(sys.argv[1]).resolve(strict=True)))
