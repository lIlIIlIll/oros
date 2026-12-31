"""Independent HTTP/1.1 peer for pull-owned one-shot and explicit GET SSE."""
from http.client import parse_headers
import selectors
import socket
import struct
import subprocess
import sys


def expect_request(peer, post):
    with peer.makefile('rb') as stream:
        method = b'POST /events' if post else b'GET /after'
        assert stream.readline(512) == method + b' HTTP/1.1\r\n'
        headers = parse_headers(stream)
        if post:
            assert headers.get_all('accept') == ['text/event-stream']
            assert [(k, v) for k, v in headers.raw_items() if k.lower() == 'last-event-id'] == [('lAsT-EvEnT-Id', 'caller-7')]
            assert headers['Content-Length'] == '3' and stream.read(3) == b'\0\xffZ'
        else:
            assert headers['Accept'] is None and headers['Last-Event-ID'] is None


def verify_sse(binary):
    finish = b'HTTP/1.1 204 No Content\r\n\r\n'
    valid = b'Content-Type: \tText/Event-Stream; charset=UTF-8; ext="a, b; c\\\"d"\r\n'
    fixture = b'\xef\xbb\xbfevent: sample\r\nid: one\r\ndata: wide \xe2\x82\xac\r\n\r\nid: keep\nretry: 13\ndata: partial\n'
    cases = [('consume', b'200 OK', valid),
             ('consume', b'200 OK', b'Content-Type: text/event-stream;\r\n'),
             ('consume', b'200 OK', b'Content-Type: text/event-stream;;foo=bar\r\n'),
             ('empty', b'204 No Content', b''),
             ('early', b'200 OK', valid), ('invalid', b'200 OK', b''),
             ('invalid', b'200 OK', valid * 2),
             ('invalid', b'200 OK', b'Content-Type: text/event-stream; broken\r\n'),
             ('invalid', b'200 OK', b'Content-Type: text/event-stream; quoted="open\r\n'),
             ('invalid', b'200 OK', b'Content-Type: text/event-stream, text/html\r\n'),
             ('invalid', b'200 OK', b'Content-Type: text/event-streaming\r\n'),
             ('invalid', b'302 Found', valid + b'Location: /forbidden\r\n'),
             ('invalid', b'307 Temporary Redirect', valid + b'Location: /forbidden\r\n'),
             ('invalid', b'201 Created', valid), ('truncated', b'200 OK', valid),
             ('unstarted', b'', b'')]
    for mode, status, headers in cases:
        with socket.socket() as server:
            server.bind(('127.0.0.1', 0)); server.listen(2); server.settimeout(8)
            url = f'http://127.0.0.1:{server.getsockname()[1]}'
            with subprocess.Popen([binary, '--sse-interop', url, mode], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
                try:
                    initial, _ = server.accept()
                    with initial:
                        initial.settimeout(7)
                        if mode == 'unstarted':
                            expect_request(initial, False); initial.sendall(finish)
                        else:
                            expect_request(initial, True)
                            head = b'HTTP/1.1 ' + status + b'\r\n' + headers
                            if mode in ('consume', 'empty'):
                                if mode == 'consume': head += f'Content-Length: {len(fixture)}\r\n'.encode()
                                initial.sendall(head + b'\r\n' + (fixture if mode == 'consume' else b''))
                                expect_request(initial, False); initial.sendall(finish)
                            elif mode == 'truncated':
                                initial.sendall(head + b'Transfer-Encoding: chunked\r\n\r\n10\r\ndata: bad')
                                initial.shutdown(socket.SHUT_WR)
                                assert initial.recv(1) == b''
                                follow, _ = server.accept()
                                with follow:
                                    follow.settimeout(7); expect_request(follow, False); follow.sendall(finish)
                            else:
                                # No remaining body bytes are sent. EOF here proves neither drain nor replay.
                                initial.sendall(head + b'Content-Length: 4096\r\n\r\n'
                                                + (b'data: first\r\n\r\n' if mode == 'early' else b''))
                                assert initial.recv(1) == b''
                                follow, _ = server.accept()
                                with follow:
                                    follow.settimeout(7); expect_request(follow, False); follow.sendall(finish)
                    out, err = client.communicate(timeout=9)
                    assert (client.returncode, out) == (0, f'PASS sse {mode}\n'.encode()), (mode, err[-1200:])
                    server.setblocking(False)
                    try: extra, _ = server.accept()
                    except BlockingIOError: pass
                    else:
                        with extra: raise AssertionError('unexpected connection after one-shot SSE')
                finally:
                    if client.poll() is None: client.kill()
    print('PASS verify_sse oneShot: sixteen peer cases, thirty-one HTTP requests; exact POST, mixed-case cursor '
          'and one Accept; EOF/204 reuse, zero retry/redirect, typed truncation, invalid heads and early retirement',
          flush=True)


def read_event_source(peer, target):
    # Leave any pipelined GET visible to the terminal recv check.
    with peer.makefile('rb', buffering=0) as stream:
        assert stream.readline(512) == f'GET {target} HTTP/1.1\r\n'.encode()
        fields = parse_headers(stream)
        assert fields.get_all('accept') == ['text/event-stream']
        assert fields['Content-Length'] is None and fields['Transfer-Encoding'] is None
        ids = [(k, v) for k, v in fields.raw_items() if k.lower() == 'last-event-id']
        if not ids:
            return None
        assert len(ids) == 1 and ids[0][0] == 'Last-Event-ID' and ids[0][1]
        return ids[0][1]


def expect_event_source(peer, cursor, target='/events'):
    actual = read_event_source(peer, target)
    assert actual == cursor, (actual, cursor)


def fixed_sse(payload):
    return (b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n'
            + f'Content-Length: {len(payload)}\r\n\r\n'.encode() + payload)


def replay_events(peer, events):
    cursor = read_event_source(peer, '/events')
    start = {None: 0, '1': 1, '2': 2}[cursor]
    peer.sendall(fixed_sse(b''.join(events[start:])))
    assert cursor == '1', cursor


def serve_cursor_case(server, peer, mode):
    if mode.startswith('header-'):
        # Legal SSE ID, too long once framed as a header under the 96-byte line limit.
        wide = b'x' * 96
        if mode == 'header-reject':
            peer.sendall(fixed_sse(b'id: ' + wide + b'\ndata: A\n\nid:\n'))
            return 0
        peer.sendall(fixed_sse(b'id: one\ndata: A\n\nid: ' + wide + b'\n'))
        expect_event_source(peer, 'one')
        peer.sendall(fixed_sse(b'data: B\n\n'))
        return 1

    events = (b'id: 1\ndata: A\n\n', b'id: 2\ndata: B\n\n')
    payload = b''.join(events)
    if mode == 'replay-eof':
        peer.sendall(fixed_sse(payload[:-1]))
        replay_events(peer, events)
    else:
        peer.sendall(fixed_sse(payload)[:-1])
        peer.shutdown(socket.SHUT_WR)
        assert peer.recv(1) == b'', 'truncated response still owns connection'
        second, _ = server.accept()
        with second:
            second.settimeout(6)
            replay_events(second, events)
            assert second.recv(1) == b'', 'unexpected request after replay'
    return 1


def serve_transport_retry(server, peer, client, mode):
    framing = b'Connection: close\r\n' if mode == 'close' else b'Content-Length: 999\r\n'
    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n' + framing + b'\r\nid: wire-7\ndata: first\n\n')
    with selectors.DefaultSelector() as ready:
        ready.register(client.stdout, selectors.EVENT_READ)
        assert ready.select(5) and client.stdout.readline() == b'FIRST\n'
    if mode == 'reset':
        peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
        peer.close()
    else:
        peer.shutdown(socket.SHUT_WR)
        assert peer.recv(1) == b'', 'failed response still owns connection'
    second, _ = server.accept()
    with second:
        second.settimeout(6)
        expect_event_source(second, 'wire-7')
        second.sendall(fixed_sse(b'data: next\n\n'))
        assert second.recv(1) == b''


def verify_event_source(binary):
    empty = b'HTTP/1.1 204 No Content\r\n\r\n'
    head = b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n'
    for mode in ('reuse', 'fixed', 'close', 'reset', 'default', '204', 'limit', 'head', 'chunk', 'clte', '204-cl', '103-cl',
                 'refused', 'replay-eof', 'replay-truncated', 'header-reject', 'header-resume'):
        with socket.socket() as server:
            server.bind(('127.0.0.1', 0)); server.settimeout(7)
            if mode != 'refused':
                server.listen(4)
            url = f'http://127.0.0.1:{server.getsockname()[1]}'
            cmd = [binary, '--sse-interop', url, f'get-{mode}']
            submitted = 0
            stdin = subprocess.PIPE if mode == 'refused' else subprocess.DEVNULL
            with subprocess.Popen(cmd, stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
                try:
                    if mode == 'refused':
                        with selectors.DefaultSelector() as ready:
                            ready.register(client.stdout, selectors.EVENT_READ)
                            assert ready.select(5) and client.stdout.readline() == b'REFUSED\n'
                        server.listen(4)
                        client.stdin.write(b'1'); client.stdin.close(); client.stdin = None
                    peer, _ = server.accept()
                    with peer:
                        peer.settimeout(6)
                        expect_event_source(peer, None)
                        submitted += 1
                        if mode == 'reuse':
                            peer.sendall(fixed_sse(b'id: one\ndata: first\n\nid: wire-next\nretry:0\ndata: unfinished'))
                            expect_event_source(peer, 'one')
                            submitted += 1
                            event = b'\xef\xbb\xbfid:\r\ndata: next\r\n\r\n'
                            peer.sendall(head + b'Transfer-Encoding: chunked\r\n\r\n'
                                         + f'{len(event):X}\r\n'.encode() + event + b'\r\n0\r\n\r\n')
                            expect_event_source(peer, None)
                            submitted += 1
                            peer.sendall(empty)
                        elif mode.startswith(('replay-', 'header-')):
                            submitted += serve_cursor_case(server, peer, mode)
                        elif mode == 'limit':
                            for _ in range(2):
                                peer.sendall(fixed_sse(b''))
                                expect_event_source(peer, None)
                                submitted += 1
                            peer.sendall(fixed_sse(b''))
                        elif mode in ('fixed', 'close', 'reset'):
                            serve_transport_retry(server, peer, client, mode)
                            submitted += 1
                        elif mode in ('204', 'refused'):
                            peer.sendall(empty)
                        elif mode == 'default':
                            peer.sendall(fixed_sse(b''))
                        else:
                            status = b'204 No Content' if mode == '204-cl' else b'103 Early Hints'
                            wire = {
                                'head': b'HTTP/1.1 200 OK\r\nBad Field\r',
                                'chunk': head + b'Transfer-Encoding: chunked\r\n\r\nZ\r',
                                'clte': head + b'Content-Length: 1\r\nTransfer-Encoding: chunked\r\n',
                            }.get(mode, b'HTTP/1.1 ' + status + b'\r\nContent-Length: 0\r\n')
                            peer.sendall(wire)
                            peer.shutdown(socket.SHUT_WR)
                        if mode not in ('fixed', 'close', 'reset'):
                            assert peer.recv(1) == b'', 'unexpected request after terminal SSE outcome'
                    stdout, stderr = client.communicate(timeout=8)
                    assert (client.returncode, stdout) == (0, f'PASS sse get-{mode}\n'.encode()), (mode, stderr[-1200:])
                    server.setblocking(False)
                    try: extra, _ = server.accept()
                    except BlockingIOError: pass
                    else:
                        with extra: raise AssertionError('unexpected SSE reconnect')
                finally:
                    if client.poll() is None: client.kill()
        print(f'PASS verify_event_source {mode}: {submitted} exact GET submissions', flush=True)


if __name__ == '__main__':
    verify_sse(sys.argv[1])
    verify_event_source(sys.argv[1])
