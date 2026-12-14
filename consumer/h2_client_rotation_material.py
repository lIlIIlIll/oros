#!/usr/bin/env python3
"""Prepare short-lived client credential material for offline AWS-LC qualification."""
import argparse
from pathlib import Path
import subprocess

from tls_native_interop import material


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('work', type=Path)
    work = parser.parse_args().work
    material(work, include_ip=False)
    for command in (
        ('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1',
         '-subj', '/CN=offline-fixture', '-addext', 'basicConstraints=critical,CA:FALSE',
         '-addext', 'extendedKeyUsage=clientAuth', '-keyout', 'client.key', '-outform', 'DER', '-out', 'client.der'),
        ('pkcs8', '-topk8', '-nocrypt', '-in', 'client.key', '-outform', 'DER', '-out', 'client.pk8'),
    ):
        subprocess.run(['openssl', *command], cwd=work, stdin=subprocess.DEVNULL, check=True)
    (work / 'client.key').unlink()


if __name__ == '__main__':
    main()
