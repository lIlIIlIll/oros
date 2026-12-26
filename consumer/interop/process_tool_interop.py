"""Qualify the normally linked process tool with real files and Linux children."""

from contextlib import ExitStack
import errno
import json
import os
from pathlib import Path
import re
import selectors
import signal
import stat
import subprocess
import sys
from time import monotonic


FILTER = "-literal ' \" $HOME $(touch SHELL-RAN); | >& *?\\\n"
TEXT = " µ\x00 first\n- second\n trailing "
PAYLOAD = TEXT.encode("utf-8")
DOCUMENT = b" \n" + json.dumps(TEXT, ensure_ascii=False).encode("utf-8") + b"\t"
MARKER = b"after-cancel\x00\xfe"
FIRST_ERR = b"first-err:"
RELAY_ERR = b"relay-err"
FLOOD = 131072
TIMEOUT = 10
QUAL = re.compile(rb"qual (spawn|hold|waitpid|exit-hold|competing-waitpid|waitpid-error) "
                  rb"caller=(\d+) pid=(\d+) detail=(\d+)")
PIPE_WRITE = re.compile(rb"qual write caller=(\d+) dev=(\d+) ino=(\d+) count=(-?\d+)")


def require(condition, why):
    if not condition:
        raise AssertionError(why)


def one(lines, prefix):
    found = [line for line in lines if line.startswith(prefix)]
    require(len(found) == 1, f"expected exactly one {prefix!r}, got {found!r}")
    return found[0]


def fifo(case, name, cleanup):
    path = case / name
    os.mkfifo(path, 0o600)
    fd = os.open(path, os.O_RDWR | os.O_NONBLOCK | os.O_CLOEXEC)
    cleanup.callback(os.close, fd)
    return fd


def records(buffer, native):
    """Extract native frames without splitting a concurrently printed app line."""
    while True:
        newline = buffer.find(b"\n")
        start = buffer.find(b"\x1e") if native else -1
        if start != -1 and (newline == -1 or start < newline):
            end = buffer.find(b"\x1f", start + 1)
            if end == -1:
                return
            frame = bytes(buffer[start + 1:end])
            del buffer[start:end + 1]
            yield True, frame
        elif newline != -1:
            line = bytes(buffer[:newline])
            del buffer[:newline + 1]
            yield False, line
        else:
            return


def identity(info):
    return stat.S_IFMT(info.st_mode), info.st_dev, info.st_ino


def capture_pipes(case):
    first, merged = (tuple(map(int, line.split())) for line in (case / "stage0.pipes").read_bytes().splitlines())
    last, other = (tuple(map(int, line.split())) for line in (case / "stage1.pipes").read_bytes().splitlines())
    require(merged == other and len({first, last, merged}) == 3, "wrong original pipe identities")
    return dict(zip(("stdin", "stdout", "stderr"), ((stat.S_IFIFO, *key) for key in (first, last, merged))))


class RetainedDescriptor(AssertionError):
    def __init__(self, matches):
        super().__init__(f"original objects still open: {matches!r}")
        self.matches = matches


def require_closed(pid, objects):
    proc = Path("/proc", str(pid), "fd")
    matches = []
    for entry in proc.iterdir():
        try:
            current = identity(entry.stat())
        except FileNotFoundError:  # An unrelated descriptor may concurrently close.
            continue
        matches.extend((name, int(entry.name)) for name, key in objects.items() if current == key)
    if matches:
        raise RetainedDescriptor(matches)


def check_closed(case, pid, checkpoint, objects, negative_fd=None):
    try:
        require_closed(pid, objects)
    except RetainedDescriptor as error:
        require(negative_fd is not None and error.matches == [("file", negative_fd)],
                f"{case.name}/{checkpoint}: {error}")
        print(f"case {case.name} fd-check checkpoint={checkpoint} retained=file rejected=true")
    else:
        require(negative_fd is None or "file" not in objects, "fd negative control did not reject the retained file")
        print(f"case {case.name} fd-check checkpoint={checkpoint} objects={','.join(objects)} closed=true")


def run(binary, qualifier, case, args, *, cancelled=False, count_writes=False, retain_file=False,
        reap_loss_path=None):
    """Use one ordered stdout stream for publications and native wait events."""
    env = {**os.environ, "LD_PRELOAD": str(qualifier)}
    env.pop("PROCESS_TOOL_REAP_GATE_FD", None)
    env.pop("PROCESS_TOOL_REAP_LOSS_PATH", None)
    env["PROCESS_TOOL_COUNT_PIPE_WRITES"] = str(int(count_writes))
    reap_loss = reap_loss_path is not None
    gated = cancelled or reap_loss
    if reap_loss:
        env["PROCESS_TOOL_REAP_LOSS_PATH"] = str(reap_loss_path)
    with ExitStack() as cleanup, selectors.DefaultSelector() as reader:
        pass_fds = ()
        negative_fd = None
        if gated:
            reap_read, reap_gate = os.pipe2(os.O_CLOEXEC)
            cleanup.callback(os.close, reap_read)
            cleanup.callback(os.close, reap_gate)
            pass_fds = (reap_read,)
            env["PROCESS_TOOL_REAP_GATE_FD"] = str(reap_read)
            input_path = case / "input.json"
            file_object = {"file": identity(input_path.stat())}
        if cancelled:
            ready = fifo(case, "child-ready", cleanup)
            child_gate = fifo(case, "child-gate", cleanup)
            reader.register(ready, selectors.EVENT_READ, "ready")
            if retain_file:
                # Same object, independent test fd; do not touch the app's fd.
                negative_fd = os.open(input_path, os.O_RDONLY | os.O_CLOEXEC)
                cleanup.callback(os.close, negative_fd)
                pass_fds += (negative_fd,)
        with subprocess.Popen([binary, *args], cwd=case, env=env, pass_fds=pass_fds,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True) as child:
            for pipe, name in ((child.stdout, "stdout"), (child.stderr, "stderr")):
                reader.register(pipe, selectors.EVENT_READ, name)
            stops = monotonic() + TIMEOUT
            stdout, stderr, spawns, reaps = [], [], [], []
            competing, wait_errors = [], []
            pipe_writes = {}
            pending = {"stdout": bytearray(), "stderr": bytearray()}
            held = set()
            child_ready = cancel_seen = released = published = False
            permits = 0
            shutdown_seen = exit_held = False
            try:
                while reader.get_map():
                    events = reader.select(max(0, stops - monotonic()))
                    if not events:
                        raise TimeoutError(f"{case.name}: blocked; stdout={stdout!r}, stderr={stderr!r}, "
                                           f"held={len(held)}, reaps={len(reaps)}")
                    for key, _ in events:
                        lane = key.data
                        data = os.read(key.fd, 4096)
                        if lane == "ready":
                            require(data == b"R", f"bad child readiness marker: {data!r}")
                            reader.unregister(key.fd)
                            child_ready = True
                            continue
                        if not data:
                            require(not pending[lane], f"incomplete {lane} record: {pending[lane]!r}")
                            reader.unregister(key.fd)
                            continue
                        pending[lane].extend(data)
                        for is_native, line in records(pending[lane], lane == "stdout"):
                            if lane == "stderr":
                                stderr.append(line)
                                continue
                            if is_native:
                                if write := PIPE_WRITE.fullmatch(line):
                                    caller, dev, ino, count = map(int, write.groups())
                                    require(count_writes and caller == child.pid and (count > 0 or count == -1),
                                            "unexpected native pipe write observation")
                                    key = stat.S_IFIFO, dev, ino
                                    written, broken = pipe_writes.get(key, (0, 0))
                                    pipe_writes[key] = written + max(count, 0), broken + (count == -1)
                                    continue
                                event = QUAL.fullmatch(line)
                                require(event, f"malformed native frame: {line!r}")
                                kind, caller, pid, detail = event.groups()
                                require(int(caller) == child.pid, "qualified process was not the app")
                                pid, detail = int(pid), int(detail)
                                if kind == b"spawn":
                                    spawns.append((pid, detail))
                                elif kind == b"hold":
                                    require(gated and (not cancelled or released) and pid not in held and detail == 0,
                                            "unexpected or repeated waitpid gate entry")
                                    held.add(pid)
                                elif kind == b"exit-hold":
                                    require(gated and shutdown_seen == (not reap_loss) and not exit_held
                                            and pid == child.pid and detail == 0,
                                            "application exit gate has the wrong shutdown result")
                                    require(len(reaps) + len(wait_errors) == 2,
                                            "application exited before both original waits settled")
                                    check_closed(case, child.pid, "shutdown", file_object | capture_pipes(case), negative_fd)
                                    require(os.write(reap_gate, b"Q") == 1, "short exit release")
                                    exit_held = True
                                elif kind == b"competing-waitpid":
                                    require(reap_loss and published and permits > 0 and pid in held and not competing,
                                            "unexpected competing wait before the captured result")
                                    competing.append((pid, detail))
                                elif kind == b"waitpid-error":
                                    require(reap_loss and published and pid in held and competing
                                            and competing[0][0] == pid and not wait_errors
                                            and len(reaps) < permits and detail == errno.ECHILD,
                                            "the original wait did not return ECHILD for the consumed PID")
                                    wait_errors.append((pid, detail))
                                else:
                                    if gated:
                                        require(pid in held and len(reaps) + len(wait_errors) < permits,
                                                "original waitpid returned before its release")
                                    reaps.append((pid, detail))
                                    started = [pid for pid, rc in spawns if rc == 0]
                                    require(pid in started and all(pid != prior for prior, _ in reaps[:-1]),
                                            "waitpid did not reap an original child exactly once")
                                    outcome = os.waitstatus_to_exitcode(detail)
                                    print(f"case {case.name} waitpid stage={started.index(pid)} "
                                          f"raw={detail} status={outcome}")
                                continue
                            stdout.append(line)
                            print(f"case {case.name} app {line.decode('utf-8', 'backslashreplace')}")
                            if line == b"observer cancelled=0":
                                require(cancelled and not cancel_seen and not published, "unexpected cancellation")
                                cancel_seen = True
                            if line == b"result published":
                                require(not published and (not cancelled or released)
                                        and (not gated or not (reaps or competing or wait_errors)),
                                        "result lost its publication/retirement boundary")
                                published = True
                                if cancelled:
                                    print(f"case {case.name} result published before either original waitpid consumed")
                            if line == b"shutdown complete":
                                require(not reap_loss, "app claimed shutdown success after the original wait failed")
                                started = {pid for pid, rc in spawns if rc == 0}
                                require({pid for pid, _ in reaps} == started,
                                        "shutdown returned before every original waitpid succeeded")
                                shutdown_seen = True
                    if cancelled and child_ready and cancel_seen and not released:
                        require(not (case / "after-release").exists(), "child emitted its marker before release")
                        check_closed(case, child.pid, "input", file_object, negative_fd)
                        require(os.write(child_gate, MARKER) == len(MARKER), "short child release")
                        released = True
                        print(f"case {case.name} child released after observer cancelled=0")
                    if gated and published and len(held) == 2 and len(reaps) + len(wait_errors) == permits < 2:
                        require(held == {pid for pid, rc in spawns if rc == 0}, "waitpid gates do not match the children")
                        if permits == 0:
                            if reap_loss:
                                print(f"case {case.name} both original waits held after capture publication before release")
                            else:
                                print(f"case {case.name} original waitpid gates entered=2 before release")
                        require(os.write(reap_gate, b"R") == 1, "short waitpid release")
                        permits += 1
                status = child.wait(timeout=max(0, stops - monotonic()))
            finally:
                if child.returncode is None:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    child.wait(timeout=TIMEOUT)
            if gated:
                require((not cancelled or released) and published and permits == 2 and exit_held,
                        "did not exercise every gate")
            return status, stdout, stderr, spawns, reaps, pipe_writes, competing, wait_errors


def line_for_output(name, contents, limit):
    prefix = contents[:limit]
    overflow = str(len(contents) > limit).lower()
    return f"{name} kept={len(prefix)} seen={len(contents)} overflow={overflow} hex={prefix.hex()}".encode()


def verify_children(case, stages, spawns, reaps, *, reap_loss, competing, wait_errors):
    require([rc for _, rc in spawns] == [0] * len(stages) + ([errno.ENOENT] if len(stages) == 1 else []),
            f"unexpected actual spawn results: {spawns!r}")
    pids = [int((case / f"stage{i}.pid").read_bytes()) for i in range(len(stages))]
    require([pid for pid, rc in spawns if rc == 0] == pids and len(set(pids)) == len(pids),
            "started PIDs differ from the real children")
    actual = {pid: os.waitstatus_to_exitcode(raw) for pid, raw in reaps}
    if reap_loss:
        require(len(reaps) == 1 and actual == {pids[1]: stages[1]},
                f"healthy PID did not reap exactly once with its own status: {reaps!r}")
        require(len(competing) == 1 and competing[0][0] == pids[0]
                and os.waitstatus_to_exitcode(competing[0][1]) == stages[0]
                and wait_errors == [(pids[0], errno.ECHILD)],
                f"missing exact kernel ownership loss for stage 0: {competing!r}, {wait_errors!r}")
        print(f"case {case.name} waitpid-loss stage=0 consumed-status={stages[0]} original-errno={errno.ECHILD}")
    else:
        require(len(reaps) == len(pids) and actual == dict(zip(pids, stages)) and not competing and not wait_errors,
                f"wrong original wait statuses: {reaps!r}")
    for i in range(len(stages)):
        argv = (case / f"stage{i}.argv").read_bytes().split(b"\x00")
        tail = [b"-F", b"--", FILTER.encode("utf-8"), b""] if i == 0 else [b""]
        require(argv[0] and argv[1:] == tail, f"stage {i} actual argv differs: {argv[1:]!r}")
    require(not (case / "SHELL-RAN").exists(), "literal filter was interpreted by a shell")
    if case.name == "file-exact":
        print(f"case {case.name} child argv-counts=4,1 filter-hex={FILTER.encode('utf-8').hex()}")


def verify_capture(case, stdout, stderr, raw, payload, limits, mode, stages, pipe_writes, *, reap_loss):
    accepted = one(stdout, b"stdin accepted=")
    if mode == "io-failure":
        prefix = (case / "stage0.stdin").read_bytes()
        require(prefix == payload[:8192], "first child did not consume the known 8192-byte prefix")
        capacity = int((case / "stdin-capacity").read_bytes())
        written, broken = pipe_writes.get(capture_pipes(case)["stdin"], (0, 0))
        require(broken == 1 and len(prefix) <= written <= len(prefix) + capacity < len(payload),
                f"expected positive partial progress and one genuine EPIPE, got {written=}, {broken=}")
        require(accepted == f"stdin accepted={written} end=io-failure".encode(),
                f"stdin failure progress {accepted!r} differs from kernel writes={written}")
        require(len(stderr) == 1 and re.fullmatch(rb"stdin failure: kind=-?\d+ transferred=0 native=32", stderr[0]),
                f"missing original EPIPE or unexpected additional fault: {stderr!r}")
        print(f"case {case.name} child stdin-consumed={len(prefix)} pipe-capacity={capacity}")
        print(f"case {case.name} kernel pipe-written={written} epipe={broken} accepted-match=true")
        print(f"case {case.name} diagnostic {stderr[0].decode()}")
        stage0_output, first_error = b"io-tail", FIRST_ERR + b"E" * FLOOD
    else:
        require(accepted == f"stdin accepted={len(payload)} end=finished".encode(), "wrong stdin progress")
        require((case / "stage0.stdin").read_bytes() == payload, "stage 0 received different stdin bytes")
        if reap_loss:
            failure = f"Provider could not confirm the child's original wait status (native status {errno.ECHILD})".encode()
            detail = b"shutdown: " + failure
            require(stderr.count(detail) == 1, f"missing the app's original ECHILD diagnostic: {stderr!r}")
            supplemental = [line for line in stderr if line != detail]
            if supplemental:
                # Daily can also print the originating task's same exception and stack.
                require(len(supplemental) > 2 and supplemental[:2] == [b"An exception has occurred:",
                        b"Exception: " + failure] and all(frame.startswith(b"\t at ") for frame in supplemental[2:]),
                        f"unexpected additional shutdown diagnostics: {supplemental!r}")
        else:
            require(not stderr, f"unexpected runtime diagnostics: {stderr!r}")
        stage0_output, first_error = payload, FIRST_ERR
        if mode in ("overflow", "nonzero", "signal"):
            stage0_output += b"O" * FLOOD
            first_error += b"E" * FLOOD
        if mode == "cancel":
            require((case / "after-release").read_bytes() == MARKER, "missing real post-release child marker")
            stage0_output += MARKER
    require((case / "stage1.stdin").read_bytes() == stage0_output, "stage 1 did not receive the whole original pipe")
    expected = [f"input bytes={len(raw)}".encode()]
    if mode == "cancel":
        expected += [b"observer clock=forwarded wakes=2", b"observer cancelled=0", b"observer second=result"]
    expected += [accepted, line_for_output("stdout", b"relay:" + stage0_output, limits[0]),
                 line_for_output("stderr", first_error + RELAY_ERR, limits[1])]
    expected += [f"stage {i} {'signal' if status < 0 else 'exit'}={abs(status)}".encode()
                 for i, status in enumerate(stages)]
    expected.append(b"result published")
    if not reap_loss:
        expected.append(b"shutdown complete")
    prefixes = (b"input bytes=", b"observer ", b"stdin ", b"stdout ", b"stderr ", b"stage ",
                b"result published", b"shutdown complete")
    facts = [line for line in stdout if line.startswith(prefixes)]
    require(facts == expected, f"incorrect or out-of-order capture facts: {facts!r}; expected {expected!r}")
    if reap_loss:
        print(f"case {case.name} shutdown error=ECHILD complete=false")


def main(binary, work, *, selection=None):
    work.mkdir(mode=0o700)
    temporary = work / "tmp"
    temporary.mkdir(mode=0o700)
    compiler_env = {**os.environ, **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(temporary))}
    native = Path(__file__).resolve().parent.parent / "native"
    child_source = native / "process_tool_child.c"
    children = [work / "first", work / "relay"]
    qualifier = work / "reap.so"
    cc = ["cc", "-std=c17", "-Wall", "-Wextra", "-Werror"]
    for i, path in enumerate(children):
        subprocess.run([*cc, f"-DSTAGE={i}", child_source, "-o", path], env=compiler_env, check=True, timeout=TIMEOUT)
    subprocess.run([*cc, "-fPIC", "-shared", native / "process_tool_reap.c", "-o", qualifier, "-ldl"],
                   env=compiler_env, check=True, timeout=TIMEOUT)

    def case_run(name, mode, raw, status, *, file_max=None, depth=4, limits=(64, 64),
                 payload=PAYLOAD, stages=(), diagnosis=None, reap_loss=False):
        case = work / name
        case.mkdir()
        (case / "mode").write_text(mode, encoding="ascii")
        if raw is not None:
            (case / "input.json").write_bytes(raw)
        stage2 = case / "missing-child" if mode == "launch" else children[1]
        args = ["input.json", str(len(raw) if file_max is None else file_max), str(depth),
                str(limits[0]), str(limits[1]), FILTER, children[0], stage2]
        if mode == "cancel":
            args.append("--cancel-observer")
        actual, stdout, stderr, spawns, reaps, writes, competing, wait_errors = run(
            binary, qualifier, case, args, cancelled=mode == "cancel", count_writes=mode == "io-failure",
            retain_file=name == "fd-negative", reap_loss_path=children[0] if reap_loss else None)
        require(actual == status, f"{name}: OS status {actual}, expected {status}; {stderr!r}")
        if diagnosis is not None:
            category = diagnosis.split(b":", 1)[0] + b":"
            detail = one(stderr, category)
            require(re.fullmatch(diagnosis, detail), f"wrong diagnostic: {detail!r}")
            extra = [line for line in stderr if line != detail]
            if extra:
                # Daily can also print the originating task's exception and stack.
                # Accept only the same launch fault, never another application error.
                require(mode == "launch" and len(extra) > 2 and extra[:2] == [
                    b"An exception has occurred:",
                    b"Exception: Process stage 1 could not launch (native status 2)",
                ] and all(frame.startswith(b"\t at ") for frame in extra[2:]),
                        f"{name}: unexpected supplemental stderr")
            print(f"case {name} diagnostic {detail.decode()}")
        if status == 2:
            require(not spawns and not reaps and not list(case.glob("stage*")), "input refusal reached a child")
            read_ok = diagnosis.startswith(b"json:")
            require(stdout == ([f"input bytes={len(raw)}".encode()] if read_ok else []),
                    "input refusal reported wrong file or capture facts")
            print(f"case {name} zero child starts")
        else:
            verify_children(case, stages, spawns, reaps, reap_loss=reap_loss,
                            competing=competing, wait_errors=wait_errors)
            if mode == "launch":
                require(stdout == [f"input bytes={len(raw)}".encode(), b"shutdown complete"],
                        "failed launch published a result or skipped cleanup")
                require(not (case / "stage1.argv").exists(), "nonexistent stage actually ran")
            else:
                verify_capture(case, stdout, stderr, raw, payload, limits, mode, stages, writes, reap_loss=reap_loss)
        print(f"case {name} os exit={actual}")

    if selection != "--json-only":
        case_run("reap-loss", "nonzero", DOCUMENT, 3, stages=(37, 0), limits=(13, 13), reap_loss=True)
    if selection == "--reap-loss-only":
        return

    out_size, err_size = len(b"relay:" + PAYLOAD), len(FIRST_ERR + RELAY_ERR)
    case_run("file-exact", "exact", DOCUMENT, 0, stages=(0, 0), limits=(out_size, err_size))
    case_run("argv", "exact", DOCUMENT, 2, file_max="1x", diagnosis=rb"argv: .*FILE_MAX.*")
    case_run("file-missing", "exact", None, 2, file_max=64, diagnosis=rb"file: .+")
    file_probe = fr"file: exceeds FILE_MAX={len(DOCUMENT)} probed={len(DOCUMENT) + 1}".encode()
    case_run("file-over", "exact", DOCUMENT + b" ", 2, file_max=len(DOCUMENT),
             diagnosis=file_probe)
    case_run("file-over-many", "exact", DOCUMENT + b" " * 4096, 2, file_max=len(DOCUMENT),
             diagnosis=file_probe)
    nested = b'[["x"]]'
    case_run("json-depth", "exact", nested, 2, file_max=64, depth=1, diagnosis=rb"json: exceeds depth limit")
    case_run("json-root", "exact", nested, 2, file_max=64, depth=2, diagnosis=rb"json: .*string.*")
    case_run("json-number-root", "exact", b'1.00e1000', 2, file_max=64, diagnosis=rb"json: .*string.*")
    case_run("json-syntax", "exact", b'"unclosed', 2, file_max=64,
             diagnosis=rb"json: .*unterminated string.*")
    case_run("json-utf8", "exact", b'"\xff"', 2, file_max=64, diagnosis=rb"json: invalid UTF-8")
    if selection == "--json-only":
        print("PASS process-tool-json")
        return
    case_run("stdout-over", "exact", DOCUMENT, 5, stages=(0, 0), limits=(out_size - 1, err_size))
    case_run("stderr-over", "exact", DOCUMENT, 5, stages=(0, 0), limits=(out_size, err_size - 1))
    case_run("overflow", "overflow", DOCUMENT, 5, stages=(0, 0), limits=(13, 13))
    case_run("nonzero", "nonzero", DOCUMENT, 4, stages=(37, 0), limits=(13, 13))
    case_run("signal", "signal", DOCUMENT, 4, stages=(-signal.SIGTERM, 0), limits=(13, 13))
    large_payload = b"i" * FLOOD
    case_run("io-priority", "io-failure", b'"' + large_payload + b'"', 3,
             payload=large_payload, stages=(37, 0), limits=(8, 11))
    case_run("launch", "launch", DOCUMENT, 3, stages=(43,), diagnosis=rb"launch: stage=1 native=2")
    case_run("cancel", "cancel", DOCUMENT, 4, stages=(23, 0))
    case_run("fd-negative", "cancel", DOCUMENT, 4, stages=(23, 0))
    print("PASS process-tool-interop")


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4) or (len(sys.argv) == 4 and sys.argv[3] not in ("--reap-loss-only", "--json-only")):
        raise SystemExit("usage: process_tool_interop.py BIN NEW_WORKDIR [--reap-loss-only|--json-only]")
    main(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(),
         selection=sys.argv[3] if len(sys.argv) == 4 else None)
