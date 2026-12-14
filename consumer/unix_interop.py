"""Independent AF_UNIX peers for the normal Oros Linux network consumer."""

import ctypes
import os
from pathlib import Path
import selectors
import socket
import stat
import struct
from subprocess import PIPE
import sys
import tempfile

from http_interop import application, expect_exit


def verify_dial(binary, dialect, name):
    requested = name if dialect == 'abstract' else b'./' + name
    address = b'\0' + name if dialect == 'abstract' else name
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(address)
        listener.listen(4)
        listener.settimeout(8)
        with application(binary, '--unix-connect', dialect, requested.hex(), name.hex()) as child:
            peer, source = listener.accept()
            with peer, peer.makefile('rb') as incoming:
                peer.settimeout(7)
                assert source in (b'', ''), 'dial unexpectedly bound a pathname or abstract name'
                assert incoming.read(3) == b'\0\xffi' and incoming.read(1) == b'', 'wrong bytes or missing FIN'
                peer.sendall(b'i\xff\0')
                peer.shutdown(socket.SHUT_WR)
            expect_exit(child, f'PASS --unix-connect {dialect}'.encode())
        listener.setblocking(False)
        try:
            unexpected, _ = listener.accept()
        except BlockingIOError:
            pass
        else:
            unexpected.close()
            raise AssertionError('stopped or invalid dial created an extra connection')
    if dialect == 'pathname':
        assert stat.S_ISSOCK(os.lstat(name).st_mode), 'dial or stream close removed the peer node'
    print(f'PASS unix dial {dialect}: exact name, unnamed source, async/direct binary, independent FIN; no extra dial')


def verify_refusal(binary, dialect, name):
    with application(binary, '--unix-refused', dialect, name.hex(), name.hex()) as child:
        expect_exit(child, f'PASS --unix-refused {dialect}'.encode())
    print(f'PASS unix refused {dialect}: kernel errno, zero progress and the exact attempted destination')


def verify_unrepresentable_peer(binary):
    destination = b'x' * 108
    alias = b'./peer-alias'
    native = ctypes.CDLL(None, use_errno=True)
    native.bind.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        # Linux accepts a 108-byte pathname with no terminating NUL on bind.
        # Python's conventional sockaddr_un wrapper does not represent it.
        address = struct.pack('=H108s', socket.AF_UNIX, destination)
        assert native.bind(listener.fileno(), ctypes.c_char_p(address), len(address)) == 0, ctypes.get_errno()
        listener.listen(1)
        listener.settimeout(8)
        os.symlink(destination, alias)
        with application(binary, '--unix-unrepresentable-peer', 'pathname', alias.hex(), alias.hex()) as child:
            peer, name = listener.accept()
            with peer:
                peer.settimeout(7)
                assert name in (b'', '') and peer.recv(1) == b'', 'the unpublishable descriptor was not retired'
            expect_exit(child, b'PASS --unix-unrepresentable-peer pathname')
    print('PASS unix unrepresentable peer: exact attempted alias, observed unnamed local, absent peer and actual EOF')


def verify_listen(binary, dialect, name, remote):
    local_address, peer_address = (b'\0' + name, b'\0' + remote) if dialect == 'abstract' else (name, remote)
    with application(binary, '--unix-listen', dialect, name.hex(), remote.hex()) as child:
        with selectors.DefaultSelector() as events:
            events.register(child.stdout, selectors.EVENT_READ)
            assert events.select(9) and child.stdout.readline() == b'UNIX LISTENING\n', 'listener not ready'
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer, peer.makefile('rb') as incoming:
            peer.settimeout(7)
            peer.bind(peer_address)
            peer.connect(local_address)
            peer.sendall(b'\0\xffi')
            peer.shutdown(socket.SHUT_WR)
            assert incoming.read(3) == b'i\xff\0' and incoming.read(1) == b'', 'wrong echo or missing FIN'
        expect_exit(child, f'PASS --unix-listen {dialect}'.encode())
    if dialect == 'pathname':
        assert stat.S_ISSOCK(os.lstat(name).st_mode), 'listener unlinked its pathname'
        assert Path('owned-file').read_bytes() == b'owner content', 'listener touched the occupied file'
    print(f'PASS unix listen {dialect}: occupied refusal, exact two names, stop and close, transferred stream survives')


def verify_retired_node(name):
    assert stat.S_ISSOCK(os.lstat(name).st_mode), 'retired bind unlinked the pathname'
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
        try:
            peer.connect(name)
        except ConnectionRefusedError:
            return
        raise AssertionError('retired pathname remains a working listener')


def verify_late_listen(binary):
    with application(binary, '--unix-listen-late', './late.sock', './successor.sock', stdin=PIPE) as child:
        with selectors.DefaultSelector() as events:
            events.register(child.stdout, selectors.EVENT_READ)
            assert events.select(9) and child.stdout.readline() == b'UNIX ROLLED BACK\n', 'rollback not ready'
        verify_retired_node('./late.sock')
        child.stdin.write(b'1')
        child.stdin.flush()
        expect_exit(child, b'PASS --unix-listen-late')
    verify_retired_node('./successor.sock')
    print('PASS unix late bind: stopped after real bind; descriptor retired before engine shutdown; nodes retained')


def verify_clock_shutdown(binary):
    with application(binary, '--unix-listen-clock-shutdown', './clock-shutdown.sock') as child:
        with selectors.DefaultSelector() as events:
            events.register(child.stdout, selectors.EVENT_READ)
            assert events.select(9) and child.stdout.readline() == b'UNIX CLOCK SHUTDOWN\n', 'clock never reentered'
        expect_exit(child, b'PASS --unix-listen-clock-shutdown')
    verify_retired_node('./clock-shutdown.sock')
    print('PASS unix reentrant clock: engine shutdown completed before listener publication')


def main(binary):
    # A relative pathname keeps the occurrence of sun_path's byte limit
    # independent of the parent task directory. No data or names are shared.
    original = Path.cwd()
    with tempfile.TemporaryDirectory(prefix='oros-unix-peer.') as work:
        try:
            os.chdir(work)
            verify_dial(binary, 'pathname', b'./peer-\xfe.sock')
            verify_refusal(binary, 'pathname', b'./missing-\xfe.sock')
            verify_unrepresentable_peer(binary)
            name = os.urandom(12) + b'\0\xff\0'
            verify_dial(binary, 'abstract', name)
            verify_refusal(binary, 'abstract', name)
            Path('owned-file').write_bytes(b'owner content')
            verify_listen(binary, 'pathname', b'./listen-\xfe.sock', b'./client-\xff.sock')
            verify_listen(binary, 'abstract', name, os.urandom(12) + b'\xff\0')
            verify_late_listen(binary)
            verify_clock_shutdown(binary)
        finally:
            os.chdir(original)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 unix_interop.py <race_loopback executable>; assertions must be enabled')
    main(str(Path(sys.argv[1]).resolve(strict=True)))
