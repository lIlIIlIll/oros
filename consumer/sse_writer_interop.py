"""Drive the public SSE server over a fresh real TCP connection per scenario."""

import select
import socket
import struct
import subprocess
import sys


FIRST = b": first\n\n"
LAST = b": last\n\n"


def require(condition, description):
    if not condition:
        raise AssertionError(description)


def marker(process):
    ready, _, _ = select.select([process.stdout], [], [], 15)
    require(bool(ready), "no synchronized SSE server marker")
    value = process.stdout.readline().rstrip(b"\n")
    require(value, "SSE server stopped before its marker")
    return value


def permit(process, value):
    process.stdin.write(value)
    process.stdin.close()
    process.stdin = None


def head(stream, status):
    line = stream.readline()
    require(line == status, ("status line", line))
    headers = {}
    while True:
        line = stream.readline()
        require(line.endswith(b"\r\n"), ("incomplete header", line))
        if line == b"\r\n":
            return headers
        name, value = line[:-2].split(b":", 1)
        headers.setdefault(name.lower(), []).append(value.strip())


def strict_chunk(stream, contents):
    line = stream.readline()
    require(line.lower() == f"{len(contents):x}\r\n".encode(), ("chunk size line", line))
    require(stream.read(len(contents) + 2) == contents + b"\r\n", "incorrect SSE chunk bytes")


def run(binary, mode):
    with subprocess.Popen(
        [binary, "--sse-serve-interop", mode], stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
    ) as process:
        try:
            announcement = marker(process)
            require(announcement.startswith(b"PORT "), announcement)
            port = int(announcement[5:])
            with socket.create_connection(("127.0.0.1", port), timeout=12) as peer:
                method = b"HEAD" if mode == "head" else b"GET"
                peer.sendall(method + b" /events HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                with peer.makefile("rb") as stream:
                    if mode.startswith("invalid-"):
                        headers = head(stream, b"HTTP/1.1 204 No Content\r\n")
                        require(b"content-type" not in headers, "rejected media type leaked into the fallback")
                        require(stream.read() == b"", "preflight sent body or a second response")
                    else:
                        headers = head(stream, b"HTTP/1.1 200 OK\r\n")
                        require(headers.get(b"content-type") == [b"text/event-stream"], headers)
                        require(headers.get(b"transfer-encoding") == [b"chunked"] and b"content-length" not in headers, headers)
                        if mode == "head":
                            require(stream.read() == b"", "HEAD sent chunks, including a possible terminator")
                        else:
                            strict_chunk(stream, FIRST)
                            if mode != "reset":
                                # The next body action requires proof the foreign peer received FIRST.
                                permit(process, b"1")
                            if mode == "stream":
                                require(headers.get(b"x-probe") == [b"stream"], "lost application response header")
                                require(marker(process) == b"EXCLUSIVE", "competing serve/read did not refuse")
                                strict_chunk(stream, LAST)
                                strict_chunk(stream, b"")
                                require(stream.read() == b"", "bytes after the final chunk")
                            elif mode == "body-stop":
                                try:
                                    unexpected = stream.read()
                                except ConnectionResetError:
                                    unexpected = b""
                                require(unexpected == b"", "the stopped stream emitted a terminal chunk or body bytes")
                                require(marker(process) == b"STOP http=9 sse-read=0 tcp-faults=0", "wrong stop boundary")
                            else:
                                require(marker(process) == b"FULL 16", "no producer full-ring witness while TCP was held")
                                peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                # Close after the file view is gone so the descriptor really sends RST before the permit.
            if mode == "reset":
                permit(process, b"2")
                require(marker(process) == b"RESET http=9 producer=16 tcp=0", "wrong progress after real RST")
            require(marker(process) == f"PASS sse-server {mode}".encode(), "server did not certify retirement")
            require(process.wait(timeout=10) == 0, "SSE server exited unsuccessfully")
            require(process.stdout.read() == b"", "unexpected bytes after final marker")
        except BaseException:
            process.kill()
            _, stderr = process.communicate(timeout=5)
            if stderr:
                sys.stderr.buffer.write(stderr)
            raise
    print(f"PASS sse-server {mode}")


if __name__ == "__main__":
    for scenario in ("stream", "head", "invalid-content-type", "invalid-framing", "body-stop", "reset"):
        run(sys.argv[1], scenario)
    print("PASS sse-server interop modes=6 requests=6")
