"""Receive an authenticated release using both installed applications; time the actual reconciliation."""
from decimal import Decimal
import json
from pathlib import Path
import subprocess
import sys
from time import perf_counter_ns


def reconcile(output, lane, receipt):
    lines = output.decode('utf-8').splitlines()
    if not lines or lines[-1] != f'trial-{lane}: PASS':
        raise ValueError(f'{lane}: missing final success record')
    facts = {}
    for line in lines[:-1]:
        key, sep, value = line.partition('=')
        if not sep or key in facts:
            raise ValueError(f'{lane}: invalid or duplicate fact: {line!r}')
        facts[key] = value
    arc = receipt['archive']
    expected = {'release.archive.sha256': arc['sha256'], 'release.archive.bytes': arc['bytes'],
                'extract.files': arc['regular_members'], 'release.scenarios.rows': receipt['passed']['daily/scenarios.tsv'],
                'release.matrix.rows': receipt['passed']['daily/matrix.tsv'],
                'release.benchmark.operations': len(receipt['median_ns_per_operation'])}
    for key, number in receipt['median_ns_per_operation'].items():
        expected[f'release.benchmark.{key}.median_ns'] = number
        expected[f'release.benchmark.{key}.batches'] = receipt['benchmark_projection']['batches_per_operation']
    for key, value in expected.items():
        observed = facts[key]
        if (Decimal(observed) != value if key.endswith('.median_ns') else observed != str(value)):
            raise ValueError(f'{lane}: {key}: observed {observed}, receipt declares {value}')
    return facts


def main(delivery, work, archive):
    receipt = json.loads((delivery / 'receipt.json').read_bytes(), parse_float=Decimal)
    args = ['--release', delivery, '--bundle', delivery / 'signoff', '--extract', work / 'extract', '--archive', archive]
    common = None
    with (work / 'workload.tsv').open('x', encoding='utf-8') as timings:
        print('pair\torder\tlane\twall_ns', file=timings)
        for pair in range(4):
            order = ('pure', 'backend') if pair % 2 == 0 else ('backend', 'pure')
            for pos, lane in enumerate(order, 1):
                exe = work / 'build' / lane / 'release/bin/main'
                start = perf_counter_ns()
                output = subprocess.run([exe, *args], stdout=subprocess.PIPE, check=True).stdout
                elapsed = perf_counter_ns() - start
                facts = reconcile(output, lane, receipt)
                if common is None:
                    common = facts
                elif facts != common:
                    raise ValueError(f'{lane}: facts differ from the first process')
                if pair == 0:
                    (work / (lane + '.out')).write_bytes(output)
                print(pair + 1, pos, lane, elapsed, sep='\t', file=timings, flush=True)
    print(f'reconciled facts={len(common)} lanes=2 pairs=4')


if __name__ == '__main__':
    main(*map(Path, sys.argv[1:]))
