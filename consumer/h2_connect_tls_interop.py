"""Verify RFC 8441 opt-in and graceful retirement over authenticated TLS."""
import selectors
import socket
import ssl
import subprocess
import sys
import tempfile
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, DataReceived, ResponseReceived, StreamEnded
from h2.settings import SettingCodes

from https_interop import HOST, client_material, material


def check_tunnel(peer, port):
    h2 = H2Connection(config=H2Configuration(client_side=True, header_encoding="ascii"))
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    opened = reacted = ended = False
    goaways, echoed = [], bytearray()
    while (wire := peer.recv(4096)):
        for event in h2.receive_data(wire):
            if isinstance(event, ResponseReceived):
                assert event.stream_id == 1 and dict(event.headers)[":status"] == "200"
                assert not reacted
                reacted = True
                h2.send_data(1, b"\x00\xff", end_stream=True)
            elif isinstance(event, DataReceived):
                assert event.stream_id == 1 and reacted
                echoed.extend(event.data)
            elif isinstance(event, StreamEnded):
                assert event.stream_id == 1 and echoed == b"\xff\x00"
                ended = True
            elif isinstance(event, ConnectionTerminated):
                goaways.append((event.last_stream_id, int(event.error_code)))
        if not opened and h2.remote_settings[SettingCodes.ENABLE_CONNECT_PROTOCOL] == 1:
            h2.send_headers(1, [(":method", "CONNECT"), (":protocol", "example"), (":scheme", "https"),
                                 (":authority", f"{HOST}:{port}"), (":path", "/mutual-tunnel")])
            opened = True
        if (out := h2.data_to_send()):
            peer.sendall(out)
    assert opened and ended and goaways == [(1, 0)]
    with peer.unwrap() as raw:
        assert raw.recv(1) == b""


def exchange(binary, work, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_verify_locations(cafile=work / "root.pem")
    ctx.set_alpn_protocols(["h2"])
    ctx.load_cert_chain(work / "client-root.pem", work / "client-root.key")
    args = [binary, "--serve-mtls-connect", work / "root.der", work / "server.der", work / "server.pk8"]
    with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(child.stdout, selectors.EVENT_READ)
                assert ready.select(10), "Oros TLS listener did not start"
                port = int(child.stdout.readline())
            with socket.create_connection(("127.0.0.1", port), timeout=10) as raw:
                with ctx.wrap_socket(raw, server_hostname=HOST, suppress_ragged_eofs=False) as peer:
                    assert peer.selected_alpn_protocol() == "h2" and peer.version().replace(".", "_") == version.name
                    check_tunnel(peer, port)
            stdout, errors = child.communicate(timeout=10)
            assert not stdout and child.returncode == 0, errors
        finally:
            if child.poll() is None:
                child.kill()
    print(f"PASS main {version.name}: authenticated RFC8441 setting, exact duplex tunnel, close_notify and EOF")


def main(binary):
    with tempfile.TemporaryDirectory(prefix="oros-h2-tls-connect-") as temporary:
        work = Path(temporary)
        material(work, include_ip=False)
        client_material(work)
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            exchange(binary, work, version)


if __name__ == "__main__":
    main(sys.argv[1])
