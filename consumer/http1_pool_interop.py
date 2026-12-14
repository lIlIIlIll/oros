"""Independently observe exact requests and Linux socket lifetimes on three origins."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import socket
import subprocess
import sys


def expect(condition, detail):
    if not condition:
        raise AssertionError(detail)


def serve(listener, targets, aborted):
    authority = f"127.0.0.1:{listener.getsockname()[1]}".encode()
    connection, _ = listener.accept()
    with connection, connection.makefile("rb") as wire:
        connection.settimeout(12)
        for target in targets:
            request = wire.readline()
            expect(request == b"GET /" + target + b" HTTP/1.1\r\n", ("request", request))
            heads = {}
            while True:
                line = wire.readline()
                expect(line.endswith(b"\r\n"), ("truncated head", line))
                if line == b"\r\n":
                    break
                name, value = line[:-2].split(b":", 1)
                heads.setdefault(name.lower(), []).append(value.strip())
            expect(heads.get(b"host") == [authority], heads)
            connection.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
        try:
            extra = wire.read(1)
        except ConnectionResetError:
            if not aborted:
                raise
            extra = b""
        expect(extra == b"", ("unadmitted request bytes", extra))


def main(binary):
    with ExitStack() as stack:
        listeners = [stack.enter_context(socket.create_server(("127.0.0.1", 0))) for _ in range(3)]
        for listener in listeners:
            listener.settimeout(12)
        members = [(b"held-a",), (b"held-b", b"same-connection"), (b"after-retirement",)]
        with ThreadPoolExecutor(max_workers=3) as pool:
            peers = [pool.submit(serve, listener, targets, i == 0)
                     for i, (listener, targets) in enumerate(zip(listeners, members))]
            endpoints = [f"http://127.0.0.1:{listener.getsockname()[1]}" for listener in listeners]
            result = subprocess.run([binary, "--http1-pool-interop", *endpoints], capture_output=True, timeout=22)
            expect(result.returncode == 0 and result.stdout == b"PASS http1-configured-pool\n",
                   (result.returncode, result.stdout, result.stderr))
            for peer in peers:
                peer.result(timeout=10)
        for listener in listeners:
            listener.setblocking(False)
            try:
                unexpected, _ = listener.accept()
            except BlockingIOError:
                continue
            unexpected.close()
            raise AssertionError("a refused origin still established another TCP socket")
    print("PASS http1_configured_pool caps: 3 native TCP accepts, 4 exact requests, 2 refusals, one retained connection")


if __name__ == "__main__":
    main(sys.argv[1])
