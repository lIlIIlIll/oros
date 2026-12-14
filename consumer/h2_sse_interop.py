#!/usr/bin/env python3
"""Real h2c SSE peer for the Oros HTTP/2 reader (hyper-h2).

Serves one TCP connection and asserts the markers the consumer must produce:

  /events   status 200, `content-type: text/event-stream`, then an advancing
            `id: <n>` / `data: x` sequence. The peer never ends this stream: the
            consumer has to bound the read and close its own session.
  /sibling  a short `content-length: 2` body "ok", sent only after /events has
            already delivered events, so the sibling provably completes while the
            event stream is still open on the same TCP connection.

Peer markers checked at the end:
  - exactly one TCP connection carries every stream;
  - the first /events request carries no `last-event-id`; the second carries the
    cursor the consumer reported from the first session;
  - each SSE request carries exactly one `accept: text/event-stream`;
  - /sibling completed while /events was still open (its body is only released
    after the event stream published events, and /events never ends);
  - the consumer's own close of an event stream appears as
    RST_STREAM(CANCEL), and the completed sibling is never reset.

Exit status 0 and one PASS line. Python standard library plus h2 only.
"""

import argparse
import socket
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (
    ConnectionTerminated,
    RequestReceived,
    StreamReset,
)


class Peer:
    """One TCP connection, scripted by stream."""

    def __init__(self, peer):
        self.peer = peer
        self.wire = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
        self.paths = {}
        self.accepts = {}
        self.cursors = {}
        self.event_streams = []
        self.sequence = 0
        self.sibling_sent = False
        self.resets = []
        self.sibling_completed_while_open = False
        self.terminated = None

    # ---- framing ----

    def start(self):
        self.wire.initiate_connection()
        self.flush()

    def flush(self):
        pending = self.wire.data_to_send()
        if pending:
            self.peer.sendall(pending)

    def feed(self, packet):
        for event in self.wire.receive_data(packet):
            if isinstance(event, RequestReceived):
                self.on_request(event)
            elif isinstance(event, StreamReset):
                self.resets.append((event.stream_id, int(event.error_code)))
            elif isinstance(event, ConnectionTerminated):
                self.terminated = (event.error_code, event.last_stream_id)
        self.flush()

    # ---- script ----

    def on_request(self, event):
        stream = event.stream_id
        path = dict(event.headers)[":path"]
        self.paths[stream] = path
        self.accepts[stream] = [value for name, value in event.headers if name == "accept"]
        self.cursors[stream] = [value for name, value in event.headers if name == "last-event-id"]
        if path == "/sibling":
            if not self.event_streams:
                raise AssertionError("sibling requested before any event stream")
            self.wire.send_headers(stream, [(":status", "200"), ("content-length", "2")])
            self.wire.send_data(stream, b"ok", end_stream=True)
            self.sibling_sent = True
            self.sibling_completed_while_open = self.open_stream() is not None
        elif path == "/no-content":
            self.wire.send_headers(stream, [(":status", "204")], end_stream=True)
        elif path == "/after-204":
            self.wire.send_headers(stream, [(":status", "200"), ("content-length", "2")])
            self.wire.send_data(stream, b"ok", end_stream=True)
        elif path == "/events":
            self.wire.send_headers(stream, [
                (":status", "200"),
                ("content-type", "text/event-stream"),
                ("cache-control", "no-cache"),
            ])
            self.event_streams.append(stream)
            self.advance(stream)
        else:
            raise AssertionError(f"unexpected path {path}")

    def open_stream(self):
        """The newest event stream not yet reset by the consumer."""
        reset = {stream for stream, _ in self.resets}
        live = [stream for stream in self.event_streams if stream not in reset]
        return live[-1] if live else None

    def advance(self, stream):
        """Send a bounded body prefix without ending the logical stream."""
        for _ in range(32):
            self.sequence += 1
            self.wire.send_data(stream, f"id: {self.sequence}\ndata: x\n\n".encode())

    # ---- assertions ----

    def verify(self):
        assert len(self.event_streams) == 2, self.event_streams
        assert list(self.paths.values()) == ["/events", "/sibling", "/events", "/no-content", "/after-204"], self.paths
        for stream, path in self.paths.items():
            expected = ["text/event-stream"] if path in {"/events", "/no-content"} else []
            assert self.accepts[stream] == expected, (stream, self.accepts[stream])
        first, second = self.event_streams
        assert self.cursors[first] == [], self.cursors[first]
        assert len(self.cursors[second]) == 1 and self.cursors[second][0].isdigit(), self.cursors[second]
        resumed = int(self.cursors[second][0])
        assert resumed == 12, (resumed, self.sequence)
        assert self.sibling_sent and self.sibling_completed_while_open
        # Both event streams were bounded by the consumer, so both were reset;
        # the completed sibling never was.
        assert sorted(stream for stream, _ in self.resets) == sorted(self.event_streams), self.resets
        assert all(code == 8 for _, code in self.resets), self.resets
        assert not any(self.paths.get(stream) == "/sibling" for stream, _ in self.resets)


def serve(listener, observed):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(20)
        state = Peer(peer)
        state.start()
        while True:
            packet = peer.recv(16384)
            if not packet:
                break
            state.feed(packet)
        observed.append(state)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("consumer", type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    observed = []
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(25)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        server = pool.submit(serve, listener, observed)
        result = subprocess.run([binary, str(listener.getsockname()[1])],
                                capture_output=True, timeout=25)
        if result.returncode or result.stdout != (
            b"PASS h2c sse bounded stream, sibling on one connection, resumed cursor\n"
        ):
            raise RuntimeError(f"consumer exit={result.returncode}: {result.stderr[:2000]!r}")
        server.result(timeout=25)
    state = observed[0]
    state.verify()
    print("PASS h2c sse peer: one TCP; sibling completed while the event stream stayed open; "
          "cursor resumed; 204 retired before same-socket reuse; RST_STREAM only on cancelled event streams")


if __name__ == "__main__":
    main()
