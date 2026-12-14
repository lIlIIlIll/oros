"""An independent peer observes an opt-in H2 health probe on a live socket."""

import sys

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, PingReceived, RequestReceived, StreamEnded

from h2_drain_interop import exercise


def serve(peer):
    h2 = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
    h2.initiate_connection()
    peer.sendall(h2.data_to_send())
    pings, requests, goaways = [], [], []
    while (wire := peer.recv(8192)):
        for event in h2.receive_data(wire):
            if isinstance(event, PingReceived):
                assert not requests and not pings
                pings.append(event.ping_data)
            elif isinstance(event, RequestReceived):
                assert pings and not requests
                requests.append((event.stream_id, dict(event.headers)[":path"]))
            elif isinstance(event, StreamEnded):
                assert event.stream_id == 1
                h2.send_headers(1, [(':status', '200')])
                h2.send_data(1, b"1", end_stream=True)
            elif isinstance(event, ConnectionTerminated):
                goaways.append((event.last_stream_id, event.error_code))
        output = h2.data_to_send()
        if output:
            peer.sendall(output)
    assert pings == [b"\x00" * 7 + b"\x01"] and requests == [(1, "/after-ping")] and goaways == [(0, 0)]


def main(binary):
    exercise(binary, "health", serve, b"PASS h2c health\n")
    print("PASS main health_ping: single PING and matching ACK before a successful exchange, one GOAWAY and TCP EOF")


if __name__ == "__main__":
    main(sys.argv[1])
