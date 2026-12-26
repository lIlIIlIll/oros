"""Independent RFC 6455 peer for the Oros server-only WebSocket lane.

The Oros binary is started as `ws-serve`; it prints `READY <port>` and serves
three connections on that listener. This script is the client: it writes the
upgrade request and every frame itself, so nothing here is Oros agreeing with
Oros.

Cases, in connection order:
  1. valid offer -- `101` with the RFC 6455 accept digest, `chat` selected, no
     extension response field, and server-to-client frames unmasked; a masked
     text frame and a masked binary frame are echoed byte for byte, then a
     masked Close 1000 is answered and the server closes TCP (EOF).
  2. `Sec-WebSocket-Version: 8` -- `426` carrying `Sec-WebSocket-Version: 13`,
     `Upgrade: websocket` and a `Connection` field naming `upgrade`.
  3. `Sec-WebSocket-Protocol: "chat"` -- `400` with no accept digest.

The `Upgrade` token and the `Connection` option are spelled in mixed case on
the wire, so a case-sensitive comparison would fail these cases.
"""
import base64
import hashlib
import socket
import selectors
import struct
import subprocess
import time
import sys

GUID = b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
KEY = 'dGhlIHNhbXBsZSBub25jZQ=='
ACCEPT = base64.b64encode(hashlib.sha1(KEY.encode() + GUID).digest()).decode()


def read_head(conn, buffered=b''):
    while b'\r\n\r\n' not in buffered:
        chunk = conn.recv(4096)
        if not chunk:
            raise AssertionError(f'connection ended before a response head: {buffered!r}')
        buffered += chunk
    head, rest = buffered.split(b'\r\n\r\n', 1)
    status = head.split(b'\r\n', 1)[0].decode('latin-1')
    fields = {}
    for line in head.split(b'\r\n')[1:]:
        name, _, value = line.partition(b':')
        fields.setdefault(name.strip().lower().decode('latin-1'),
                          []).append(value.strip().decode('latin-1'))
    return status, fields, rest


def read_exact(conn, buffered, count):
    while len(buffered) < count:
        chunk = conn.recv(count - len(buffered))
        if not chunk:
            raise AssertionError('server closed before the frame was complete')
        buffered += chunk
    return buffered[:count], buffered[count:]


def read_server_frame(conn, buffered, opcode, payload):
    header, buffered = read_exact(conn, buffered, 2)
    first, second = header
    assert first == 0x80 | opcode, f'opcode/fin mismatch: {first:#x}'
    assert second & 0x80 == 0, 'a server frame must not be masked'
    length = second & 0x7F
    if length == 126:
        raw, buffered = read_exact(conn, buffered, 2)
        length = struct.unpack('!H', raw)[0]
    elif length == 127:
        raw, buffered = read_exact(conn, buffered, 8)
        length = struct.unpack('!Q', raw)[0]
    body, buffered = read_exact(conn, buffered, length)
    assert body == payload, f'echo payload differs: {body!r} != {payload!r}'
    return buffered


def masked_frame(opcode, payload, mask=b'\x01\x02\x03\x04'):
    assert len(payload) < 126
    body = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return bytes((0x80 | opcode, 0x80 | len(payload))) + mask + body


def connect(port, extra=b'', version=b'13'):
    # The listener is already reported ready, but a busy host can still refuse
    # the very first SYN; retry briefly instead of turning that into a result.
    last = None
    for _ in range(40):
        try:
            conn = socket.create_connection(('127.0.0.1', port), timeout=9)
            break
        except OSError as error:
            last = error
            time.sleep(0.05)
    else:
        raise AssertionError(f'could not reach the server listener: {last}')
    conn.settimeout(8)
    # `%d` must be formatted before the bytes concatenation: the Host port is
    # part of the authority grammar and a literal `%d` is a malformed Host.
    request = b'GET /chat HTTP/1.1\r\n'
    request += ('Host: 127.0.0.1:%d\r\n' % port).encode('ascii')
    request += (b'Upgrade: WebSocket\r\nConnection: keep-alive, UpGrAdE\r\n'
                b'Sec-WebSocket-Key: ' + KEY.encode() + b'\r\n'
                b'Sec-WebSocket-Version: ' + version + b'\r\n')
    request += extra + b'\r\n'
    conn.sendall(request)
    return conn


def connection_tokens(fields):
    tokens = []
    for value in fields.get('connection', []):
        tokens.extend(token.strip().lower() for token in value.split(','))
    return tokens


def upgrade_tokens(fields):
    tokens = []
    for value in fields.get('upgrade', []):
        tokens.extend(token.strip().lower() for token in value.split(','))
    return tokens


def switched_case(port):
    conn = connect(port, b'Sec-WebSocket-Protocol: chat, superchat\r\n'
                        b'Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n')
    try:
        status, fields, buffered = read_head(conn)
        assert status == 'HTTP/1.1 101 Switching Protocols', status
        assert fields.get('sec-websocket-accept') == [ACCEPT], fields
        assert fields.get('sec-websocket-protocol') == ['chat'], fields
        assert 'sec-websocket-extensions' not in fields, fields
        assert upgrade_tokens(fields) == ['websocket'], fields
        assert 'upgrade' in connection_tokens(fields), fields

        conn.sendall(masked_frame(0x1, b'hello'))
        buffered = read_server_frame(conn, buffered, 0x1, b'hello')
        conn.sendall(masked_frame(0x2, bytes([0, 255, 13, 10])))
        buffered = read_server_frame(conn, buffered, 0x2, bytes([0, 255, 13, 10]))
        conn.sendall(masked_frame(0x8, struct.pack('!H', 1000)))
        buffered = read_server_frame(conn, buffered, 0x8, struct.pack('!H', 1000))
        assert conn.recv(1) == b'', 'server did not close TCP after the close handshake'
    finally:
        conn.close()
    print('PASS serve switch=101 accept=rfc-digest subprotocol=chat extensions=absent '
          'frames=text,binary masking=peer-to-server unmasked=server close=1000 eof=true',
          flush=True)


def version_case(port):
    conn = connect(port, version=b'8')
    try:
        status, fields, _ = read_head(conn)
        assert status.startswith('HTTP/1.1 426 '), status
        assert fields.get('sec-websocket-version') == ['13'], fields
        assert upgrade_tokens(fields) == ['websocket'], fields
        assert 'upgrade' in connection_tokens(fields), fields
        assert 'sec-websocket-accept' not in fields, fields
    finally:
        conn.close()
    print('PASS serve version-refusal=426 upgrade=advertised connection=advertised accept=absent',
          flush=True)


def malformed_case(port):
    conn = connect(port, b'Sec-WebSocket-Protocol: "chat"\r\n')
    try:
        status, fields, _ = read_head(conn)
        assert status.startswith('HTTP/1.1 400 '), status
        assert 'sec-websocket-accept' not in fields, fields
    finally:
        conn.close()
    print('PASS serve malformed-subprotocol=400 accept=absent', flush=True)


def run_cases(port):
    switched_case(port)
    version_case(port)
    malformed_case(port)


def main(binary_or_port):
    """Start `ws-serve` and drive it, or attach to an already started instance.

    A numeric argument is a listening port: the caller started the server on
    its own harness (useful where a supervising process owns its streams).
    """
    if binary_or_port.isdigit():
        run_cases(int(binary_or_port))
        return
    with subprocess.Popen([binary_or_port, 'ws-serve'],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as server:
        try:
            # Deadline-bounded readiness like the other HTTP peers: a silent or
            # hung child is a failure, not a wait forever.
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                assert selector.select(10), 'Oros listener did not become ready'
            ready = server.stdout.readline()
            assert ready.startswith(b'READY '), (ready, server.stderr.read1(2000))
            port = int(ready.split()[1])
            run_cases(port)
            out, err = server.communicate(timeout=25)
            assert server.returncode == 0, (server.returncode, out, err[-2000:])
            assert b'PASS ws-serve' in out, out
            for line in out.decode('utf-8', 'replace').splitlines():
                if line.startswith('[ws]'):
                    print(line, flush=True)
        finally:
            if server.poll() is None:
                server.kill()


if __name__ == '__main__':
    main(sys.argv[1])
