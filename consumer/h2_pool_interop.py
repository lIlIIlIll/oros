"""HTTP/2 pool acceptance against an independent hyper-h2 peer and real IPv4 sockets."""

import socket
import subprocess
import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import DataReceived, RequestReceived, StreamEnded, StreamReset
from h2.settings import SettingCodes, Settings


def serve(peer, authority, requests, capacity):
    h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
    h2.local_settings = Settings(client=False, initial_values={SettingCodes.MAX_CONCURRENT_STREAMS: capacity})
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    heads, ended = [], []
    data = {number: bytearray() for number in requests}
    while (received := peer.recv(8192)):
        for event in h2.receive_data(received):
            if isinstance(event, RequestReceived):
                stream = event.stream_id
                assert stream in requests and stream not in heads, (stream, heads)
                fields = dict(event.headers)
                assert (fields[":path"], fields[":authority"]) == (requests[stream][0], authority)
                heads.append(stream)
            elif isinstance(event, DataReceived):
                data[event.stream_id].extend(event.data)
                h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamEnded):
                stream = event.stream_id
                _, payload, status, answer = requests[stream]
                assert stream not in ended and payload == data[stream]
                ended.append(stream)
                h2.send_headers(stream, [(":status", str(status))])
                h2.send_data(stream, answer, end_stream=True)
            elif isinstance(event, StreamReset):
                raise AssertionError(f"released, completed stream sent a reset: {event}")
        pending = h2.data_to_send()
        if pending:
            peer.sendall(pending)
    assert heads == list(requests) and sorted(ended) == list(requests), (heads, ended)


def main(binary):
    with socket.create_server(("0.0.0.0", 0)) as listener:
        listener.settimeout(12)
        port = listener.getsockname()[1]
        with subprocess.Popen([binary, "pool", str(port)], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                first, _ = listener.accept()
                with first:
                    first.settimeout(12)
                    serve(first, f"127.0.0.1:{port}", {1: ("/one", b"\x01", 200, b"\x01"),
                                                         3: ("/two", b"\x02", 201, b"\x02")}, 2)
                second, _ = listener.accept()
                with second:
                    second.settimeout(12)
                    serve(second, f"127.0.0.2:{port}", {1: ("/replacement", b"", 202, b"\x03")}, 1)
                output, error = child.communicate(timeout=8)
                assert (child.returncode, output) == (0, b"PASS h2c pool\n"), error
            finally:
                if child.poll() is None:
                    child.kill()
        listener.setblocking(False)
        try:
            unexpected, _ = listener.accept()
        except BlockingIOError:
            pass
        else:
            unexpected.close()
            raise AssertionError("unexpected third TCP socket")
    print("PASS main bounded_pool: two bidirectional streams on one TCP connection, rejected third claim, different-origin replacement, two EOFs")


if __name__ == "__main__":
    main(sys.argv[1])
