"""Force both winners of TLS publication versus close against a live listener."""
import socket
import ssl
import sys
import tempfile
from pathlib import Path

from https_interop import client_material
from server_rotation_interop import connected, control_command, read_terminal, removed_protocol, request, rotating_peer
from tls_native_interop import LOOP, material


def exercise_publication_race(binary, work, winner):
    mode = f'--race-{winner}-first'
    with rotating_peer(binary, work, mode) as (endpoint, probe, control):
        with connected(work, endpoint, ssl.TLSVersion.TLSv1_2, identity=False) as old:
            old.sendall(request('/hold'))
            if winner == 'publish':
                assert control.readline(128) == b'PUBLISHED 2\n'
                removed_protocol(work, endpoint)
                with connected(work, endpoint, ssl.TLSVersion.TLSv1_3, identity=False) as new:
                    new.sendall(request('/fresh', close=True))
                    read_terminal(new)
                control_command(b'C', probe, control, b'CLOSED 2')
            else:
                assert control.readline(128) == b'CLOSED 1\n'
            try:
                assert old.recv(1) == b'', 'old admitted request replied after security revocation'
            except (ssl.SSLEOFError, ConnectionResetError):
                pass
        try:
            with socket.create_connection((LOOP, endpoint), timeout=3):
                raise AssertionError('reported closed listener still accepts TCP')
        except ConnectionRefusedError:
            pass
    print(f'PASS exercise_publication_race {winner}: exact generation, real TCP retirement and no live owners')


def main(binary):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        for winner in ('close', 'publish'):
            exercise_publication_race(binary, work, winner)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 server_publication_interop.py <https_loopback executable>; assertions required')
    main(sys.argv[1])
