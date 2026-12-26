"""Exercise the normally linked configuration client against two real TCP peers."""

from contextlib import ExitStack
from dataclasses import dataclass
import os
from pathlib import Path
import selectors
import socket
import subprocess
import sys
from time import monotonic


CAP = 65536
BODY = bytes(range(256)) * (CAP // 256) + b"\xfe"
PREFIX = BODY[:8231]
DECLARED_CHUNK = 0x40000001
TIMEOUT = 12
ORIGIN = "127.0.0.1"
TARGETS = {"A": "/from-a?q=query-poison-A%2F%26", "B": "/from-b?q=query-poison-B%2B%3D"}
POISON = (b"query-poison-A", b"query-poison-B", b"config-poison-A", b"config-poison-B",
          b"environment-poison", b"invalid-target-poison")
CLEANUP = [b"closed=" + label for label in (b"response", b"client", b"network", b"streams")]


def require(condition, reason):
    if not condition:
        raise AssertionError(reason)


@dataclass(frozen=True)
class Case:
    name: str
    order: str = "A-first"
    origin: str = "A"
    target: str = "A"
    framing: str = "fixed"
    decoded: bytes = b"config HTTP\x00\xff"
    error: bytes = b""
    exit: int = 0
    close_fault: bool = False

    def response(self):
        headers = b"HTTP/1.1 207 Multi-Status\r\n"
        if self.framing == "large-chunk":
            # A legal chunk in progress: send only enough data to cross the
            # application limit and never send a delimiter, end chunk or FIN.
            return headers + f"Transfer-Encoding: chunked\r\n\r\n{DECLARED_CHUNK:x}\r\n".encode() + self.decoded
        if self.framing == "chunked":
            parts = [self.decoded[:3], self.decoded[3:16383], self.decoded[16383:CAP], self.decoded[CAP:]]
            chunks = b"".join(f"{len(part):x}\r\n".encode() + part + b"\r\n" for part in parts if part)
            return headers + b"Transfer-Encoding: chunked\r\n\r\n" + chunks + b"0\r\n\r\n"
        length = len(self.decoded) + (17 if self.framing == "truncated" else 0)
        return headers + f"Content-Length: {length}\r\n\r\n".encode() + self.decoded


def documents(ports, case):
    def toml(label, origin, target):
        result = f'origin = "{origin}"\nsecret = "config-poison-{label}"\n'
        if target is not None:
            result += f'target = "{target}"\n'
        return result

    origins = {label: f"http://{ORIGIN}:{port}" for label, port in ports.items()}
    if case.name == "https":
        origins["A"] = f"https://{ORIGIN}:{ports['A']}/"
    target_a = None if case.name == "split" else TARGETS["A"]
    if case.name == "invalid-config":
        target_a = "//invalid-target-poison"
    elif case.name == "invalid-target-grammar":
        target_a = "/labels[0]/invalid-target-poison"
    return toml("A", origins["A"], target_a), toml("B", origins["B"] + "/", TARGETS["B"])


def verify_request(request, case, port):
    lines = request.split(b"\r\n")
    require(lines[0] == f"GET {TARGETS[case.target]} HTTP/1.1".encode(), "peer received the wrong request target")
    fields = [line.partition(b":") for line in lines[1:]]
    require(all(sep for _, sep, _ in fields), "peer received a malformed request header")
    hosts = [value.strip() for name, _, value in fields if name.lower() == b"host"]
    require(hosts == [f"{ORIGIN}:{port}".encode()], "peer received the wrong or repeated Host")
    require(not any(needle in request for needle in POISON[2:]), "non-request secret reached the peer")


def run(binary, fixture, case, listeners):
    with ExitStack() as resources, selectors.DefaultSelector() as watch:
        for label, listener in listeners.items():
            watch.register(listener, selectors.EVENT_READ, label)
        ports = {label: listener.getsockname()[1] for label, listener in listeners.items()}
        driver, witness_fd = socket.socketpair()
        resources.enter_context(driver)
        resources.enter_context(witness_fd)
        watch.register(driver, selectors.EVENT_READ, "witness")
        settings = {**os.environ, "LD_PRELOAD": str(fixture), "CONFIG_HTTP_WITNESS_FD": str(witness_fd.fileno()),
                    "CONFIG_HTTP_PORT_A": str(ports["A"]), "CONFIG_HTTP_PORT_B": str(ports["B"]),
                    "CONFIG_HTTP_NO_ROUTE": str(int(case.exit == 2)),
                    "CONFIG_HTTP_CLOSE_FAULT": str(int(case.close_fault)),
                    "OROS_CONFIG": "environment-poison", "OROS_ORIGIN": "environment-poison",
                    "OROS_TARGET": "/environment-poison"}
        proxy = f"http://environment-poison@{ORIGIN}:{ports['B']}"
        settings.update(dict.fromkeys(("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY",
                                       "ALL_PROXY"), proxy))
        settings.update({"NO_PROXY": "", "no_proxy": ""})
        with subprocess.Popen([binary, case.order, *documents(ports, case)], env=settings, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=(witness_fd.fileno(),)) as app:
            witness_fd.close()
            for pipe, label in ((app.stdout, "stdout"), (app.stderr, "stderr")):
                watch.register(pipe, selectors.EVENT_READ, label)
            output = {"stdout": bytearray(), "stderr": bytearray()}
            accepts = dict.fromkeys(listeners, 0)
            attempts = dict.fromkeys(listeners, 0)
            if case.exit == 2:
                attempts["X"] = 0  # Any preflight TCP connect outside the two peers.
            preload = at_exit = exit_released = sent_fin = False
            close_faults = 0
            peer_close = None
            peer = None
            request = bytearray()
            reply = None
            cutoff = monotonic() + TIMEOUT
            try:
                while not exit_released or any(label in output for label in (key.data for key in watch.get_map().values())):
                    ready = watch.select(max(0, cutoff - monotonic()))
                    require(ready, f"{case.name}: stalled (accepts={accepts}, attempts={attempts}, "
                                   f"body={len(output['stdout'])}, peer_close={peer_close}, exit_gate={at_exit})")
                    for key, event in ready:
                        label = key.data
                        if label in listeners:
                            connection, _ = listeners[label].accept()
                            resources.enter_context(connection)
                            accepts[label] += 1
                            require(case.exit != 2 and peer is None and label == case.origin, "unexpected TCP accept")
                            peer = connection
                            peer.setblocking(False)
                            watch.register(peer, selectors.EVENT_READ, "peer")
                        elif label in output:
                            data = os.read(key.fd, 8192)
                            if not data:
                                watch.unregister(key.fileobj)
                                continue
                            output[label].extend(data)
                            require(len(output[label]) <= (CAP if label == "stdout" else 16384),
                                    f"unexpected unbounded {label} output")
                        elif label == "witness":
                            observations = driver.recv(64)
                            if not observations:
                                require(exit_released, "ELF exited without its exit gate")
                                watch.unregister(driver)
                                continue
                            for observation in observations:
                                if observation == ord("L"):
                                    require(not preload and not at_exit, "duplicate qualification shim initialization")
                                    preload = True
                                elif observation == ord("Q"):
                                    require(preload and not at_exit, "invalid ELF exit gate")
                                    at_exit = True
                                elif observation == ord("E"):
                                    require(preload and not at_exit and case.close_fault and not close_faults and
                                            attempts[case.origin] == 1, "unexpected late close fault")
                                    close_faults += 1
                                else:
                                    label = chr(observation)
                                    require(preload and not at_exit and label in attempts, "invalid native connect observation")
                                    attempts[label] += 1
                        else:
                            if event & selectors.EVENT_READ:
                                terminal = "fin"
                                try:
                                    data = peer.recv(4096)
                                except ConnectionResetError:
                                    # An early limit close can reset a socket with unread framing.
                                    require(case.name == "chunked-over", "unexpected TCP reset")
                                    data, terminal = b"", "reset"
                                if data:
                                    require(reply is None, "peer received data after first request")
                                    request.extend(data)
                                    require(len(request) <= 8192, "request exceeded fixture header bound")
                                    if b"\r\n\r\n" in request:
                                        fields, trailing = request.split(b"\r\n\r\n", 1)
                                        require(not trailing, "peer received unexpected request body or a second request")
                                        verify_request(fields, case, ports[case.origin])
                                        reply = memoryview(case.response())
                                        watch.modify(peer, selectors.EVENT_READ | selectors.EVENT_WRITE, "peer")
                                else:
                                    require(reply is not None and not reply, "client closed before the full fixture response was sent")
                                    require(case.framing != "truncated" or sent_fin, "client closed before the truncating FIN")
                                    peer_close = terminal
                                    watch.unregister(peer)
                            if event & selectors.EVENT_WRITE and peer_close is None:
                                reply = reply[peer.send(reply):]
                                if not reply:
                                    watch.modify(peer, selectors.EVENT_READ, "peer")
                    # The truncated peer sends FIN only after witnessing the client stream some of
                    # the prefix. Other cases keep the peer write half open throughout.
                    if case.framing == "truncated" and not sent_fin and reply is not None and not reply and output["stdout"]:
                        peer.shutdown(socket.SHUT_WR)
                        sent_fin = True
                    # The terminal observation must come from an actually closed app endpoint,
                    # not from the kernel destroying its fd table.
                    if at_exit and not exit_released and (case.exit == 2 or peer_close):
                        driver.sendall(b"R")
                        exit_released = True
                status = app.wait(timeout=max(0, cutoff - monotonic()))
            finally:
                if app.returncode is None:
                    app.kill()
                    app.wait(timeout=TIMEOUT)

        # No live app can initiate a connection now; check every remaining kernel accept queue.
        for label, listener in listeners.items():
            while True:
                try:
                    connection, _ = listener.accept()
                except BlockingIOError:
                    break
                connection.close()
                accepts[label] += 1
        return status, output, accepts, attempts, peer_close, sent_fin, close_faults


def verify(binary, fixture, case, listeners):
    status, output, accepts, attempts, peer_close, sent_fin, close_faults = run(binary, fixture, case, listeners)
    require(status == case.exit, f"{case.name}: unexpected application OS status {status}")
    require(close_faults == int(case.close_fault), "late EIO requires exactly one successful real routed close")
    require(not any(secret in lane for secret in POISON for lane in output.values()), "secret reached app output")
    diagnostics = output["stderr"].splitlines()
    sources = f"sources origin={case.origin} target={case.target}".encode()
    if case.exit == 2:
        expected = ([] if case.error == b"error=invalid-config" else [sources]) + [case.error, b"dials=0"]
        require(diagnostics == expected and not output["stdout"], "wrong preflight output or cleanup")
        require(not any(accepts.values()) and not any(attempts.values()), "preflight made a real TCP attempt")
        print(f"case {case.name} {case.error.decode()}")
        print(f"case {case.name} no-route accepts=A:0,B:0 connect=A:0,B:0 dials=0")
    else:
        expected = [sources, b"status=207"]
        if case.error:
            expected.append(case.error)
        # After an exact-length response the transport can return to the client;
        # a truncated response must discard its own transport during release.
        cleanup = list(CLEANUP)
        if case.close_fault:
            owner = 0 if case.framing == "truncated" else 1
            cleanup[owner] = b"error=cleanup resource=" + (b"response", b"client")[owner]
        expected += [f"bodyBytesRead={len(case.decoded)}".encode(), *cleanup, b"dials=1"]
        require(diagnostics == expected, f"{case.name}: wrong status, body progress, or ordered cleanup")
        body = output["stdout"]
        require(body == memoryview(case.decoded)[:CAP], "peer body was not delivered as its exact bounded binary prefix")
        counts = {label: int(label == case.origin) for label in accepts}
        require(accepts == attempts == counts, "winning and losing listeners/real connect counts differ")
        acceptable = ("fin", "reset") if case.name == "chunked-over" else ("fin",)
        require(peer_close in acceptable and sent_fin == (case.framing == "truncated"),
                "missing required TCP terminal observation")
        counts_text = f"A:{counts['A']},B:{counts['B']}"
        print(f"case {case.name} route origin={case.origin} target={case.target} listener={case.origin} "
              f"accepts={counts_text} connect={counts_text} host=exact target=exact")
        if case.error:
            print(f"case {case.name} {case.error.decode()}")
        if sent_fin:
            print(f"case {case.name} peer sent-fin after streamed prefix")
        terminal = "peer-fin=true"
        if case.name == "chunked-over":
            print("case chunked-over peer sent-complete-chunked-response bytes=65537")
            terminal = f"peer-close={peer_close}"
        if case.framing == "large-chunk":
            print(f"case {case.name} peer sent-active-chunk declared={DECLARED_CHUNK} bytes={len(case.decoded)} "
                  "peer-write-open=true")
        cleanup_name = ",".join(item.split(b"=")[-1].decode() + ("-EIO" if item.startswith(b"error=") else "")
                                for item in cleanup)
        if case.close_fault:
            print(f"case {case.name} native close=1 real=success injected=EIO")
        print(f"case {case.name} response status=207 delivered={len(body)} bodyBytesRead={len(case.decoded)} "
              f"{terminal} cleanup={cleanup_name} secrets=redacted")
    print(f"case {case.name} os exit={status}")


def main(binary, work, cleanup_fault_only):
    work.mkdir(mode=0o700)
    tmp = work / "tmp"
    tmp.mkdir(mode=0o700)
    fixture = work / "connect.so"
    source = Path(__file__).resolve().parent.parent / "native" / "config_http_connect.c"
    subprocess.run(["cc", "-std=c17", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC", source, "-o", fixture, "-ldl"],
                   env={**os.environ, **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(tmp))}, check=True, timeout=TIMEOUT)
    cases = (Case("a-first"), Case("b-first", "B-first", "B", "B"), Case("split", target="B"),
             Case("invalid-config", error=b"error=invalid-config", exit=2),
             Case("invalid-target-grammar", error=b"error=invalid-config", exit=2),
             Case("https", error=b"error=secure-route-unavailable", exit=2),
             Case("fixed-exact", decoded=BODY[:CAP]), Case("chunked-exact", framing="chunked", decoded=BODY[:CAP]),
             Case("fixed-over", decoded=BODY, error=b"error=body-limit", exit=4),
             Case("chunked-over", framing="chunked", decoded=BODY, error=b"error=body-limit", exit=4),
             Case("chunked-large-declaration", framing="large-chunk", decoded=BODY, error=b"error=body-limit", exit=4),
             Case("truncated", framing="truncated", decoded=PREFIX, error=b"error=UnexpectedEof transferred=0", exit=3))
    fault_cases = (
        Case("fixed-over-close-fault", decoded=BODY, error=b"error=body-limit", exit=4, close_fault=True),
        Case("truncated-close-fault", framing="truncated", decoded=PREFIX,
             error=b"error=UnexpectedEof transferred=0", exit=3, close_fault=True),
    )
    # Reuse the same listening origins so only argv's order changes in the
    # paired A-first/B-first runs; both complete TOML documents are identical.
    with ExitStack() as peers:
        listeners = {label: peers.enter_context(socket.create_server((ORIGIN, 0))) for label in ("A", "B")}
        for listener in listeners.values():
            listener.setblocking(False)
        for case in fault_cases if cleanup_fault_only else cases + fault_cases:
            verify(binary, fixture, case, listeners)
    print("PASS config-http-cleanup-fault" if cleanup_fault_only else "PASS config-http-interop")


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4) or (len(sys.argv) == 4 and sys.argv[3] != "--cleanup-fault"):
        raise SystemExit("usage: config_http_interop.py APP NEW_WORKDIR [--cleanup-fault]")
    main(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(), len(sys.argv) == 4)
