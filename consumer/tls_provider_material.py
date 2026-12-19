#!/usr/bin/env python3
"""Create test-only TLS material for the example provider qualification.

Writes a self-signed leaf (with SANs) and its PKCS#8 key, a second leaf, and the
leaf's SubjectPublicKeyInfo digest into one caller-selected private directory
outside the repository. Nothing generated here is committed: the example test
reads these files at run time through environment variables, so no private key
or certificate bytes live in the source tree.

Usage: tls_provider_material.py <output-directory>
"""
import argparse
import hashlib
import ipaddress
from pathlib import Path
import shutil
import subprocess as sp
import sys

HOST = 'example.com'
WILDCARD = '*.example.org'
LOOP = str(ipaddress.IPv4Address(0x7f000001))


def openssl(work, *args):
    sp.run(['openssl', *args], cwd=work, stdin=sp.DEVNULL, capture_output=True, check=True, timeout=10)


def fail(message):
    print('tls_provider_material: ' + message, file=sys.stderr)
    raise SystemExit(2)


def leaf(work, name, extra):
    """One self-signed test leaf plus its unencrypted PKCS#8 key."""
    openssl(work, 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
            '-keyout', name + '.key', '-out', name + '.pem', '-subj', '/CN=' + name, '-days', '1',
            '-addext', 'basicConstraints=critical,CA:TRUE',
            '-addext', 'keyUsage=critical,keyCertSign,digitalSignature',
            '-addext', 'subjectAltName=' + extra)
    openssl(work, 'x509', '-in', name + '.pem', '-outform', 'der', '-out', name + '.der')
    openssl(work, 'pkcs8', '-topk8', '-nocrypt', '-in', name + '.key', '-outform', 'DER', '-out', name + '.pk8')
    # The digest is computed by a separate openssl invocation, not by the provider under test.
    public = sp.check_output(['openssl', 'x509', '-in', name + '.pem', '-pubkey', '-noout'],
                             cwd=work, timeout=10)
    spki = sp.check_output(['openssl', 'pkey', '-pubin', '-outform', 'DER'], input=public, cwd=work, timeout=10)
    (work / (name + '.spki')).write_bytes(spki)
    (work / (name + '.spki.sha256')).write_bytes(hashlib.sha256(spki).digest())
    return spki


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    if not shutil.which('openssl'):
        fail('openssl is required to create the test material')
    work = args.output.resolve()
    if work.is_relative_to(Path(__file__).resolve().parents[1]):
        fail('do not create test material inside the repository')
    work.mkdir(parents=True, exist_ok=True, mode=0o700)
    if work.stat().st_mode & 0o077 or any(work.iterdir()):
        fail('the output directory must be private and empty')
    primary = leaf(work, 'leaf', f'DNS:{HOST},DNS:{WILDCARD},IP:{LOOP}')
    leaf(work, 'other', 'DNS:alt.example.com')
    manifest = work / 'SHA256SUMS'
    lines = []
    for entry in sorted(work.iterdir()):
        if entry.name == manifest.name:
            continue
        lines.append(f'{hashlib.sha256(entry.read_bytes()).hexdigest()}  {entry.name}')
    manifest.write_text('\n'.join(lines) + '\n')
    print(f'PASS tls-provider-material leaf-spki-sha256={hashlib.sha256(primary).hexdigest()} '
          f'files={len(lines)}', flush=True)


if __name__ == '__main__':
    main()
