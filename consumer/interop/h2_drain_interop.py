"""Real h2c local drain, with a peer that honors a directional GOAWAY."""

import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import DataReceived, RequestReceived, SettingsAcknowledged, StreamEnded, StreamReset
from hyperframe.frame import Frame, GoAwayFrame

PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"


def receive_exact(peer, size, first=False):
    result = bytearray()
    while len(result) < size:
        chunk = peer.recv(size - len(result))
        if not chunk and first and not result:
            return None
        assert chunk, "TCP closed inside the HTTP/2 frame"
        result.extend(chunk)
    return bytes(result)


def serve(peer):
    h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
    assert receive_exact(peer, len(PREFACE)) == PREFACE
    h2.receive_data(PREFACE)
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    heads, data, resets, goaway = {}, bytearray(), [], []
    complete = acked = False
    while (header := receive_exact(peer, 9, first=True)) is not None:
        frame, size = Frame.parse_frame_header(memoryview(header))
        payload = receive_exact(peer, size)
        if isinstance(frame, GoAwayFrame):
            frame.parse_body(memoryview(payload))
            goaway.append((frame.last_stream_id, frame.error_code))
            assert len(goaway) == 1 and heads == {1: "/draining", 3: "/cancelled"}
            # hyper-h2 closes both directions when it parses GOAWAY. The wire
            # condition above is checked independently; retain the codec only
            # for streams that already existed, which are allowed to finish.
            continue
        for event in h2.receive_data(header + payload):
            if isinstance(event, RequestReceived):
                assert not goaway, "the client opened a stream after GOAWAY"
                heads[event.stream_id] = dict(event.headers)[":path"]
            elif isinstance(event, DataReceived):
                assert goaway and event.stream_id == 1
                data.extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamReset):
                assert goaway
                resets.append((event.stream_id, int(event.error_code)))
            elif isinstance(event, SettingsAcknowledged):
                acked = True
            elif isinstance(event, StreamEnded):
                assert goaway and event.stream_id == 1 and data == b"after-goaway"
                h2.send_headers(1, [(":status", "200")])
                h2.send_data(1, b"\x00\xff*", end_stream=True)
                complete = True
        pending = h2.data_to_send()
        if pending:
            peer.sendall(pending)
    assert complete and acked and resets == [(3, 8)] and goaway == [(0, 0)], (resets, goaway)


def serve_remote(peer):
    h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
    assert receive_exact(peer, len(PREFACE)) == PREFACE
    h2.receive_data(PREFACE)
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    heads, data = {}, bytearray()
    drained = answered = client_goaway = False
    while (header := receive_exact(peer, 9, first=True)) is not None:
        frame, size = Frame.parse_frame_header(memoryview(header))
        payload = receive_exact(peer, size)
        if isinstance(frame, GoAwayFrame):
            frame.parse_body(memoryview(payload))
            assert answered and not client_goaway and (frame.last_stream_id, frame.error_code) == (0, 0)
            client_goaway = True
            continue
        for event in h2.receive_data(header + payload):
            if isinstance(event, RequestReceived):
                assert not drained
                heads[event.stream_id] = dict(event.headers)[":path"]
                if event.stream_id == 3:
                    assert heads == {1: "/processed", 3: "/excluded"}
                    goaway = GoAwayFrame(0)
                    goaway.last_stream_id = 1
                    peer.sendall(goaway.serialize())
                    drained = True
            elif isinstance(event, DataReceived):
                assert drained and event.stream_id == 1
                data.extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamReset):
                raise AssertionError(f"unexpected wire reset after peer GOAWAY: {event}")
            elif isinstance(event, StreamEnded) and event.stream_id == 1:
                assert drained and data == b"after-peer-goaway"
                h2.send_headers(1, [(":status", "200")])
                h2.send_data(1, b"\x00\xff*", end_stream=True)
                answered = True
        pending = h2.data_to_send()
        if pending:
            peer.sendall(pending)
    assert drained and answered and client_goaway


def exercise(binary, name, service, expected):
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(10)
        with subprocess.Popen([binary, name, str(listener.getsockname()[1])],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                peer, _ = listener.accept()
                with peer:
                    peer.settimeout(10)
                    service(peer)
                output, error = child.communicate(timeout=10)
                assert (child.returncode, output) == (0, expected), error
            finally:
                if child.poll() is None:
                    child.kill()


def main(binary):
    exercise(binary, "drain", serve, b"PASS h2c local drain\n")
    print("PASS main local_goaway: startup cancellation leaves TCP usable; one GOAWAY, admitted DATA and sibling RST, no new stream, TCP EOF")
    exercise(binary, "peer-drain", serve_remote, b"PASS h2c peer drain\n")
    print("PASS main peer_goaway: retained bidirectional DATA at the boundary, excluded stream not replayed or reset on wire, TCP EOF")


if __name__ == "__main__":
    main(sys.argv[1])
