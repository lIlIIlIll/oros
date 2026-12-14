"""Independent WebSocket Upgrade inside a real HTTP CONNECT/TLS tunnel."""

import base64
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha1
from http.client import parse_headers
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

from https_proxy_interop import WRONG, accept_connect
from tls_native_interop import HOST, LOOP, material
from websocket_interop import read_frame


def web_socket_origin(listener, context):
    raw, _ = listener.accept()
    with raw:
        raw.settimeout(12)
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == "http/1.1"
            with peer.makefile("rb") as wire:
                assert wire.readline(512) == b"GET /chat?secure=1 HTTP/1.1\r\n"
                fields = parse_headers(wire)
                assert fields.get_all("Host") == [f"{HOST}:{listener.getsockname()[1]}"]
                assert fields.get_all("Proxy-Authorization") is None
                assert fields.get_all("Sec-WebSocket-Protocol") == ["chat"]
                key, = fields.get_all("Sec-WebSocket-Key")
                assert len(base64.b64decode(key, validate=True)) == 16
                digest = sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
                peer.sendall(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
                             b"Sec-WebSocket-Protocol: chat\r\nSec-WebSocket-Accept: " + base64.b64encode(digest)
                             + b"\r\n\r\n\x82\x03\x00\xff*")
                read_frame(wire, 2, b"\x00\xff*")
                peer.sendall(b"\x88\x02\x03\xe8")
                read_frame(wire, 8, b"\x03\xe8")
            with peer.unwrap() as transport:
                assert transport.recv(1) == b"", "the CONNECT transport did not retire after close_notify"


def wrong_name_origin(listener, context):
    raw, _ = listener.accept()
    with raw:
        raw.settimeout(12)
        try:
            with context.wrap_socket(raw, server_side=True) as peer:
                assert peer.recv(1) == b"", "unverified TLS peer received a WebSocket Upgrade"
        except (ssl.SSLError, ConnectionResetError):
            pass


def main(binary):
    with tempfile.TemporaryDirectory(prefix="oros-wss-proxy-") as storage:
        work = Path(storage)
        material(work, include_ip=False)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.set_alpn_protocols(["http/1.1"])
        tls.load_cert_chain(work / "server.pem", work / "server.key")
        requested_names = []
        tls.set_servername_callback(lambda _, name, __: requested_names.append(name))
        cases = [(HOST, "/chat?secure=1", 0, web_socket_origin, b"PASS wss\n"),
                 (HOST, "/refused", 3, None, b"PASS wss-proxy refused before TLS\n"),
                 (WRONG, "/chat?secure=1", 4, wrong_name_origin, b"PASS wss-proxy wrong SAN\n")]
        for name, path, profile, backend, expected in cases:
            with socket.create_server((LOOP, 0)) as proxy, socket.create_server((LOOP, 0)) as origin:
                proxy.settimeout(12)
                origin.settimeout(12)
                with ThreadPoolExecutor(2) as pool:
                    relayed = pool.submit(lambda: accept_connect(proxy.accept()[0], origin.getsockname(), profile, wss=True))
                    handled = pool.submit(backend, origin, tls) if backend else None
                    url = f"wss://{name}:{origin.getsockname()[1]}{path}"
                    child = subprocess.run([binary, "--wss-proxy", url, str(proxy.getsockname()[1]), work / "root.der"],
                                           capture_output=True, timeout=18)
                    assert (child.returncode, child.stdout) == (0, expected), child.stderr
                    relayed.result(timeout=13)
                    if handled:
                        handled.result(timeout=13)
                for listener in (proxy, origin):
                    listener.setblocking(False)
                    try:
                        unexpected, _ = listener.accept()
                    except BlockingIOError:
                        continue
                    unexpected.close()
                    raise AssertionError("unexpected CONNECT or TLS dial")
        assert requested_names == [HOST, WRONG], requested_names
    print("PASS main wss_connect: authenticated CONNECT, ALPN and Upgrade, exact binary/Close and close_notify, 407 and SAN mismatch fail closed")


if __name__ == "__main__":
    main(sys.argv[1])
