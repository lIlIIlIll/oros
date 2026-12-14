#!/usr/bin/env python3
"""Independent peer for removing and restoring the client identity of an H2 pool."""
import argparse
from pathlib import Path
import select
import socket
import ssl
import subprocess

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import RequestReceived, StreamEnded

from h2_client_publication_interop import frames
from tls_native_interop import HOST, LOOP, material

PREFIX = bytes((index * 17 + 7) % 251 for index in range(4096))
BODY = b'none'


def client_leaf(work):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, stdin=subprocess.DEVNULL, capture_output=True, check=True)

    (work / 'client.ext').write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature\n'
                                     'extendedKeyUsage=clientAuth\n')
    openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
            '-keyout', 'client.key', '-out', 'client.csr', '-subj', '/CN=qualification-client')
    openssl('x509', '-req', '-in', 'client.csr', '-CA', 'root.pem', '-CAkey', 'root.key',
            '-set_serial', '3', '-days', '1', '-extfile', 'client.ext', '-outform', 'DER', '-out', 'client.der')
    openssl('pkcs8', '-topk8', '-nocrypt', '-in', 'client.key', '-outform', 'DER', '-out', 'client.pk8')


def emit(line):
    print(line, flush=True)


def terminal(tls, label):
    try:
        for kind, stream, _ in frames(tls):
            assert kind != 1 or stream in (1, 3), 'unexpected new request on a retired connection'
    except (ConnectionResetError, ssl.SSLEOFError):
        emit(f'{label} terminal=abrupt')
        return
    raise AssertionError(f'{label} ended with close_notify instead of revocation')


def respond(tls, authority, expected):
    wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    wire.initiate_connection()
    tls.sendall(wire.data_to_send())
    received = {}
    ended = set()
    while ended != set(expected):
        packet = tls.recv(32768)
        assert packet, 'EOF before the expected authenticated request'
        for event in wire.receive_data(packet):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert event.stream_id not in received and event.stream_id in expected
                assert (fields[':method'], fields[':scheme'], fields[':authority'], fields[':path']) == (
                    'GET', 'https', authority, expected[event.stream_id])
                received[event.stream_id] = fields[':path']
            elif isinstance(event, StreamEnded):
                stream = event.stream_id
                assert stream in received and stream not in ended
                ended.add(stream)
                if received[stream] == '/hold':
                    wire.send_headers(stream, [(':status', '200'), ('content-length', '8192')])
                    wire.send_data(stream, PREFIX)
                else:
                    wire.send_headers(stream, [(':status', '200'), ('content-length', '4')])
                    wire.send_data(stream, BODY, end_stream=True)
        tls.sendall(wire.data_to_send())


def accept(listener, context):
    with listener.accept()[0] as raw:
        raw.settimeout(8)
        return context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)


def established(tls, leaf):
    assert tls.version() == 'TLSv1.3' and tls.selected_alpn_protocol() == 'h2'
    assert tls.getpeercert(binary_form=True) == leaf and tls.session_reused is False


def serve(work):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    context.load_verify_locations(cafile=work / 'root.pem')
    context.verify_mode = ssl.CERT_REQUIRED
    context.set_alpn_protocols(['h2'])
    leaf = (work / 'client.der').read_bytes()
    (work / 'hosts').write_text(f'{LOOP} {HOST}\n')
    with socket.create_server((LOOP, 0)) as listener:
        listener.settimeout(10)
        port = listener.getsockname()[1]
        authority = f'{HOST}:{port}'
        emit(f'PORT {port}')
        with accept(listener, context) as old:
            established(old, leaf)
            respond(old, authority, {1: '/hold', 3: '/echo'})
            emit('OLD authenticated leaf=exact resumed=false streams=1,3 prefix=4096')
            terminal(old, 'OLD')
        try:
            with accept(listener, context):
                raise AssertionError('anonymous generation authenticated')
        except ssl.SSLError as error:
            assert error.reason == 'PEER_DID_NOT_RETURN_A_CERTIFICATE', error.reason
            emit('ANONYMOUS missing-client-certificate authenticated=false http=0')
        with accept(listener, context) as final:
            established(final, leaf)
            respond(final, authority, {1: '/echo'})
            emit('RESTORED authenticated leaf=exact resumed=false bytes=4')
            terminal(final, 'RESTORED')
        assert not select.select([listener], [], [], 0)[0], 'unexpected extra TCP connection'
        emit('PEER PASS h2-mtls accepts=3')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path)
    work = parser.parse_args().work
    material(work, include_ip=False)
    client_leaf(work)
    serve(work)


if __name__ == '__main__':
    main()
