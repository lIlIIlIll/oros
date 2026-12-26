#!/usr/bin/env python3
"""Exercise the opt-in static provider against Python's independent system TLS on TCP.

Requires Linux, GNU binutils, cc, openssl, Python 3 and an output of tls/build_native.sh.
No test shared object, certificate, private key, or key log is shipped or retained.
"""
import argparse
import ctypes as C
import hashlib
import ipaddress
import re
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile

PAYLOAD = bytes(range(255, -1, -1)) + b'\0oros\r\n'
HOST = 'peer.example.test'
LOOP = str(ipaddress.IPv4Address(0x7f000001))
U, I, L, P = C.c_uint64, C.c_int32, C.c_int64, C.c_void_p
ref = C.byref


def material(work, *, include_ip=True):
    def openssl(*args):
        sp.run(['openssl', *args], cwd=work, stdin=sp.DEVNULL, capture_output=True, check=True)

    for name in ('root', 'untrusted'):
        openssl('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                '-keyout', name + '.key', '-out', name + '.pem', '-subj', '/CN=' + name, '-days', '1',
                '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign')
        openssl('x509', '-in', name + '.pem', '-outform', 'der', '-out', name + '.der')
    openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
            '-keyout', 'server.key', '-out', 'server.csr', '-subj', '/CN=test-only-unused')
    (work / 'extensions').write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature\n'
                                     f'extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{HOST}'
                                     + (f',IP:{LOOP}' if include_ip else '') + '\n')
    openssl('x509', '-req', '-in', 'server.csr', '-CA', 'root.pem', '-CAkey', 'root.key', '-set_serial', '2',
            '-days', '1', '-extfile', 'extensions', '-out', 'server.pem')


def peer(version, proto, mode):
    import ssl  # Server only. The two TLS implementations do not share a symbol namespace.
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = {12: ssl.TLSVersion.TLSv1_2, 13: ssl.TLSVersion.TLSv1_3}[version]
    ctx.set_alpn_protocols([proto]); ctx.load_cert_chain('server.pem', 'server.key')
    with socket.socket() as listener:
        listener.bind((LOOP, 0)); listener.listen(1); listener.settimeout(8)
        print(listener.getsockname()[1], flush=True)
        raw, _ = listener.accept()
    with raw:
        raw.settimeout(8)
        try:
            with ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as server:
                assert server.version() == {12: 'TLSv1.2', 13: 'TLSv1.3'}[version]
                assert server.selected_alpn_protocol() == proto
                if mode == 'reject':
                    assert not server.recv(1), 'peer received unauthorized application data'
                    return
                data = bytearray()
                while len(data) < len(PAYLOAD):
                    part = server.recv(len(PAYLOAD) - len(data)); assert part, 'short request'
                    data.extend(part)
                assert data == PAYLOAD
                server.sendall(bytes(data)[::-1])
                if mode == 'clean':
                    server.unwrap().close()
                # SSLSocket.close() without unwrap sends no TLS close_notify.
        except ssl.SSLError:
            if mode != 'reject':
                raise


class Native:
    def __init__(self, path):
        self.library = C.CDLL(str(path))
        signatures = {'provider_create': [P], 'provider_destroy': [U], 'engine_destroy': [U],
                      'engine_create': [U, I, I, I, P], 'engine_set_server_name': [U, P],
                      'engine_set_dns_reference_identity': [U, P], 'engine_set_ip_reference_identity': [U, P, U],
                      'engine_enable_peer_verification': [U], 'engine_add_trust_anchor_der': [U, P, U],
                      'engine_set_alpn_protocols': [U, P, U], 'engine_handshake_step': [U, P],
                      'engine_last_error': [U, P, P, P, P], 'engine_pending_ciphertext': [U, P],
                      'engine_drain_ciphertext': [U, P, U, P], 'engine_feed_ciphertext': [U, P, U, P],
                      'engine_read_plaintext': [U, P, U, P, P], 'engine_write_plaintext': [U, P, U, P, P],
                      'engine_shutdown_step': [U, P], 'engine_handshake_info': [U, P, P, U, P, P, U, P, P, P]}
        for name, signature in signatures.items():
            fn = getattr(self.library, 'oros_tls_' + name)
            fn.argtypes = signature; fn.restype = None if name.endswith('_destroy') else I
            setattr(self, name, fn)


def transport(n, engine, sock, step, *, allow_eof=False):
    pending, count = U(), U()
    while True:
        assert n.engine_pending_ciphertext(engine, ref(pending)) == 0
        if not pending.value:
            break
        buf = C.create_string_buffer(min(16384, pending.value))
        assert n.engine_drain_ciphertext(engine, buf, len(buf), ref(count)) == 0 and 0 < count.value <= len(buf)
        sock.sendall(buf.raw[:count.value])
    if step == 1:
        data = sock.recv(16384)
        if not data and allow_eof:
            return False
        assert data, 'transport EOF before expected TLS evidence'
        assert n.engine_feed_ciphertext(engine, data, len(data), ref(count)) == 0 and count.value == len(data)
    else:
        assert step in (0, 2, 3, 4)
    return True


def exercise(n, engine, sock, version, proto, mode, expected_error):
    step, count = I(), U()
    while True:
        rc = n.engine_handshake_step(engine, ref(step))
        if rc:
            kind, reason, verify, alert = I(), L(), L(), I()
            assert n.engine_last_error(engine, ref(kind), ref(reason), ref(verify), ref(alert)) == 0
            assert mode == 'reject' and kind.value == expected_error and verify.value != 0, (kind.value, verify.value)
            transport(n, engine, sock, 0)  # deliver any pending fatal alert
            return
        transport(n, engine, sock, step.value)
        if step.value == 0:
            break
    assert mode != 'reject', 'accepted an invalid peer'
    actual, reused, pin = I(), I(), L()
    cipher, alpn, csize, asize = C.create_string_buffer(256), C.create_string_buffer(256), U(), U()
    assert n.engine_handshake_info(engine, ref(actual), cipher, len(cipher), ref(csize), alpn, len(alpn),
                                   ref(asize), ref(reused), ref(pin)) == 0
    assert actual.value == version and alpn.raw[:asize.value] == proto.encode() and csize.value > 0
    sent = 0
    while sent < len(PAYLOAD):
        chunk = PAYLOAD[sent:sent + 23]
        assert n.engine_write_plaintext(engine, chunk, len(chunk), ref(count), ref(step)) == 0
        assert count.value <= len(chunk) and (step.value != 0 or count.value > 0)
        sent += count.value; transport(n, engine, sock, step.value)
    data = bytearray(); buf = C.create_string_buffer(53)
    while True:
        assert n.engine_read_plaintext(engine, buf, len(buf), ref(count), ref(step)) == 0
        if step.value == 0:
            assert 0 < count.value <= len(buf)
            data.extend(buf.raw[:count.value]); assert len(data) <= len(PAYLOAD)
        else:
            assert count.value == 0
        if step.value == 3:
            assert mode == 'clean' and data == PAYLOAD[::-1]
            assert n.engine_shutdown_step(engine, ref(step)) == 0 and step.value == 0
            transport(n, engine, sock, 0); return
        if not transport(n, engine, sock, step.value, allow_eof=True):
            assert mode == 'truncated' and step.value == 1 and data == PAYLOAD[::-1]
            return


def run_case(n, work, version, proto, identity, anchor, mode, expected_error=0):
    proc = sp.Popen([sys.executable, str(Path(__file__).resolve()), '--peer', str(version), proto, mode],
                    cwd=work, stdout=sp.PIPE, text=True)
    p, e = U(), U()
    try:
        port = int(proc.stdout.readline()); assert n.provider_create(ref(p)) == 0
        assert n.engine_create(p, 0, version, version, ref(e)) == 0
        der = (work / (anchor + '.der')).read_bytes()
        assert n.engine_add_trust_anchor_der(e, der, len(der)) == 0 and n.engine_enable_peer_verification(e) == 0
        if identity in ('ip', 'wrong-ip'):
            raw = socket.inet_aton(LOOP if identity == 'ip' else '192.0.2.1')
            assert n.engine_set_ip_reference_identity(e, raw, len(raw)) == 0
        else:
            assert n.engine_set_server_name(e, HOST.encode()) == 0
            assert n.engine_set_dns_reference_identity(e, identity.encode()) == 0
        offer = bytes([len(proto)]) + proto.encode(); assert n.engine_set_alpn_protocols(e, offer, len(offer)) == 0
        with socket.create_connection((LOOP, port), timeout=8) as sock:
            exercise(n, e, sock, version, proto, mode, expected_error)
        assert proc.wait(timeout=10) == 0
        print(f'PASS native TLS 1.{version-10} ALPN={proto} identity={identity} anchor={anchor} outcome={mode}', flush=True)
    finally:
        if e.value: n.engine_destroy(e)
        if p.value: n.provider_destroy(p)
        proc.kill(); proc.wait(); proc.stdout.close()


def verify_artifact(delivery, receipt):
    """A receipt must be supplied by the independent publisher, not by the artifact under test."""
    if receipt.resolve(strict=True).is_relative_to(delivery):
        raise ValueError('the trusted SHA256SUMS must be outside the delivery')
    expected = {'lib/liboros_tls_awslc.a', 'include/oros_tls_provider.h', 'build-inputs.txt',
                'licenses/LICENSE', 'licenses/THIRD_PARTY_NOTICES.md', 'licenses/aws-lc/LICENSE', 'licenses/aws-lc/NOTICE'}
    contents = receipt.read_bytes()
    if (delivery / 'SHA256SUMS').read_bytes() != contents:
        raise ValueError('delivery manifest differs from the independent receipt')
    seen = set()
    for line in contents.decode('ascii').splitlines():
        match = re.fullmatch(r'([a-f0-9]{64})  (.+)', line)
        if not match or match[2] not in expected or match[2] in seen:
            raise ValueError('unexpected or repeated receipt entry')
        seen.add(match[2])
        with (delivery / match[2]).open('rb') as member:
            if hashlib.file_digest(member, 'sha256').hexdigest() != match[1]:
                raise ValueError('artifact differs from trusted receipt: ' + match[2])
    entries = tuple(delivery.rglob('*'))
    if (seen != expected or any(p.is_symlink() or not (p.is_file() or p.is_dir()) for p in entries)
            or {str(p.relative_to(delivery)) for p in entries if p.is_file()} != expected | {'SHA256SUMS'}):
        raise ValueError('incomplete or undeclared TLS delivery')


def main():
    if len(sys.argv) == 5 and sys.argv[1] == '--peer':
        peer(int(sys.argv[2]), *sys.argv[3:]); return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('delivery', type=Path)
    parser.add_argument('receipt', type=Path, help='independently retained delivery SHA256SUMS')
    args = parser.parse_args()
    if not __debug__: raise SystemExit('test requires Python assertions')
    delivery = args.delivery.resolve(strict=True)
    verify_artifact(delivery, args.receipt)
    with tempfile.TemporaryDirectory(prefix='oros-tls-peer-') as directory:
        work = Path(directory); material(work)
        exports = work / 'exports'; exports.write_text('{ global: oros_tls_*; local: *; };\n')
        probe = work / 'probe.so'
        sp.run(['cc', '-shared', '-Wl,-z,defs,-Bsymbolic,--version-script=' + str(exports),
                '-Wl,--whole-archive', str(delivery / 'lib/liboros_tls_awslc.a'), '-Wl,--no-whole-archive',
                '-lm', '-ldl', '-lpthread', '-o', str(probe)], check=True)
        checker = Path(__file__).resolve().parents[3] / 'src/providers/tls/native/check_dependencies.sh'
        sp.run(['/bin/bash', str(checker), str(probe)], check=True)
        n = Native(probe)
        for version, proto in [(12, 'http/1.1'), (13, 'h2')]:
            run_case(n, work, version, proto, HOST, 'root', 'clean')
            run_case(n, work, version, proto, 'ip', 'root', 'clean')
            run_case(n, work, version, proto, HOST, 'root', 'truncated')
            run_case(n, work, version, proto, HOST, 'untrusted', 'reject', 5)
            run_case(n, work, version, proto, 'different.example.test', 'root', 'reject', 6)
            run_case(n, work, version, proto, 'wrong-ip', 'root', 'reject', 6)


if __name__ == '__main__':
    main()
