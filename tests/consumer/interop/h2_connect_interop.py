"""Real logical CONNECT in both roles, independently driven with hyper-h2."""
import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, DataReceived, RequestReceived, ResponseReceived, StreamEnded, StreamReset
from h2.settings import SettingCodes

from h2_drain_interop import exercise


def serve(peer):
    # Validate pseudo-fields explicitly: the hyper-h2 generic request validator
    # requires :scheme/:path even for ordinary CONNECT.
    h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii",
                                             validate_inbound_headers=False))
    h2.initiate_connection()
    h2.update_settings({SettingCodes.ENABLE_CONNECT_PROTOCOL: 1})
    peer.sendall(h2.data_to_send())
    requests, data, ended, goaways = {}, {1: bytearray(), 3: bytearray(), 7: bytearray()}, [], []
    while (wire := peer.recv(8192)):
        for event in h2.receive_data(wire):
            if isinstance(event, RequestReceived):
                stream = event.stream_id
                head = dict(event.headers)
                assert stream not in requests and not goaways
                requests[stream] = head
                respond_to_connect(h2, stream, head)
            elif isinstance(event, DataReceived):
                data[event.stream_id].extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamEnded):
                stream = event.stream_id
                ended.append(stream)
                if stream in (1, 3):
                    h2.send_data(stream, bytes(reversed(data[stream])), end_stream=True)
                elif stream == 7:
                    assert data[stream] == b""
                    h2.send_data(7, b"No")
                    h2.send_headers(7, [("x-final", "done")], end_stream=True)
            elif isinstance(event, ConnectionTerminated):
                goaways.append((event.last_stream_id, int(event.error_code)))
            elif isinstance(event, StreamReset):
                raise AssertionError(f"unexpected local reset: {event}")
        if (out := h2.data_to_send()):
            peer.sendall(out)
    assert sorted(requests) == sorted(ended) == [1, 3, 5, 7]
    assert data == {1: b"\x00\xff", 3: b"\x02\x80", 7: b""} and goaways == [(0, 0)]


def respond_to_connect(h2, stream, head):
    if stream == 1:
        assert head == {":method": "CONNECT", ":authority": "[::1]:8080"}
        h2.send_headers(stream, [(":status", "200")])
    elif stream == 3:
        assert head[":scheme"] == "http" and head[":authority"].startswith("127.0.0.1:")
        assert head[":method"] == "CONNECT" and head[":path"] == "/protocol" and head[":protocol"] == "example"
        h2.send_headers(stream, [(":status", "103")])
        h2.send_headers(stream, [(":status", "204")])
    elif stream == 5:
        assert head[":method"] == "GET" and head[":path"] == "/sibling"
        h2.send_headers(5, [(":status", "200")])
        h2.send_data(5, b"*", end_stream=True)
    elif stream == 7:
        assert head == {":method": "CONNECT", ":authority": "rejected.example.test:443",
                        "proxy-authorization": "Basic explicit-hop"}
        h2.send_headers(7, [(":status", "407"), ("content-length", "2")])
    else:
        raise AssertionError(stream)


def send_client_requests(peer, h2, port):
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    while h2.remote_settings[SettingCodes.ENABLE_CONNECT_PROTOCOL] != 1:
        wire = peer.recv(4096)
        assert wire, "server closed before enabling extended CONNECT"
        h2.receive_data(wire)
    authority = f"127.0.0.1:{port}"
    h2.send_headers(1, [(":method", "CONNECT"), (":authority", "[::1]:8443")])
    h2.send_headers(3, [(":method", "CONNECT"), (":protocol", "example"), (":scheme", "http"),
                         (":authority", authority), (":path", "/tunnel")])
    h2.send_headers(5, [(":method", "GET"), (":scheme", "http"), (":authority", authority),
                         (":path", "/sibling")], end_stream=True)
    peer.sendall(h2.data_to_send())


def check_server(peer, port):
    h2 = H2Connection(config=H2Configuration(client_side=True, header_encoding="ascii",
                                             validate_outbound_headers=False))
    send_client_requests(peer, h2, port)
    heads, data, ended, goaway = {}, {1: bytearray(), 3: bytearray()}, [], []
    payloads = {1: b"\x00\xff", 3: b"\x80\x02"}
    while (wire := peer.recv(8192)):
        for event in h2.receive_data(wire):
            if isinstance(event, ResponseReceived):
                stream = event.stream_id
                assert stream not in heads
                heads[stream] = dict(event.headers)[":status"]
                if stream in payloads:
                    h2.send_data(stream, payloads[stream], end_stream=True)
            elif isinstance(event, DataReceived):
                assert event.stream_id in heads and event.stream_id in data
                data[event.stream_id].extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamEnded):
                ended.append(event.stream_id)
            elif isinstance(event, ConnectionTerminated):
                goaway.append((event.last_stream_id, int(event.error_code)))
            elif isinstance(event, StreamReset):
                raise AssertionError(f"unexpected reset: {event}")
        if (out := h2.data_to_send()):
            peer.sendall(out)
    assert list(heads) == [5, 1, 3] and heads == {5: "204", 1: "200", 3: "200"}
    assert data == {1: b"\xff\x00", 3: b"\x02\x80"} and sorted(ended) == [1, 3, 5] and goaway == [(5, 0)]


def main(binary):
    exercise(binary, "connect", serve, b"PASS h2c logical CONNECT\n")
    print("PASS main client_connect: normal and extended tunnels, independent half-close, sibling, 407 with trailers, TCP EOF")
    with subprocess.Popen([binary, "connect-server"], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            port = int(child.stdout.readline())
            with socket.create_connection(("127.0.0.1", port), timeout=10) as peer:
                check_server(peer, port)
            remaining, errors = child.communicate(timeout=10)
            assert not remaining and child.returncode == 0, errors
        finally:
            if child.poll() is None:
                child.kill()
    print("PASS main server_connect: explicit RFC8441 setting, exact ordinary and extended DATA, sibling, GOAWAY and TCP EOF")


if __name__ == "__main__":
    main(sys.argv[1])
