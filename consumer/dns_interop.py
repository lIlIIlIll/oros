#!/usr/bin/env python3
"""Independent loopback UDP+TCP DNS peer; no external resolver or DNS module."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from ipaddress import ip_address
from pathlib import Path
import socket
import struct
import subprocess
from select import select

NAME = b'\x04peer\x07example\x04test\x00'
LOOP = str(ip_address(0x7f000001))


def exact(sock, n):
    data = bytearray()
    while len(data) < n:
        part = sock.recv(n - len(data))
        assert part, 'short TCP query'
        data.extend(part)
    return bytes(data)


def response(query, flags, records=0, data=b''):
    return query[:2] + struct.pack('!5H', flags, 1, records, 0, 0) + query[12:] + data


def question(query, family):
    assert struct.unpack('!4H', query[4:12]) == (1, 0, 0, 0)
    assert query[12:] == NAME + struct.pack('!HH', family, 1), query


def answer(query, family, ttl, address):
    data = ip_address(address).packed
    rr = b'\xc0\x0c' + struct.pack('!HHIH', family, 1, ttl, len(data)) + data
    return response(query, 0x8180, 1, rr)


def observe_queue(udp, tcp, mode):
    control, _ = tcp.accept()
    with control:
        control.settimeout(8)
        first, sender = udp.recvfrom(512)
        question(first, 1)
        control.sendall(b'Q')
        if mode in ('snapshot-close', 'caller-cancel'):
            assert control.recv(1) == b''
            return
        assert exact(control, 1) == b'R'
        udp.sendto(answer(first, 1, 30, '192.0.2.55'), sender)
        # The A record is retained. Uncacheable AAAA NODATA is queried on
        # each lookup, including the queued lookup and the later cache check.
        for _ in range(3):
            query, peer = udp.recvfrom(512)
            question(query, 28)
            udp.sendto(response(query, 0x8180), peer)
        assert control.recv(1) == b''


def serve(udp, tcp, mode):
    if mode == 'query-cache':
        # An explicit packet query must not prime the resolver cache. The
        # second lookup must reuse both families, with no additional packets.
        for kind, address in ((1, '192.0.2.44'), (1, '192.0.2.44'), (28, '2001:db8::44')):
            packet, sender = udp.recvfrom(512)
            question(packet, kind)
            udp.sendto(answer(packet, kind, 10, address), sender)
        return
    if mode in ('snapshot-cache', 'snapshot-close', 'caller-cancel'):
        observe_queue(udp, tcp, mode)
        return
    if mode == 'types':
        # Every modeled QTYPE, including the unmodeled 65280, must reach the
        # peer as itself; the reply echoes the question and carries no answer.
        expected = (1, 28, 5, 33, 16, 15, 12, 6, 65280)
        names = b'\x07example\x04test\x00'
        for kind in expected:
            query, sender = udp.recvfrom(512)
            assert struct.unpack('!4H', query[4:12]) == (1, 0, 0, 0), query[4:12]
            assert query[12:] == b'\x08_service\x04_tcp' + names + struct.pack('!HH', kind, 1), query[12:]
            udp.sendto(response(query, 0x8180), sender)
        return
    if mode == 'alias':
        def host(label):
            return b'\x01' + label + b'\x07example\x04test\x00'
        def rr(owner, kind, data):
            return owner + struct.pack('!HHIH', kind, 1, 30, len(data)) + data
        def take(label, kind):
            query, sender = udp.recvfrom(512)
            assert query[12:] == host(label) + struct.pack('!HH', kind, 1)
            return query, sender
        query, sender = take(b'a', 1)
        answers = (rr(b'\xc0\x0c', 5, host(b'b')) + rr(host(b'b'), 5, host(b'c')) +
                   rr(host(b'c'), 1, ip_address('192.0.2.42').packed))
        udp.sendto(response(query, 0x8180, 3, answers), sender)
        query, sender = take(b'a', 28)
        udp.sendto(response(query, 0x8180), sender)
        query, sender = take(b'b', 1)
        udp.sendto(response(query, 0x8183), sender)
        query, sender = take(b'a', 1)
        udp.sendto(answer(query, 1, 20, '192.0.2.43'), sender)
        query, sender = take(b'a', 28)
        udp.sendto(response(query, 0x8180), sender)
        return
    first, sender = udp.recvfrom(512)
    question(first, 1)
    if mode == 'refused':
        udp.sendto(response(first, 0x8182), sender)
        return
    if mode == 'silent-pass':
        answer_alternate(udp, mode)
        return
    if mode == 'silent-server' or mode.startswith('deadline-'):
        return
    # A valid-looking answer from a different source port, and a TC with the
    # wrong id from the right source, must both be ignored before the real TC.
    with socket.socket(type=socket.SOCK_DGRAM) as other:
        other.sendto(answer(first, 1, 60, '192.0.2.99'), sender)
    wrong = bytearray(first); wrong[1] ^= 1
    if mode == 'noise':
        for _ in range(16):
            udp.sendto(response(wrong, 0x8180) + bytes(512), sender)
        return
    if mode == 'malformed':
        # Matching question and identity, declaring one answer it never sends,
        # sent exactly once: the complete parser refuses it inside the message
        # bound after a positive match, which must end this attempt with that
        # exact exception rather than be replaced by a later timeout.
        udp.sendto(response(first, 0x8180, records=1), sender)
        return
    if mode == 'oversized':
        # A matching datagram larger than the configured message bound is a
        # different classification: no parser ever ran on the discarded bytes.
        for _ in range(16):
            udp.sendto(response(first, 0x8180) + bytes(512), sender)
        return
    if mode == 'wrong-tc':
        udp.sendto(response(wrong, 0x8380), sender)
        udp.sendto(answer(first, 1, 30, '192.0.2.42'), sender)
        return
    udp.sendto(response(wrong, 0x8380), sender)
    udp.sendto(response(first, 0x8380), sender)
    stream, _ = tcp.accept()
    with stream:
        stream.settimeout(5)
        assert exact(stream, int.from_bytes(exact(stream, 2), 'big')) == first
        wire = answer(first, 1, 30, '192.0.2.42')
        if mode == 'tcp-stage-failover':
            stream.sendall(b'\x00')
            assert stream.recv(1) == b'', 'client kept the first nameserver after its stage timeout'
            return
        if mode == 'tcp-body-total':
            stream.sendall(struct.pack('!H', len(wire)) + wire[:3])
            assert stream.recv(1) == b'', 'client kept a partial TCP frame after the caller deadline'
            return
        if mode == 'repeat-tc': wire = response(first, 0x8380)
        elif mode == 'wrong-id': wire = answer(wrong, 1, 30, '192.0.2.42')
        # Send only the invalid length. The client must reject it before
        # reading a payload, while this side still holds its write end open.
        frame = b'\x00\x0b' if mode == 'short-length' else struct.pack('!H', len(wire)) + wire
        for part in (frame[:1], frame[1:7], frame[7:]): stream.sendall(part)
        assert stream.recv(1) == b'', 'client did not close its TCP fallback'
    if mode == 'dual':
        second, sender = udp.recvfrom(512)
        question(second, 28)
        udp.sendto(answer(second, 28, 10, '2001:db8::42'), sender)


def answer_alternate(listener, mode):
    query, sender = listener.recvfrom(512)
    question(query, 1)
    reply = response(query, 0x8185) if mode == 'refused' else answer(query, 1, 30, '192.0.2.44')
    listener.sendto(reply, sender)


def main():
    if not __debug__:
        raise SystemExit('DNS peer checks require assertions')
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument('consumer', type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    modes = ('dual', 'alias', 'types', 'wrong-tc', 'noise', 'malformed', 'oversized', 'repeat-tc', 'wrong-id',
             'short-length', 'deadline-stage', 'deadline-total', 'tcp-body-total', 'tcp-stage-failover',
             'silent-server', 'silent-pass', 'refused', 'snapshot-cache', 'snapshot-close',
             'caller-cancel', 'query-cache')
    for mode in modes:
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp, \
                socket.socket(type=socket.SOCK_DGRAM) as alternate, ThreadPoolExecutor(2) as pool:
            tcp.settimeout(8); udp.settimeout(8); alternate.settimeout(8)
            tcp.bind((LOOP, 0)); tcp.listen(1); udp.bind(tcp.getsockname())
            server = pool.submit(serve, udp, tcp, mode)
            args = [binary, str(tcp.getsockname()[1]), mode]
            fallback = None
            if mode in ('tcp-stage-failover', 'silent-server', 'refused'):
                alternate.bind((LOOP, 0))
                args.append(str(alternate.getsockname()[1]))
                fallback = pool.submit(answer_alternate, alternate, mode)
            result = subprocess.run(args, capture_output=True, timeout=10)
            if result.returncode or result.stdout != f'PASS DNS {mode}\n'.encode():
                raise RuntimeError(f'{mode}: client exit={result.returncode}, {result.stderr[:450]!r}')
            server.result(timeout=8)
            if fallback is not None:
                fallback.result(timeout=8)
                assert not select([alternate], [], [], 0)[0], 'alternate nameserver got a second attempt'
            tcp.setblocking(False)
            try: extra_stream, _ = tcp.accept()
            except BlockingIOError: pass
            else:
                extra_stream.close()
                raise AssertionError('unrelated UDP payload opened an unexpected TCP stream')
            udp.setblocking(False)
            try: extra = udp.recv(512)
            except BlockingIOError: pass
            else: raise AssertionError(f'unexpected repeat query: {extra!r}')
        print(f'PASS DNS UDP/TCP {mode}', flush=True)


if __name__ == '__main__':
    main()
