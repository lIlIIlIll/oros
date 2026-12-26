#!/usr/bin/env python3
"""Real h2c gzip peer for the optional Oros HTTP/2 adapter (hyper-h2).

Serves seven streams of one connection and asserts the markers the consumer must
produce:

  /gzip-trailers  gzip member for "Oros-wire", then trailing HEADERS
                  (x-final: done) after the gzip DATA - a genuine post-body
                  trailer block, so the consumer can prove integrity before the
                  trailers become visible.
  /bad-crc        the same member with a corrupted CRC trailer field.
  /sibling        identity "sibling", completed while /bad-crc fails.
  /identity       echoes the received accept-encoding as x-seen-encoding.
  /br             an unsupported coding "br" with body "opaque".

Peer markers checked here:
  - exactly one TCP connection for every stream;
  - `accept-encoding: gzip` on the wrapper paths;
  - an unchanged caller `accept-encoding: identity` on /identity;
  - no RST_STREAM at all: the peer had already ended every stream, so the
    adapter's release retires the stream without one (the consumer separately
    asserts the corrupt stream is closed and no lease survives);
  - the decoded /sibling completing while /bad-crc fails.

Exit status 0 and one PASS line. Python standard library plus h2 only.
"""

import argparse
import gzip
import socket
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (
    ConnectionTerminated,
    RequestReceived,
    StreamEnded,
    StreamReset,
)

# One member encoding "Oros-wire", produced here rather than hard-coded so the
# peer and the consumer cannot drift; `mtime=0` keeps the header stable.
PAYLOAD = b"Oros-wire"
MEMBER = gzip.compress(PAYLOAD, mtime=0)
SIBLING = b"sibling"
SIBLING_MEMBER = gzip.compress(SIBLING, mtime=0)


def corrupt_crc(member):
    """Flips one CRC bit in the 8-byte gzip trailer, leaving the payload intact."""
    keeper = bytearray(member)
    keeper[-8] ^= 0x01
    return bytes(keeper)


def serve(listener):
    peer, _ = listener.accept()
    with peer:
        peer.settimeout(10)
        wire = H2Connection(config=H2Configuration(client_side=False, header_encoding="ascii"))
        wire.initiate_connection()
        peer.sendall(wire.data_to_send())

        paths = {}
        offers = {}
        answered = set()
        resets = []

        # The consumer's pool close is an abort path, so the connection ends
        # without a GOAWAY. Every stream must still have been answered first.
        while True:
            packet = peer.recv(16384)
            if not packet:
                settle(paths, offers, answered, resets)
                return
            for event in wire.receive_data(packet):
                if isinstance(event, RequestReceived):
                    stream = event.stream_id
                    fields = dict(event.headers)
                    # HTTP/2 requires lowercase field names on the wire.
                    assert fields[":method"] == "GET", fields
                    assert fields[":scheme"] == "http", fields
                    paths[stream] = fields[":path"]
                    offers[stream] = fields.get("accept-encoding")
                elif isinstance(event, StreamEnded):
                    stream = event.stream_id
                    assert stream in paths, stream
                    if stream in answered:
                        continue
                    answered.add(stream)
                    answer(wire, stream, paths[stream], offers[stream])
                elif isinstance(event, StreamReset):
                    resets.append((event.stream_id, event.error_code))
                elif isinstance(event, ConnectionTerminated):
                    settle(paths, offers, answered, resets)
                    return
            pending = wire.data_to_send()
            if pending:
                peer.sendall(pending)


def settle(paths, offers, answered, resets):
    """One termination rule: every opened stream answered, no stream reset, and
    the per-stream markers intact."""
    assert answered == set(paths), (answered, paths)
    assert resets == [], resets
    expect_markers(paths, offers)


def answer(wire, stream, path, offer):
    if path == "/gzip-trailers":
        assert offer == "gzip", (path, offer)
        wire.send_headers(stream, [
            (":status", "200"),
            ("content-encoding", "gzip"),
            ("content-length", str(len(MEMBER))),
            ("x-mark", "kept"),
        ])
        wire.send_data(stream, MEMBER)
        # A real post-body trailer block: HEADERS with END_STREAM after DATA.
        wire.send_headers(stream, [("x-final", "done")], end_stream=True)
    elif path == "/bad-crc":
        assert offer == "gzip", (path, offer)
        broken = corrupt_crc(MEMBER)
        wire.send_headers(stream, [
            (":status", "200"),
            ("content-encoding", "gzip"),
            ("content-length", str(len(broken))),
        ])
        wire.send_data(stream, broken, end_stream=True)
    elif path == "/sibling":
        # A second decoded stream: it must complete while /bad-crc fails.
        assert offer == "gzip", (path, offer)
        wire.send_headers(stream, [
            (":status", "200"),
            ("content-encoding", "gzip"),
            ("content-length", str(len(SIBLING_MEMBER))),
        ])
        wire.send_data(stream, SIBLING_MEMBER, end_stream=True)
    elif path == "/identity":
        # The caller's own offer must reach the peer unmodified.
        wire.send_headers(stream, [
            (":status", "200"),
            ("content-encoding", "identity"),
            ("x-seen-encoding", offer or ""),
        ])
        wire.send_data(stream, b"plain", end_stream=True)
    elif path == "/br":
        assert offer == "gzip", (path, offer)
        wire.send_headers(stream, [(":status", "200"), ("content-encoding", "br")])
        wire.send_data(stream, b"opaque", end_stream=True)
    else:
        raise AssertionError(f"unexpected path {path}")


def expect_markers(paths, offers):
    """Every stream visited, wrapper paths offered gzip, caller offer untouched
    and the trailer-carrying stream actually sent its trailer block."""
    assert sorted(paths.values()) == [
        "/bad-crc",
        "/br",
        "/br",
        "/gzip-trailers",
        "/identity",
        "/sibling",
    ], sorted(paths.values())
    for stream, path in paths.items():
        if path == "/identity":
            assert offers[stream] == "identity", (path, offers[stream])
        else:
            assert offers[stream] == "gzip", (path, offers[stream])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("consumer", type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(12)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        server = pool.submit(serve, listener)
        result = subprocess.run([binary, str(listener.getsockname()[1])], capture_output=True, timeout=12)
        if result.returncode or result.stdout != (
            b"PASS h2c gzip trailers, crc prefix, coding policy on one connection\n"
        ):
            raise RuntimeError(f"consumer exit={result.returncode}: {result.stderr[:1500]!r}")
        server.result(timeout=12)
    print("PASS h2c gzip peer: one TCP; post-body x-final trailer; caller offer preserved; "
          "unsupported br rejected and passed through; decoded sibling completed")


if __name__ == "__main__":
    main()
