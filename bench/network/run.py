#!/usr/bin/env python3
"""Run on an isolated, NUMA-bound Linux host. Raw records go to stdout."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import socket
import subprocess
from concurrent.futures import ThreadPoolExecutor


def require(ok, message):
    if not ok:
        raise ValueError(message)


def invoke(command, mode, size):
    result = subprocess.run(command, timeout=120, capture_output=True, text=True, check=True)
    if mode == 'operation-context':
        stages = re.findall(r'^M127_PROFILE stage=([\w-]+) iterations=10000 durationNs=(\d+) checksum=(\d+)$',
                            result.stdout, re.M)
        require(len(stages) == len(set(s[0] for s in stages)) == 10, 'missing operation stage')
        return dict(stages=stages)
    label = 'receive' if mode in ('raw', 'direct') else 'tcp-partial' if mode == 'tcp' else 'h1-keep-alive'
    matches = re.findall(rf'^{label}\t{size}\t([1-9]\d*)\t(\d+)$', result.stdout, re.M)
    require(len(matches) == 1, 'missing or duplicate measurement')
    ns, value = map(int, matches[0])
    if label == 'receive':
        require((size + 65535) // 65536 <= value <= size, 'invalid read count')
    else:
        require(value == size * (16256 if mode == 'tcp' else 200), 'invalid checksum')
    return dict(ns=ns, value=value)


def send(listener, size):
    with listener.accept()[0] as client:
        client.settimeout(60)
        block = b'%' * min(size, 65536)
        for _ in range(0, size, len(block)):
            client.sendall(block)
        client.shutdown(socket.SHUT_WR)
        require(client.recv(1) == b'', 'unexpected reply')


def measure(command, mode, size):
    if mode not in ('raw', 'direct'):
        args = {'reference': [], 'oros': ['h1-keep-alive', '2000'], 'tcp': ['tcp-partial', str(size)],
                'operation-context': ['operation-context', '10000']}
        return invoke(command + args[mode], mode, size)
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.settimeout(10)
        listener.bind(('127.0.0.1', 0))
        listener.listen(1)
        sender = pool.submit(send, listener, size)
        row = invoke(command + [mode, str(listener.getsockname()[1]), str(size)], mode, size)
        sender.result()
        return row


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('network', type=Path)
    cli.add_argument('reference', type=Path)
    cli.add_argument('--runtime', type=Path)
    cli.add_argument('--smoke', action='store_true')
    args = cli.parse_args()
    prefix = []
    if args.runtime:
        prefix = [args.runtime / 'ld-linux-x86-64.so.2', '--library-path', args.runtime]
    for name, exe in [('network', args.network), ('reference', args.reference)]:
        with exe.open('rb') as source:
            digest = hashlib.sha256()
            for block in iter(lambda: source.read(1024 * 1024), b''):
                digest.update(block)
        print(json.dumps(dict(binary=name, sha256=digest.hexdigest(), cpus=sorted(os.sched_getaffinity(0)))), flush=True)
    receive = [(('raw', 'direct'), size, 11) for size in (1024, 16384, 65536, 1048576, 104857600)]
    for modes, size, rounds in [*receive, (('reference', 'oros'), 2000, 7), (('tcp',), 256, 7),
                                (('operation-context',), 10000, 7)]:
        for index in range(1 if args.smoke else rounds + 1):
            for mode in modes if index % 2 else reversed(modes):
                exe = args.reference if mode == 'reference' else args.network
                row = measure(prefix + [exe.absolute()], mode, size)
                print(json.dumps(dict(mode=mode, size=size, round=index, **row)), flush=True)
    print(json.dumps(dict(maxChildRSSKiB=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)), flush=True)


if __name__ == '__main__':
    main()
