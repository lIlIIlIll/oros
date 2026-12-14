"""Independent HTTP/1.1 CONNECT peer for the native Oros owned duplex."""

import socket
import subprocess
import sys
from http.client import parse_headers


def serve(listener, accepted, authority, authorization=None):
    conn, _ = listener.accept()
    with conn, conn.makefile("rb") as wire:
        conn.settimeout(8)
        assert wire.readline() == f"CONNECT {authority} HTTP/1.1\r\n".encode()
        heads = parse_headers(wire)
        assert heads.get_all("Host") == [authority]
        assert heads.get_all("Proxy-Authorization") == authorization
        if accepted:
            conn.sendall(b"HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 204 No Content\r\n\r\nprefetch-")
            assert wire.read(18) == b"client-over-tunnel"
            conn.sendall(b"following")
            conn.shutdown(socket.SHUT_WR)
        else:
            conn.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\ndenied")
        assert wire.read(1) == b"", "owned TCP duplex was not terminated"


def main(binary):
    verify(binary, pooled=False)
    verify(binary, pooled=True)
    verify(binary, pooled=True, through_proxy=True)


def verify(binary, pooled, through_proxy=False):
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(10)
        address = f"127.0.0.1:{listener.getsockname()[1]}"
        endpoint = f"http://{address}/not-a-connect-target"
        mode = "http1-connect-pool" if pooled else "http1-connect-interop"
        authority = address if pooled and not through_proxy else "[2001:db8::8]:443"
        args = [binary, f"--{mode}", endpoint]
        if through_proxy:
            args = [binary, f"--{mode}", f"https://{authority}/not-a-connect-target", endpoint]
        with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                serve(listener, True, authority, ["Basic tunnel-fixture"] if through_proxy or not pooled else None)
                serve(listener, False, authority, ["Basic tunnel-fixture"] if through_proxy else None)
                out, err = child.communicate(timeout=10)
                assert (child.returncode, out) == (0, f"PASS {mode}\n".encode()), err
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
    if through_proxy:
        print("PASS pooled CONNECT via proxy: one authority-form hop on each socket, policy credentials, readable 407")
    elif pooled:
        print("PASS pooled CONNECT: one charged tunnel survives both seals and client close, then refunds on real EOF")
    else:
        print("PASS main connect: actual TCP authority, 103 then 204, ordered upgraded bytes, readable 407, two terminal sockets")


if __name__ == "__main__":
    main(sys.argv[1])
