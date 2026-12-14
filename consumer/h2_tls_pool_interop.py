"""H2 pooling on a real TLS origin, with and without an independent CONNECT relay."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, RequestReceived, StreamEnded, StreamReset
from h2.settings import SettingCodes, Settings

from https_proxy_interop import accept_connect, accept_many
from tls_native_interop import HOST, LOOP, material


def serve_h2(raw, tls, authority, expected):
    with raw:
        raw.settimeout(12)
        with tls.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == "h2"
            h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
            h2.local_settings = Settings(client=False, initial_values={SettingCodes.MAX_CONCURRENT_STREAMS: 2})
            h2.initiate_connection()
            peer.sendall(h2.data_to_send())
            heads, finished, drains = {}, [], []
            while (wire := peer.recv(8192)):
                for event in h2.receive_data(wire):
                    if isinstance(event, RequestReceived):
                        number = event.stream_id
                        fields = dict(event.headers)
                        assert number in expected and number not in heads and not drains
                        assert fields[":scheme"] == "https" and fields[":authority"] == authority
                        assert fields[":path"] == expected[number][0] and "proxy-authorization" not in fields
                        if fields[":path"] != "/h2-last":
                            assert fields["authorization"] == "Bearer origin-h2"
                        heads[number] = fields[":path"]
                    elif isinstance(event, StreamEnded):
                        assert event.stream_id in heads
                        finished.append(event.stream_id)
                    elif isinstance(event, ConnectionTerminated):
                        drains.append((event.last_stream_id, int(event.error_code)))
                    elif isinstance(event, StreamReset):
                        raise AssertionError(f"completed TLS stream was reset: {event}")
                # Do not answer the anonymous first stream until both HEADERS
                # have arrived on the same TLS socket. The caller opens both
                # streams before waiting for either response.
                if len(expected) == 1 or 3 in heads:
                    for stream in finished:
                        h2.send_headers(stream, [(":status", "200")])
                        h2.send_data(stream, expected[stream][1], end_stream=True)
                    finished.clear()
                pending = h2.data_to_send()
                if pending:
                    peer.sendall(pending)
            assert sorted(heads) == list(expected) and not finished and drains == [(0, 0)], (heads, drains)
            with peer.unwrap() as tcp:
                assert tcp.recv(1) == b"", "TLS close did not retire the owned TCP channel"


def no_pending(listener):
    listener.setblocking(False)
    try:
        peer, _ = listener.accept()
    except BlockingIOError:
        return
    peer.close()
    raise AssertionError("unexpected TLS or proxy connection")


def exercise(binary, work, via_proxy):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.set_alpn_protocols(["h2"])
    tls.load_cert_chain(work / "server.pem", work / "server.key")
    names = []
    tls.set_servername_callback(lambda _, name, __: names.append(name))
    schedule = [{1: ("/h2-one", b"1"), 3: ("/h2-two", b"2"), 5: ("/h2-last", b"3")}]
    if via_proxy:
        schedule.extend([{1: ("/auth-one", b"A")}, {1: ("/auth-two", b"B")}])
    with socket.create_server((LOOP, 0)) as origin, socket.create_server((LOOP, 0)) as proxy:
        origin.settimeout(13)
        proxy.settimeout(13)
        port = origin.getsockname()[1]
        authority = f"{HOST}:{port}"
        with ThreadPoolExecutor(2) as tasks:
            serving = tasks.submit(accept_many, origin, len(schedule),
                                   lambda peer, idx: serve_h2(peer, tls, authority, schedule[idx]))
            relaying = tasks.submit(accept_many, proxy, 4,
                                    lambda peer, idx: accept_connect(peer, origin.getsockname(), idx)) if via_proxy else None
            endpoint = str(proxy.getsockname()[1]) if via_proxy else "direct"
            command = [binary, "--h2-pool", f"https://{authority}", endpoint, work / "root.der"]
            result = subprocess.run(command, capture_output=True, timeout=18)
            assert (result.returncode, result.stdout) == (0, b"PASS h2 TLS pool AWS-LC\n"), result.stderr
            if relaying:
                relaying.result(timeout=15)
            serving.result(timeout=15)
        no_pending(origin)
        no_pending(proxy)
    assert names == [HOST] * len(schedule), names


def main(binary):
    with tempfile.TemporaryDirectory(prefix="oros-h2-tls-pool-") as temporary:
        work = Path(temporary)
        material(work, include_ip=False)
        exercise(binary, work, False)
        print("PASS main h2_tls_pool: one authenticated ALPN h2 session for streams 1, 3 and 5; GOAWAY, close_notify, EOF")
        exercise(binary, work, True)
        print("PASS main h2_connect_pool: anonymous TLS reused, two isolated authenticated sessions, 407 without TLS, all terminals retired")


if __name__ == "__main__":
    main(sys.argv[1])
