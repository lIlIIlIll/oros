"""Independent HTTP/1.1 proxy and bypass peer over real Linux TCP sockets."""

from concurrent.futures import ThreadPoolExecutor
import socket
import subprocess
import sys


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def request(wire, target, authority, authorization=None):
    observed = wire.readline()
    require(observed == b"GET " + target + b" HTTP/1.1\r\n", ("request line", observed))
    fields = {}
    while True:
        line = wire.readline()
        require(line.endswith(b"\r\n"), ("incomplete header", line))
        if line == b"\r\n":
            break
        key, value = line[:-2].split(b":", maxsplit=1)
        fields.setdefault(key.lower(), []).append(value.strip())
    expected = {b"host": [authority], b"x-application": [b"visible"]}
    if authorization is not None:
        expected[b"proxy-authorization"] = [authorization]
    require(fields == expected, fields)


def proxy_peer(listener, direct):
    original = b"unresolvable.example.test"
    connection, _ = listener.accept()
    with connection, connection.makefile("rb") as wire:
        connection.settimeout(12)
        request(wire, b"http://" + original + b"/first?q=%2F", original, b"Basic test-only")
        connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst")
        request(wire, b"http://" + original + b"/no-credential", original)
        connection.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\ndenied")
        opaque, _ = listener.accept()
        with opaque, opaque.makefile("rb") as separate:
            opaque.settimeout(12)
            request(separate, b"http://" + original + b"/opaque", original, b"Negotiate fixture-only")
            opaque.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
            require(separate.read(1) == b"", "opaque authentication left its connection available")
        v6 = b"[2001:db8::7]:8081"
        connection6, _ = listener.accept()
        with connection6, connection6.makefile("rb") as other:
            connection6.settimeout(12)
            request(other, b"http://" + v6 + b"/ipv6", v6, b"Bearer field-only")
            connection6.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
            request(wire, b"http://" + original + b"/redirect", original, b"Digest fixture")
            connection.sendall(b"HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: http://" +
                               direct + b"/bypass\r\n\r\n")
            request(wire, b"http://" + original + b"/from-bypass", original, b"Basic fresh-hop")
            connection.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
            require(other.read(1) == b"", "different target was reused on the IPv6 socket")
        require(wire.read(1) == b"", "redirect repeated proxy credentials")


def bypass_peer(listener, authority):
    connection, _ = listener.accept()
    with connection, connection.makefile("rb") as wire:
        connection.settimeout(12)
        for target in (b"/bypass", b"/direct"):
            request(wire, target, authority)
            connection.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
        for target, destination in [(b"/to-proxy", b"http://unresolvable.example.test/from-bypass"),
                                    (b"/secure-hop", b"https://unresolvable.example.test/denied")]:
            request(wire, target, authority)
            connection.sendall(b"HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: " + destination + b"\r\n\r\n")
        require(wire.read(1) == b"", "direct origin received an unexpected request")


def main(binary):
    with socket.create_server(("127.0.0.1", 0)) as proxy, socket.create_server(("127.0.0.1", 0)) as origin:
        proxy.settimeout(12)
        origin.settimeout(12)
        direct = f"direct.example.test:{origin.getsockname()[1]}"
        with ThreadPoolExecutor(max_workers=2) as workers:
            p = workers.submit(proxy_peer, proxy, direct.encode())
            d = workers.submit(bypass_peer, origin, direct.encode())
            result = subprocess.run([binary, "--forward-proxy-interop", str(proxy.getsockname()[1]),
                                     "http://" + direct], capture_output=True, timeout=22)
            require(result.returncode == 0 and result.stdout == b"PASS http1-forward-proxy\n",
                    (result.returncode, result.stdout, result.stderr))
            p.result(timeout=8)
            d.result(timeout=8)
        for listener in proxy, origin:
            listener.setblocking(False)
            try:
                extra, _ = listener.accept()
            except BlockingIOError:
                continue
            extra.close()
            raise AssertionError("unexpected proxy or bypass connection")
    print("PASS main real: split DNS (three proxy resolutions, one bypass), 10 exact requests and no credential leak")


if __name__ == "__main__":
    main(sys.argv[1])
