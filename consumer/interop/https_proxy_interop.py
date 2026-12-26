"""Independent HTTP CONNECT relay and TLS origin; neither is implemented by Oros."""

from concurrent.futures import ThreadPoolExecutor
from http.client import parse_headers
from pathlib import Path
import selectors
import socket
import ssl
import subprocess
import sys
import tempfile

from tls_native_interop import HOST, LOOP, material

WRONG = "wrong.example.test"


def accept_connect(source, backend, index, *, wss=False):
    name = WRONG if index == 4 else HOST
    authority = f"{name}:{backend[1]}"
    source.settimeout(12)
    with source:
        with source.makefile("rb", buffering=0) as input:
            assert input.readline() == f"CONNECT {authority} HTTP/1.1\r\n".encode()
            fields = parse_headers(input)
            assert fields.get_all("Host") == [authority]
            credential = [None, "Basic tunnel-one", "Basic tunnel-two", "Basic refused-fixture", None][index]
            if wss and index != 3:
                credential = "Basic wss-fixture"
            assert fields.get_all("Proxy-Authorization") == ([credential] if credential is not None else None)
            assert fields.get_all("Authorization") is None
            if index == 3:
                source.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\ndenied")
                assert input.read(1) == b"", "client sent encrypted data after proxy refusal"
                return
        with socket.create_connection(backend, timeout=12) as target, selectors.DefaultSelector() as relay:
            status = b"204 No Content" if index == 0 else b"200 Connection Established"
            source.sendall(b"HTTP/1.1 " + status + b"\r\n\r\n")
            relay.register(source, selectors.EVENT_READ, target)
            relay.register(target, selectors.EVENT_READ, source)
            while relay.get_map():
                events = relay.select(12)
                assert events, "TLS tunnel never retired"
                for key, _ in events:
                    try:
                        data = key.fileobj.recv(8192)
                    except ConnectionResetError:
                        if index != 4:
                            raise
                        data = b""
                    if data:
                        try:
                            key.data.sendall(data)
                        except (BrokenPipeError, ConnectionResetError):
                            if index != 4:
                                raise
                    else:
                        relay.unregister(key.fileobj)
                        try:
                            key.data.shutdown(socket.SHUT_WR)
                        except OSError:
                            if index != 4:
                                raise


def serve_origin(raw, tls, port, index):
    with raw:
        raw.settimeout(12)
        try:
            with tls.wrap_socket(raw, server_side=True) as peer:
                if index == 3:
                    assert not peer.recv(1), "unverified TLS peer got application bytes"
                    return
                assert peer.selected_alpn_protocol() == "http/1.1"
                requests = [b"/unauthenticated-a", b"/unauthenticated-b"] if index == 0 else [b"/auth-one" if index == 1 else b"/auth-two"]
                with peer.makefile("rb") as input:
                    for request in requests:
                        assert input.readline() == b"GET " + request + b" HTTP/1.1\r\n"
                        fields = parse_headers(input)
                        assert fields.get_all("Host") == [f"{HOST}:{port}"]
                        assert fields.get_all("Authorization") == ["Bearer origin-fixture"]
                        assert not fields.get_all("Proxy-Authorization"), "proxy credentials entered origin TLS"
                        peer.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\npeer")
                peer.unwrap().close()
        except (ssl.SSLError, ConnectionResetError):
            if index != 3:
                raise


def accept_many(listener, count, service):
    with ThreadPoolExecutor(max_workers=count) as threads:
        jobs = [threads.submit(service, listener.accept()[0], index) for index in range(count)]
        for job in jobs:
            job.result(timeout=16)


def main(binary):
    with tempfile.TemporaryDirectory(prefix="oros-https-proxy-") as work_name:
        work = Path(work_name)
        material(work, include_ip=False)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(work / "server.pem", work / "server.key")
        tls.set_alpn_protocols(["http/1.1"])
        observed_sni = []
        tls.set_servername_callback(lambda _sock, name, _ctx: observed_sni.append(name))
        with socket.create_server((LOOP, 0)) as proxy, socket.create_server((LOOP, 0)) as origin:
            proxy.settimeout(14)
            origin.settimeout(14)
            backend = origin.getsockname()
            with ThreadPoolExecutor(max_workers=2) as threads:
                authorized = threads.submit(accept_many, origin, 4,
                                            lambda sock, i: serve_origin(sock, tls, backend[1], i))
                routed = threads.submit(accept_many, proxy, 5, lambda sock, i: accept_connect(sock, backend, i))
                case = subprocess.run([binary, "--https-proxy", f"https://{HOST}:{backend[1]}",
                                       str(proxy.getsockname()[1]), work / "root.der"], capture_output=True, timeout=20)
                assert (case.returncode, case.stdout) == (0, b"PASS https-proxy AWS-LC\n"), case.stderr
                routed.result(timeout=16)
                authorized.result(timeout=16)
            for listener in (proxy, origin):
                listener.setblocking(False)
                try:
                    unexpected, _ = listener.accept()
                except BlockingIOError:
                    continue
                unexpected.close()
                raise AssertionError("unexpected TCP connection")
        assert observed_sni == [HOST, HOST, HOST, WRONG], observed_sni
    print("PASS main tls_connect: 5 proxy dials, 4 origin TLS handshakes, authenticated isolation, 407 and wrong SAN fail closed")


if __name__ == "__main__":
    main(sys.argv[1])
