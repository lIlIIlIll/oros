"""Diagnostic only: unchanged Y08 R4 workload, both renderers, two runtime policies."""
import csv
import json
import sys

sys.path.insert(0, '/bench/control')
import runner

runner.gate.check_bundle()
sites = runner.bind_execution()
jobs, fixtures = runner.load_jobs()
renderers = [j for j in jobs['typed-dom'] if j['pair'] == '1' and j['fixture'] == 'small'
             and j['mode'] == 'typed-render']
assert [j['elf'] for j in renderers] == ['typed-base', 'typed-candidate']
end = runner.now() + 300 * runner.SECOND
with (runner.OUT / 'rows.tsv').open('x', buffering=1) as stream:
    writer = csv.writer(stream, delimiter='\t', lineterminator='\n')
    writer.writerow(('pair', 'elf', 'rate', 'observation', 'ns', 'reads', 'gap_ns', 'median_khz'))
    for i in range(32):
        for job in (renderers if i % 2 == 0 else renderers[::-1]):
            for rate in (('default', '262144') if i % 8 < 4 else ('262144', 'default')):
                runner.diagnostic_env = {'cjHeapSize': '128mb'}
                if rate != 'default':
                    runner.diagnostic_env['cjAllocationRate'] = rate
                for full in ((False, True) if i % 4 in (0, 3) else (True, False)):
                    arm = 'full' if full else 'stock'
                    elf = job['elf']
                    path = runner.OUT / f'{i+1:02d}-{elf}-{rate}-{arm}'
                    ns = runner.scope_window(path, job, sites[elf], fixtures['small'], full, end)
                    rec = json.loads((path / 'record.json').read_text())
                    writer.writerow((i+1, elf, rate, arm, ns, rec.get('frequency_count', '-'),
                                     rec.get('frequency_gap_ns', '-'), rec.get('frequency_median_khz', '-')))
runner.gate.check_bundle()
