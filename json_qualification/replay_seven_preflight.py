"""Replay upstream's real seven-library correctness phase, not an 11-round timing cohort."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('upstream', 'peers', 'candidate', 'sdk', 'work'):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    runner = args.upstream.resolve() / 'benchmarks/full-seven-library/run_full.py'
    sys.path.insert(0, str(runner.parent))
    original = runpy.run_path(str(runner))
    candidate = args.candidate.resolve()
    probe = candidate / 'qualification_benchmarks'
    executable = probe / 'target/release/unittest_bin/qualification_benchmarks'
    args.work.mkdir(mode=0o700)
    # Same upstream preflight code/report validation. Only the binary selection
    # changes for the installed Oros and its stdx driver compiled in that caller.
    for library in ('yjson', 'stdx_json'):
        _, group, prefix = original['CANGJIE'][library]
        original['CANGJIE'][library] = (str(probe), group, prefix)
        original['CANGJIE_BINARIES'][library] = str(executable)
    env = {**os.environ, 'YJSON_CROSSLANG_CORPUS_DIR': str(candidate / 'corpus'),
           'cjHeapSize': '128MB', 'LC_ALL': 'C'}
    loader = [candidate / 'oros', *sorted((candidate / 'choices').iterdir())]
    env['LD_LIBRARY_PATH'] = ':'.join([*map(str, loader), env.get('LD_LIBRARY_PATH', '')]).rstrip(':')
    cpu = min(os.sched_getaffinity(0))
    original['run_correctness_preflight'](args.peers.resolve(), args.work.resolve(), args.sdk.resolve(), cpu, env)
    reports = args.work / 'preflight'
    if not (reports / 'COMPLETE').is_file() or set(p.name for p in reports.iterdir() if p.is_dir()) != set(original['LIBRARIES']):
        raise ValueError('missing one or more required comparator preflight outcomes')
    sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
    data = {'stage': 'correctness preflight', 'libraries': list(original['LIBRARIES']),
            'upstream_runner': sha(runner), 'candidate_executable': sha(executable),
            'report_files': {p.relative_to(reports).as_posix(): sha(p) for p in sorted(reports.glob('*/report/**/*')) if p.is_file()}}
    (args.work / 'report.json').write_text(json.dumps(data, indent=2) + '\n')
    print('PASS seven-library correctness preflight (no formal timing cohort)')


if __name__ == '__main__':
    main()
