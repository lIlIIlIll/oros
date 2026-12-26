"""Verify a raw Y08 timing-v3 result archive independently of the acquisition runner.

usage: python3 -B verify.py RESULT_TAR EXEC_SHA CONTROL_ARCHIVE_SHA CONTROL_DIR EXTRACTED_DIR

RESULT_TAR           sealed ustar archive returned by the campaign worker
EXEC_SHA             approved digest of the control manifest (control/SHA256SUMS)
CONTROL_ARCHIVE_SHA  approved digest of the shipped control archive (.tgz)
CONTROL_DIR          extracted control tree holding SHA256SUMS, design.sha256 and reference/
EXTRACTED_DIR        empty destination for a fresh extraction of RESULT_TAR

The verifier never launches a workload process and never invokes the runner. It
re-derives every timing judgement from the raw window directories, the frozen
reference tables and the frozen design, and it accepts a campaign that stopped
at preflight without asking for the formal batch that must not exist.
"""
import csv
from fractions import Fraction
from hashlib import file_digest
import json
import math
from pathlib import Path, PurePosixPath
import re
import struct
import sys
import tarfile

# Under `python3 -I` the script directory is not on sys.path; the verifier still
# resolves its own canonical recovery module and the retained v3 verifier beside it.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import recovery

# The hardened design is pinned here independently of any supplied control tree;
# a hybrid archive cannot substitute the retained v3 design or its own manifest.
HARDENED_DESIGN = '33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee'
DESIGN = HARDENED_DESIGN
WORKLOAD = '6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8'
IMAGE = '5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed'
IMAGE_ID = 'sha256:' + IMAGE
WORKLOAD_MANIFEST = '82ef4c35e32b1a26d42fc20da0f7e41ab1fdb22c75254225320050179c8865cc'
SOURCE_COMMIT = '61e1bf628947ed160dcbb1fabcfb61fad7da3250'
ARCHIVE = '9125201d0978f8ee2c97f1c376477827b616bc69f3159863f4e5c902c0fdbfae'
SDK = '1.3.0-alpha.20261126001016'
MS = 1_000_000

# Frozen reference tables carried by the control bundle. The v3 design reuses
# them unchanged; pinning them keeps a swapped reference out of the gate.
REFERENCE = {
    'value-samples.tsv': 'fdfd8a7320197d9f0f63c8caa2bd87edf948b37efeaa6ae32213ca53659f21a8',
    'typed-dom-samples.tsv': 'a977fff162b186e0bf76ef668fc10436cdfc26c50844b1960f8b589398629cf0',
    'native-samples.tsv': 'e415055e3a205c4b50226f0429ecbd7cc7b0bd8732012d462e7fc9509b3636c2',
    'exact-samples.tsv': '55cb8da09594fbeca005e4a9049345dd82b3015f48897d37a114f1380ba15358',
    'allocation.tsv': '7f3ca4d368e0933acefded2a386fbe4998876c754cf71798b6261d762acee1b7',
}
CONTROL_REQUIRED = ('design.sha256', 'inputs.tsv', 'protocol.md', 'runner.py',
                    'gate.py', 'warm', 'observer', 'clock.so', 'clock-sites.tsv', 'slot.h',
                    'warm.c', 'observer.c', 'clock.c', 'test_synthetic.py')

HOST_KEYS = frozenset(('design-manifest', 'executable-manifest', 'control-archive',
                       'container-image', 'workload-tar', 'container-name'))
SAMPLE_HEADER = ('case', 'mode', 'input_sha256', 'pair', 'position', 'variant', 'repetitions',
                 'nanoseconds', 'input_checksum', 'work_checksum')
ALLOC_HEADER = ('fixture', 'mode', 'baseline_bytes_per_doc', 'candidate_bytes_per_doc',
                'input_checksum', 'work_checksum')
CASE_HEADER = ('surface', 'fixture', 'mode', 'baseline_ns', 'candidate_ns', 'ratio',
               'baseline_cv', 'candidate_cv', 'verdict')
LEDGER_HEADER = ('attempt', 'observations', 'status', 'max_ratio', 'max_cv', 'noisy_cases')
ITEM_HEADER = ('item', 'elf', 'fixture', 'mode', 'ratio', 'status')
FREQ_HEADER = ('tick', 'scheduled_ns', 'read_begin_ns', 'read_end_ns', 'khz')
RECEIPT_KEYS = frozenset(('workload-tar', 'design-manifest', 'control-manifest', 'container-image',
                          'container-context'))
APPROVAL_KEYS = ('design-manifest', 'executable-manifest', 'control-archive',
                 'clock-correctness', 'evidence-custody', 'authorization')

LANES = (('value', 'value', ('parse-memory', 'parse-stream', 'render-memory', 'render-stream')),
         ('typed-dom', 'typed', ('typed-parse', 'typed-render', 'dom-parse', 'dom-render')),
         ('native', 'native', ('custom-parse', 'yyjson-parse')),
         ('exact', 'value', ('parse-exact-memory', 'parse-exact-stream')))
LANE_NAMES = tuple(lane for lane, _, _ in LANES)
BARNS = {lane: binary for lane, binary, _ in LANES}
MODES = {lane: modes for lane, _, modes in LANES}
ELF_NAMES = tuple(f'{binary}-{arm}' for _, binary, _ in LANES for arm in ('base', 'candidate'))

PREFLIGHT_ITEMS = (('value', 'small', 'render-stream', 'baseline'),
                   ('value', 'small', 'render-stream', 'candidate'),
                   ('typed-dom', 'small', 'typed-render', 'baseline'),
                   ('typed-dom', 'small', 'typed-render', 'candidate'),
                   ('native', 'small', 'custom-parse', 'baseline'),
                   ('native', 'small', 'custom-parse', 'candidate'),
                   ('exact', 'exact', 'parse-exact-memory', 'candidate'),
                   ('exact', 'exact', 'parse-exact-stream', 'candidate'))

ENV_ALLOWLIST = {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin',
                 'LC_ALL': 'C',
                 'LD_LIBRARY_PATH': '/bench/bundle/lib',
                 'TMPDIR': '/bench/out/tmp',
                 'TMP': '/bench/out/tmp',
                 'TEMP': '/bench/out/tmp',
                 'cjHeapSize': '128mb'}

ALLOC_ROWS = (('small', 'alloc-memory', '274432', '274432'),
              ('small', 'alloc-stream', '274432', '274432'),
              ('edges', 'alloc-memory', '274432', '274432'),
              ('edges', 'alloc-stream', '274432', '274432'))
ALLOC_BYTES = 274432 * 48

MAX_ATTEMPTS = 5
PHASE_STATES = {'preflight': ('invalid', 'perturbation'),
                'formal': ('pass', 'invalid', 'noisy', 'regression')}
WORKLOAD_EVIDENCE = ('topology.json', 'topology.json.part', 'input-fixtures',
                     'synthetic', 'preflight', 'timing', 'input-verified.tsv',
                     'input-verified.tsv.part')
CAMPAIGN_KEYS = ('phase', 'status', 'detail')
RECORD_KEYS = ('wall_ns', 'prime_idle_ns', 'prime_cpu_ns', 'prime_wall_ns', 'prime_end_ns',
               'exec_mark_ns', 'eof_ns', 'begin_ns', 'end_ns')
RECORD_FREQ_KEYS = ('frequency_indices', 'frequency_count', 'frequency_min_khz',
                    'frequency_median_khz', 'frequency_max_khz', 'frequency_gap_ns')
WINDOW_FILES = frozenset(('request.json', 'slot.bin', 'stdout', 'stderr', 'record.json',
                          'exit.json', 'frequency.tsv', 'frequency.stderr'))
# Interrupted atomic writes leave staging bytes; they are inert evidence, never
# records.
STAGING = frozenset(f'{name}.part' for name in ('exit.json', 'record.json', 'request.json'))
SLOT = struct.Struct('<16Q')
HEX64 = re.compile(r'^[a-f0-9]{64}$')
TICK = re.compile(r'^[0-9]+$')
DURATION = re.compile(r'^[0-9]+$')
DECIMAL = re.compile(r'^-?[0-9]+\.[0-9]+$')


def fail(message):
    raise SystemExit(f'verify: {message}')


def require(condition, message):
    if not condition:
        fail(message)


def container_name(design):
    return recovery.container_name(design)


def digest(path):
    with Path(path).open('rb') as stream:
        return file_digest(stream, 'sha256').hexdigest()


def read_table(path, header):
    path = Path(path)
    with path.open(newline='') as stream:
        rows = csv.reader(stream, delimiter='\t')
        try:
            found = tuple(next(rows))
        except StopIteration:
            fail(f'{path.name}: empty table')
        require(found == header, f'{path.name}: header mismatch {found!r}')
        records = list(rows)
    require(all(len(row) == len(header) for row in records), f'{path.name}: malformed row')
    return records


def parse_uint(text, where):
    require(DURATION.fullmatch(text or '') is not None, f'{where}: not a non-negative integer')
    return int(text)


def parse_ratio(text, where):
    require(DECIMAL.fullmatch(text or '') is not None, f'{where}: not a decimal ratio')
    return Fraction(text)


def elf_name(lane, variant):
    return f'{BARNS[lane]}-{"base" if variant == "baseline" else "candidate"}'


def schedule(lane):
    """The frozen 11-turn rotation; the reference tables must reproduce it exactly."""
    modes = MODES[lane]
    names = ('exact',) if lane == 'exact' else ('small', 'edges')
    cases = [(name, mode) for name in names for mode in modes]
    jobs = []
    for turn in range(11):
        rotation = turn % len(cases)
        traversal = cases[rotation:] + cases[:rotation]
        order = ('candidate',) if lane == 'exact' else ('baseline', 'candidate')
        if turn % 2:
            traversal.reverse()
            order = order[::-1]
        for name, mode in traversal:
            for position, variant in enumerate(order, 1):
                jobs.append({'lane': lane, 'fixture': name, 'mode': mode, 'variant': variant,
                             'pair': str(turn + 1), 'position': str(position),
                             'repetitions': '48', 'elf': elf_name(lane, variant)})
    return jobs


class Archive:
    """Strict extraction: regular files and directories only, normalized metadata."""

    def __init__(self, path):
        self.path = Path(path)
        self.members = {}
        self.digest = None

    def extract(self, destination):
        destination = Path(destination)
        require(not destination.exists() or not any(destination.iterdir()),
                f'{destination}: extraction target is not empty')
        destination.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tarfile.open(self.path, 'r:') as archive:
            root_seen = False
            for member in archive:
                name = member.name
                if name in ('.', './'):
                    require(member.isdir() and not root_seen,
                            f'archive: malformed root member {name!r}')
                    require(not (member.uname or member.gname or member.pax_headers) and
                            member.uid == member.gid == 0 and member.mtime == 0,
                            f'archive: non-normalized root member {name!r}')
                    root_seen = True
                    continue
                relative = name[2:] if name.startswith('./') else name
                require(relative != '' and not relative.startswith('/'),
                        f'archive: absolute or empty member {name!r}')
                parts = PurePosixPath(relative).parts
                require('..' not in parts and '' not in parts,
                        f'archive: unsafe member {name!r}')
                require(not (member.uname or member.gname or member.pax_headers),
                        f'archive: owner or pax metadata on {name!r}')
                require(member.uid == member.gid == 0 and member.mtime == 0,
                        f'archive: non-normalized metadata on {name!r}')
                require(member.isdir() or member.isfile(),
                        f'archive: non-regular member {name!r}')
                key = str(PurePosixPath(relative))
                require(key not in self.members, f'archive: duplicate member {name!r}')
                self.members[key] = 'dir' if member.isdir() else 'file'
                target = destination / key
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True, mode=0o700)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                archive.fileobj.seek(member.offset_data)
                payload = archive.fileobj.read(member.size)
                require(len(payload) == member.size, f'archive: short read for {name!r}')
                with target.open('xb') as stream:
                    stream.write(payload)
        self.digest = digest(self.path)

    def kind(self, key):
        return self.members.get(str(PurePosixPath(key)))


def require_member(archive, key, kind='file'):
    require(archive.kind(key) == kind, f'archive: missing {kind} {key!r}')


def children(archive, prefix):
    base = PurePosixPath(prefix)
    return {PurePosixPath(key).parts[len(base.parts)]
            for key in archive.members
            if len(PurePosixPath(key).parts) > len(base.parts)
            and PurePosixPath(key).parts[:len(base.parts)] == base.parts}


def check_top(archive):
    known = {'input-admitted.tsv', 'input-verified.tsv', 'design-manifest',
             'execution-approval.tsv', 'runner-exit', 'host-launch.json', 'recovery.json',
             'container.json', 'container-started',
             'runner.log', 'campaign.json', 'topology.json', 'preflight', 'synthetic',
             'input-fixtures', 'timing', 'tmp'}
    staging = {'container.json.part', 'container-started.part', 'campaign.json.part',
               'input-verified.tsv.part', 'host-launch.json.part', 'runner-exit.part',
               'topology.json.part'}
    for child in children(archive, '.'):
        require(child in known or (child in staging and archive.kind(child) == 'file'),
                f'archive: unexpected top-level member {child!r}')
    recovered = archive.kind('recovery.json') == 'file'
    if not recovered:
        require_member(archive, 'design-manifest')
        require_member(archive, 'execution-approval.tsv')
    else:
        # A recovered prefix keeps whatever the dead supervisor had written; the
        # recovery record, not a manifest list, is what must always be present.
        for name in ('design-manifest', 'execution-approval.tsv', 'input-admitted.tsv'):
            require(archive.kind(name) in (None, 'file'), f'archive: {name} is not a file')
    for name in ('recovery.json', 'container.json', 'container-started', 'runner-exit',
                 'campaign.json', 'host-launch.json', 'runner.log', 'input-verified.tsv',
                 'topology.json'):
        require(archive.kind(name) in (None, 'file'), f'archive: {name} is not a file')
    for name in ('timing', 'preflight', 'synthetic', 'input-fixtures', 'tmp'):
        require(archive.kind(name) in (None, 'dir'), f'archive: {name} is not a directory')
    if not recovered:
        require_member(archive, 'runner-exit')
        require_member(archive, 'runner.log')
        require_member(archive, 'host-launch.json')
        # A missing campaign.json is the pre-container CLI failure branch; it is
        # admitted only when `check_host_start_failure` proves no run happened.
        require(archive.kind('campaign.json') in (None, 'file'),
                'archive: campaign.json is not a file')


def read_manifest(path):
    rows = []
    for line in Path(path).read_text().splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r'([a-f0-9]{64}) [ *](.+)', line)
        require(match is not None, f'{Path(path).name}: malformed digest line')
        rows.append((match.group(1), match.group(2)))
    require(rows, f'{Path(path).name}: empty manifest')
    return rows


def check_control(control, exec_sha, design_sha):
    control = Path(control)
    require(control.is_dir(), f'{control}: control directory missing')
    manifest = control / 'SHA256SUMS'
    require(manifest.is_file(), 'control: SHA256SUMS missing')
    require(digest(manifest) == exec_sha, 'control: SHA256SUMS is not the approved manifest')
    members = read_manifest(manifest)
    names = [name for _, name in members]
    require(len(set(names)) == len(names), 'control: duplicate manifest entry')
    for checksum, name in members:
        target = control / name
        require(target.is_file(), f'control: manifest member {name!r} missing')
        require(digest(target) == checksum, f'control: digest mismatch for {name!r}')
    for name in CONTROL_REQUIRED:
        require(name in names, f'control: manifest does not cover {name!r}')
    design = control / 'design.sha256'
    require(digest(design) == design_sha, 'control: design.sha256 is not the frozen design')
    for checksum, name in read_manifest(design):
        target = control / name
        require(target.is_file(), f'control: design member {name!r} missing')
        require(digest(target) == checksum, f'control: design member {name!r} changed')
    reference = control / 'reference'
    require(reference.is_dir(), 'control: reference directory missing')
    for name, expected in REFERENCE.items():
        path = reference / name
        require(path.is_file(), f'control: reference/{name} missing')
        require(digest(path) == expected, f'control: reference/{name} is not the frozen table')
    require({path.name for path in reference.iterdir()} == set(REFERENCE),
            'control: unexpected reference members')


def check_inputs(control):
    rows = read_table(Path(control) / 'inputs.tsv', ('scope', 'value', 'source'))
    fields = {}
    for scope, value, _ in rows:
        require(scope not in fields, f'inputs.tsv: duplicate scope {scope!r}')
        fields[scope] = value
    require(fields.get('hardened-design') == 'schema-v1',
            'inputs.tsv: not the hardened successor design')
    for scope, value in (('workload-tar-sha256', WORKLOAD),
                         ('workload-manifest-sha256', WORKLOAD_MANIFEST),
                         ('container-image-id', IMAGE_ID),
                         ('source-commit', SOURCE_COMMIT),
                         ('archive-sha256', ARCHIVE),
                         ('sdk', SDK),
                         ('compiler-target', 'x86_64-unknown-linux-gnu')):
        require(fields.get(scope) == value, f'inputs.tsv: {scope} is not the frozen value')


def check_receipts(root, exec_sha, recovered=None, control_archive=None):
    """Split host admission from the container's own verification record."""
    admitted = Path(root) / 'input-admitted.tsv'
    if recovered is not None and recovered['host-admission'] == 'absent-at-recovery':
        require(not admitted.exists(),
                'input-admitted.tsv: present although recovery records it absent')
        require(not (Path(root) / 'input-verified.tsv').exists(),
                'input-verified.tsv: present without host admission')
        return False
    require(admitted.is_file(), 'input-admitted.tsv: missing; the host never prepared the run')
    rows = read_table(admitted, ('scope', 'value'))
    fields = {}
    for scope, value in rows:
        require(scope not in fields, f'input-admitted.tsv: duplicate {scope!r}')
        fields[scope] = value
    require(frozenset(fields) == HOST_KEYS, 'input-admitted.tsv: unexpected admission rows')
    require(fields['workload-tar'] == WORKLOAD, 'input-admitted.tsv: workload tar')
    require(fields['design-manifest'] == DESIGN, 'input-admitted.tsv: design manifest')
    require(fields['container-image'] == IMAGE_ID, 'input-admitted.tsv: container image')
    require(fields['container-name'] == container_name(DESIGN), 'input-admitted.tsv: container name')
    require(fields['executable-manifest'] == exec_sha,
            'input-admitted.tsv: executable manifest is not the approved one')
    require(fields['control-archive'] == control_archive,
            'input-admitted.tsv: control archive is not the approved one')
    require(digest(Path(root) / 'design-manifest') == DESIGN,
            'design-manifest: not the frozen design manifest')
    verified = Path(root) / 'input-verified.tsv'
    if not verified.is_file():
        return False
    rows = read_table(verified, ('scope', 'value'))
    fields = {}
    for scope, value in rows:
        require(scope not in fields, f'input-verified.tsv: duplicate {scope!r}')
        fields[scope] = value
    require(frozenset(fields) == RECEIPT_KEYS, 'input-verified.tsv: unexpected receipt rows')
    require(fields['workload-tar'] == WORKLOAD, 'input-verified.tsv: workload tar')
    require(fields['design-manifest'] == DESIGN, 'input-verified.tsv: design manifest')
    require(fields['control-manifest'] == exec_sha, 'input-verified.tsv: control manifest')
    require(fields['container-image'] == IMAGE_ID, 'input-verified.tsv: container image')
    facts = Path(root) / 'container.json'
    require(facts.is_file(), 'input-verified.tsv: written without container facts')
    require(fields['container-context'] == digest(facts),
            'input-verified.tsv: container context does not match container.json')
    return True


def check_container(root, verified, recovered=None, interrupted=False):
    """Container lifecycle facts, including interrupted admission.

    The start marker is committed after `container.json`; a kill in between leaves
    truthful admitted facts without the marker. That prefix is preserved as
    interrupted evidence rather than rejected, and never as a completed run.
    """
    facts_path = Path(root) / 'container.json'
    started = Path(root) / 'container-started'
    if not facts_path.is_file():
        require(not started.exists(), 'container-started: recorded without container facts')
        return None
    try:
        facts = json.loads(facts_path.read_text())
    except ValueError as error:
        fail(f'container.json: unreadable ({error})')
    require(isinstance(facts, dict), 'container.json: not an object')
    require(facts.get('schema') == 'oros-y08-timing-hardened-container-v1',
            'container.json: schema mismatch')
    require(facts.get('environment') == 'canonical', 'container.json: environment is not canonical')
    admitted = facts.get('admitted')
    require(isinstance(admitted, bool), 'container.json: admission flag is not boolean')

    # The producer derives `read_only` from the observed mount options, so the
    # verifier accepts exactly that predicate: a refusal is legitimate only when
    # some predicate actually failed, and admission only when all held.
    mounts = facts.get('mounts')
    expected_mounts = ('/bench/control', '/bench/bundle', '/bench/approval.tsv')
    require(isinstance(mounts, dict) and set(mounts) <= set(expected_mounts),
            'container.json: unknown mount')
    require(type(facts.get('containerenv')) is bool, 'container.json: malformed runtime flag')
    for target, entry in mounts.items():
        require(isinstance(entry, dict) and entry.get('mounted') is True and
                type(entry.get('read_only')) is bool, f'container.json: malformed {target} mount')
        options = entry.get('options')
        require(isinstance(options, list) and all(isinstance(x, str) for x in options),
                f'container.json: malformed {target} options')
        require(entry['read_only'] == ('ro' in options),
                f'container.json: {target} read-only flag disagrees with its options')
    require(isinstance(facts.get('detail'), str) and facts['detail'].strip(),
            'container.json: empty detail')
    refusal = None
    if not facts['containerenv']:
        refusal = 'container runtime evidence missing'
    elif set(mounts) != set(expected_mounts):
        refusal = 'container mount inventory'
    else:
        writable = next((target for target in expected_mounts if not mounts[target]['read_only']), None)
        if writable is not None:
            refusal = f'{writable} is not mounted read-only in the container'
    require(admitted == (refusal is None),
            'container.json: admission disagrees with observed predicates')
    if refusal is not None:
        require(facts['detail'] == refusal, 'container.json: refusal detail disagrees with observed predicates')
    if started.exists():
        require(admitted and started.is_file() and started.read_text() == 'admitted\n',
                'container-started: invalid admission marker')
    else:
        require(not admitted or interrupted, 'container.json: admission without the container marker')
    require(not verified or (admitted and started.is_file()),
            'container.json: verified receipt without completed admission')
    return facts


def check_admission_binding(root, facts, campaign):
    if not (root / 'container-started').is_file():
        for name in WORKLOAD_EVIDENCE:
            require(not (root / name).exists(), f'{name}: exists without committed container admission')
        require(campaign is None or (campaign['phase'], campaign['status']) == ('preflight', 'invalid'),
                'campaign.json: verdict requires committed container admission')
    if facts is not None and not facts['admitted'] and campaign is not None:
        require(campaign == {'phase': 'preflight', 'status': 'invalid', 'detail': facts['detail']},
                'campaign.json: verdict disagrees with container admission refusal')


def check_preflight_ledger_boundary(root):
    preflight = root / 'preflight'
    if preflight.exists():
        require(preflight.is_dir(), 'preflight: not an evidence directory')
        require((preflight / 'items.tsv').is_file() or not any(preflight.iterdir()),
                'preflight: item started before its ledger')


def check_host_launch(root, recovered):
    path = Path(root) / 'host-launch.json'
    if recovered is not None and recovered['host-launch'] == 'absent-at-recovery':
        require(not path.exists(),
                'host-launch.json: present although recovery records it absent')
        return None
    require(path.is_file(), 'host-launch.json: missing; the host never recorded the launch')
    try:
        record = json.loads(path.read_text())
    except ValueError as error:
        fail(f'host-launch.json: unreadable ({error})')
    require(isinstance(record, dict), 'host-launch.json: not an object')
    require(set(record) == {'schema', 'podman-exit', 'container-name', 'container-started'},
            'host-launch.json: unexpected keys')
    require(record['schema'] == 'oros-y08-timing-hardened-host-launch-v1',
            'host-launch.json: schema mismatch')
    require(record['container-name'] == container_name(DESIGN), 'host-launch.json: container name')
    exit_code = record['podman-exit']
    require(isinstance(exit_code, int) and not isinstance(exit_code, bool) and 0 <= exit_code <= 255,
            'host-launch.json: malformed podman exit')
    require(type(record['container-started']) is bool, 'host-launch.json: bad started flag')
    # This records what the host saw when the foreground client returned. A
    # false snapshot may precede the marker a still-running container commits.
    require(not record['container-started'] or (Path(root) / 'container-started').is_file(),
            'host-launch.json: observed container marker is missing from the sealed prefix')
    return record


def check_recovery(root, exec_sha):
    """Validate a recovered failure prefix and refuse any replay-shaped record."""
    path = Path(root) / 'recovery.json'
    if not path.is_file():
        return None
    text = path.read_text()
    try:
        record = recovery.parse(text, DESIGN)
    except ValueError as error:
        fail(f'recovery.json: {error}')
    require(record['container'] == container_name(DESIGN), 'recovery.json: container mismatch')
    # A retained runner verdict is truthful evidence of what the container
    # concluded; it never overrides the host's recovered-failure classification.
    campaign = Path(root) / 'campaign.json'
    if campaign.is_file():
        try:
            claimed = json.loads(campaign.read_text())
        except ValueError as error:
            fail(f'recovery.json: campaign.json unreadable ({error})')
        require(isinstance(claimed, dict) and set(claimed) == set(CAMPAIGN_KEYS),
                'recovery.json: malformed retained campaign.json')
    admission = record['host-admission']
    admitted = Path(root) / 'input-admitted.tsv'
    require((admission == 'present') == admitted.is_file(),
            'recovery.json: host admission state disagrees with the archive')
    launch = record['host-launch']
    launched = Path(root) / 'host-launch.json'
    require((launch == 'present') == launched.is_file(),
            'recovery.json: host launch state disagrees with the archive')
    for name in ('execution-complete',):
        require(not (Path(root) / name).exists(), f'recovery.json: {name} also exists')
    # The attestation must match the exit file the dead supervisor left, if any.
    exit_path = Path(root) / 'runner-exit'
    attested = record['runner-exit']
    if exit_path.is_file():
        text = exit_path.read_text()
        require(re.fullmatch(r'[0-9]{1,3}\n', text) is not None,
                'recovery.json: archived runner-exit is malformed')
        require(attested != 'absent' and int(attested) == int(text),
                'recovery.json: attested runner-exit disagrees with the archive')
    else:
        require(attested == 'absent',
                'recovery.json: attested runner-exit without an archived exit file')
    return record


def check_approval(root, exec_sha, control_sha):
    """The external clock/custody approval sidecar the host copies in verbatim."""
    path = Path(root) / 'execution-approval.tsv'
    rows = read_table(path, ('scope', 'value'))
    require(len(rows) == len(APPROVAL_KEYS), 'execution-approval.tsv: wrong row count')
    require(tuple(scope for scope, _ in rows) == APPROVAL_KEYS,
            'execution-approval.tsv: scopes are not in the frozen order')
    fields = dict(rows)
    require(fields['design-manifest'] == DESIGN,
            'execution-approval.tsv: does not bind the frozen design')
    require(fields['executable-manifest'] == exec_sha,
            'execution-approval.tsv: does not bind the approved executable manifest')
    require(fields['control-archive'] == control_sha,
            'execution-approval.tsv: does not bind the control archive')
    require(fields['clock-correctness'] == 'approved',
            'execution-approval.tsv: clock correctness is not approved')
    require(fields['evidence-custody'] == 'approved',
            'execution-approval.tsv: evidence custody is not approved')
    require(fields['authorization'] == 'preflight-then-formal',
            'execution-approval.tsv: authorization is not preflight-then-formal')


def check_topology(root, campaign):

    path = root / 'topology.json'
    if not path.is_file():
        require(campaign['status'] == 'invalid',
                'topology.json: missing outside a terminal invalid')
        return None
    try:
        topology = json.loads(path.read_text())
    except ValueError as error:
        fail(f'topology.json: unreadable ({error})')
    require(set(topology) == {'36', '37'}, 'topology.json: unexpected CPU set')
    for cpu in ('36', '37'):
        entry = topology[cpu]
        require(set(entry) == {'siblings', 'policy', 'related_cpus'},
                f'topology.json: malformed CPU {cpu} record')
    require(topology['36']['siblings'] == '36,84', 'topology.json: CPU 36 sibling map')
    require(topology['37']['siblings'] == '37,85', 'topology.json: CPU 37 is not an independent core')
    for cpu in ('36', '37'):
        entry = topology[cpu]
        require(isinstance(entry['policy'], str) and entry['policy'].strip(),
                f'topology.json: missing CPUFreq policy for CPU {cpu}')
        related = entry['related_cpus']
        require(isinstance(related, str) and related.split(),
                f'topology.json: missing related_cpus for CPU {cpu}')
        require(cpu in related.split(), f'topology.json: CPU {cpu} is not in its related_cpus')
    return topology


def check_campaign(root):
    path = root / 'campaign.json'
    require(path.is_file(), 'campaign.json: missing; runner never reached a verdict')
    try:
        campaign = json.loads(path.read_text())
    except ValueError as error:
        fail(f'campaign.json: unreadable ({error})')
    require(isinstance(campaign, dict), 'campaign.json: not an object')
    require(set(campaign) == set(CAMPAIGN_KEYS), 'campaign.json: unexpected keys')
    phase = campaign['phase']
    require(type(phase) is str and phase in PHASE_STATES, 'campaign.json: bad phase')
    require(campaign['status'] in PHASE_STATES[phase],
            f'campaign.json: bad status for {phase} phase')
    require(isinstance(campaign['detail'], str) and campaign['detail'].strip(),
            'campaign.json: empty detail')
    return campaign


def check_runner_exit(root, campaign):
    text = (root / 'runner-exit').read_text()
    require(re.fullmatch(r'[0-9]{1,3}\n', text) is not None, 'runner-exit: malformed')
    code = int(text)
    require(code == (0 if campaign['status'] == 'pass' else 2),
            'runner-exit: does not agree with campaign.json')
    return code


def host_outcome(root, launch):
    if launch is None:
        return 'normal'
    code = launch['podman-exit']
    if code == 0 or (code == 2 and (root / 'campaign.json').is_file()):
        return 'normal'
    # These codes are reserved for Podman startup failures. An admission
    # marker proves Python ran, but its absence alone proves nothing.
    if code in (125, 126, 127) and not launch['container-started']:
        return 'precontainer'
    return 'poststart'


def check_host_exit(root, launch):
    path = root / 'runner-exit'
    if launch is not None and path.is_file():
        text = path.read_text()
        require(re.fullmatch(r'[0-9]{1,3}\n', text) is not None,
                'runner-exit: malformed')
        require(int(text) == launch['podman-exit'],
                'host-launch.json: podman exit disagrees with runner-exit')


def check_host_start_failure(root, launch):
    """A recorded pre-container CLI failure: nonzero host exit, no container run."""
    root = Path(root)
    require(launch is not None, 'host start failure: no host launch record')
    require(launch['podman-exit'] != 0, 'host start failure: podman exit is zero')
    require(launch['container-started'] is False,
            'host start failure: the container was reported started')
    for name in (*WORKLOAD_EVIDENCE, 'container.json', 'container-started',
                 'campaign.json', 'container.json.part', 'container-started.part',
                 'campaign.json.part'):
        require(not (root / name).exists(),
                f'host start failure: {name} exists without a container run')




def check_clock_sites(control):
    rows = read_table(Path(control) / 'clock-sites.tsv', ('elf', 'sha256', 'begin_pc', 'end_pc'))
    require(len(rows) == 6, 'clock-sites.tsv: expected six ELF entries')
    sites = {}
    for elf, sha, begin, end in rows:
        require(elf not in sites, f'clock-sites.tsv: duplicate {elf!r}')
        require(HEX64.fullmatch(sha) is not None, f'clock-sites.tsv: bad digest for {elf!r}')
        require(re.fullmatch(r'[0-9a-f]+', begin) and re.fullmatch(r'[0-9a-f]+', end),
                f'clock-sites.tsv: bad address for {elf!r}')
        require(int(begin, 16) <= int(end, 16), f'clock-sites.tsv: reversed range for {elf!r}')
        sites[elf] = (int(begin, 16), int(end, 16))
    require(set(sites) == set(ELF_NAMES), 'clock-sites.tsv: ELF inventory')
    return sites


def expected_fixtures(reference):
    expected = {}
    for lane in LANE_NAMES:
        for row in read_table(Path(reference) / f'{lane}-samples.tsv', SAMPLE_HEADER):
            name, sha = row[0], row[2]
            require(expected.setdefault(name, sha) == sha,
                    f'{lane}-samples.tsv: conflicting digest for {name}')
    return expected


def check_fixtures(root, reference, campaign, *, partial=False):
    required = campaign['phase'] == 'formal'
    expected = expected_fixtures(reference)
    present = (Path(root) / 'input-fixtures').is_dir()
    if not present:
        require(partial or (not required and campaign['status'] == 'invalid'),
                'input-fixtures: missing; a formal phase needs the pinned fixtures')
        return expected if partial else {}
    directory = Path(root) / 'input-fixtures'
    actual = {path.name for path in directory.iterdir()}
    names = {f'{name}.json' for name in expected}
    allowed = names | {f'{name}.part' for name in names} if partial else names
    require(actual <= allowed if partial else actual == names,
            'input-fixtures: unexpected members')
    for name, sha in expected.items():
        path = directory / f'{name}.json'
        if path.name in actual:
            require(path.is_file() and digest(path) == sha,
                    f'input-fixtures/{name}.json: differs from the frozen reference input')
        staged = path.with_suffix('.json.part')
        if staged.name in actual:
            require(staged.is_file(), f'input-fixtures/{staged.name}: not a file')
    return expected


def bind_reference(reference, fixtures):
    tables = {}
    for lane in LANE_NAMES:
        rows = read_table(Path(reference) / f'{lane}-samples.tsv', SAMPLE_HEADER)
        jobs = schedule(lane)
        require(len(rows) == len(jobs),
                f'{lane}-samples.tsv: {len(rows)} rows, frozen schedule has {len(jobs)}')
        guards = {}
        for row, job in zip(rows, jobs, strict=True):
            name, mode, sha, pair, position, variant, repetitions, _, guard, work = row
            require((name, mode, pair, position, variant, repetitions) ==
                    (job['fixture'], job['mode'], job['pair'], job['position'],
                     job['variant'], job['repetitions']),
                    f'{lane}-samples.tsv: schedule mismatch at {name}/{mode}/{pair}')
            require(sha == fixtures[name],
                    f'{lane}-samples.tsv: {name} digest differs from input-fixtures')
            require(guards.setdefault((name, mode), (guard, work)) == (guard, work),
                    f'{lane}-samples.tsv: unstable guard for {name}/{mode}')
            job.update(input_sha256=sha, input_checksum=guard, work_checksum=work)
        tables[lane] = jobs
    return tables


def expected_argv(job):
    return [f'/bench/bundle/bin/{job["elf"]}', job['mode'],
            f'/bench/control/fixtures/{job["fixture"]}.json', '48']


def check_request(path, job, instrumented):
    try:
        request = json.loads(Path(path).read_text())
    except ValueError as error:
        fail(f'{Path(path).parent.name}/request.json: unreadable ({error})')
    require(isinstance(request, dict), f'{Path(path).parent.name}/request.json: not an object')
    for key, value in (('lane', job['lane']), ('fixture', job['fixture']),
                       ('mode', job['mode']), ('variant', job['variant']),
                       ('input_sha256', job['input_sha256']),
                       ('input_checksum', job['input_checksum']),
                       ('work_checksum', job['work_checksum']), ('elf', job['elf']),
                       ('pair', job['pair']), ('position', job['position'])):
        require(request.get(key) == value, f'{Path(path).parent.name}/request.json: {key} mismatch')
    require(request.get('instrumented') is instrumented,
            f'{Path(path).parent.name}/request.json: instrumented flag mismatch')
    require(isinstance(request['elf'], str) and '/' not in request['elf'],
            f'{Path(path).parent.name}/request.json: ELF is not a bare name')
    expected = dict(ENV_ALLOWLIST)
    if instrumented:
        expected['LD_PRELOAD'] = '/bench/control/clock.so'
    require(request.get('env') == expected,
            f'{Path(path).parent.name}/request.json: launch environment is not the allowlist')
    require(request.get('argv') == expected_argv(job),
            f'{Path(path).parent.name}/request.json: argv differs from the frozen identity')
    return request


def median_of(values):
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[middle]
    total = ordered[middle - 1] + ordered[middle]
    return total // 2 if total % 2 == 0 else total / 2


def read_frequency(path, begin, end):
    path = Path(path)
    with path.open(newline='') as stream:
        table = csv.reader(stream, delimiter='\t')
        try:
            header = tuple(next(table))
        except StopIteration:
            fail(f'{path.parent.name}: empty frequency stream')
        require(header == FREQ_HEADER, f'{path.parent.name}: frequency header mismatch')
        reads = []
        previous = 0
        origin = None
        for index, row in enumerate(table):
            require(len(row) == 5, f'{path.parent.name}: malformed frequency row')
            require(TICK.fullmatch(row[0]) is not None and int(row[0]) == index,
                    f'{path.parent.name}: tick sequence')
            scheduled = parse_uint(row[1], f'{path.parent.name}: scheduled_ns')
            if origin is None:
                origin = scheduled
            require(scheduled == origin + index * MS, f'{path.parent.name}: tick schedule')
            if row[4] == 'skip':
                require(row[2:4] == ['-', '-'], f'{path.parent.name}: skip row carries an interval')
                continue
            a = parse_uint(row[2], f'{path.parent.name}: read_begin_ns')
            b = parse_uint(row[3], f'{path.parent.name}: read_end_ns')
            require(scheduled <= a <= b and previous <= a,
                    f'{path.parent.name}: frequency read ordering')
            previous = b
            if row[4] == 'error':
                continue
            khz = parse_uint(row[4], f'{path.parent.name}: khz')
            require(khz > 0, f'{path.parent.name}: non-positive frequency')
            if begin <= a and b <= end and b - a <= MS // 2:
                reads.append((index, a, b, khz))
    require(len(reads) >= 2, f'{path.parent.name}: fewer than two covering reads')
    gaps = [reads[0][2] - begin, end - reads[-1][1]]
    gaps.extend(current[2] - prior[1] for prior, current in zip(reads, reads[1:]))
    gap = max(gaps)
    require(gap <= 3 * MS, f'{path.parent.name}: frequency gap exceeds 3 ms')
    values = [read[3] for read in reads]
    return {'frequency_indices': [read[0] for read in reads],
            'frequency_count': len(values),
            'frequency_min_khz': min(values),
            'frequency_median_khz': median_of(values),
            'frequency_max_khz': max(values),
            'frequency_gap_ns': gap}


def check_record(path, duration, instrumented):
    window = Path(path).parent.name
    try:
        record = json.loads(Path(path).read_text())
    except ValueError as error:
        fail(f'{window}/record.json: unreadable ({error})')
    require(isinstance(record, dict), f'{window}/record.json: not an object')
    wanted = set(RECORD_KEYS) | (set(RECORD_FREQ_KEYS) if instrumented else set())
    require(set(record) == wanted, f'{window}/record.json: unexpected keys')
    require(record['wall_ns'] == duration, f'{window}/record.json: wall_ns differs from stdout')
    for key in ('prime_idle_ns', 'prime_cpu_ns', 'prime_wall_ns', 'prime_end_ns',
                'exec_mark_ns', 'eof_ns'):
        require(isinstance(record[key], int) and not isinstance(record[key], bool),
                f'{window}/record.json: {key} is not an integer')
    require(40 * MS <= record['prime_idle_ns'] <= 45 * MS,
            f'{window}: idle priming outside 40-45 ms')
    require(40 * MS <= record['prime_cpu_ns'] <= 41 * MS,
            f'{window}: CPU priming outside 40-41 ms')
    require(record['prime_cpu_ns'] <= record['prime_wall_ns'] <= 60 * MS,
            f'{window}: priming wall time outside its bound')
    require(record['prime_end_ns'] > 0 and record['prime_end_ns'] <= record['exec_mark_ns'],
            f'{window}: exec mark precedes the priming end')
    require(record['exec_mark_ns'] <= record['eof_ns'],
            f'{window}: exec witness precedes the exec mark')
    require(record['exec_mark_ns'] - record['prime_end_ns'] <= 2 * MS,
            f'{window}: exec mark more than 2 ms after priming')
    require(record['eof_ns'] - record['prime_end_ns'] <= 5 * MS,
            f'{window}: exec witness more than 5 ms after priming')
    if instrumented:
        require(isinstance(record['begin_ns'], int) and isinstance(record['end_ns'], int),
                f'{window}: instrumented record lacks boundaries')
        require(record['exec_mark_ns'] <= record['begin_ns'] < record['end_ns'],
                f'{window}: clock boundaries outside the window')
        require(record['end_ns'] - record['begin_ns'] == duration,
                f'{window}: clock span differs from the reported duration')
        indices = record['frequency_indices']
        require(isinstance(indices, list) and indices == sorted(set(indices)),
                f'{window}: frequency indices are not strictly increasing')
        require(record['frequency_count'] == len(indices),
                f'{window}: frequency_count disagrees with the index list')
        require(record['frequency_gap_ns'] <= 3 * MS, f'{window}: frequency gap exceeds 3 ms')
        require(record['frequency_min_khz'] <= record['frequency_median_khz'] <=
                record['frequency_max_khz'], f'{window}: frequency summary order')
    else:
        for key in ('begin_ns', 'end_ns'):
            require(record[key] is None, f'{window}: stock arm recorded {key}')
    return record


def check_window(directory, job, instrumented, sites):
    """Validate one complete window and return its measured duration."""
    directory = Path(directory)
    window = directory.name
    present = {path.name for path in directory.iterdir()}
    require(present <= WINDOW_FILES | STAGING,
            f'{window}: unexpected entries {sorted(present - WINDOW_FILES - STAGING)}')
    for name in ('request.json', 'slot.bin', 'stdout', 'stderr'):
        require((directory / name).is_file(), f'{window}/{name}: missing')
    request = check_request(directory / 'request.json', job, instrumented)

    payload = (directory / 'slot.bin').read_bytes()
    require(len(payload) == SLOT.size, f'{window}/slot.bin: wrong size')
    (first, second, idle_start, idle_end, spin_start, spin_end, cpu_start, cpu_end,
     mark, primer_bound, child_bound, hits, begin, end, begin_pc, end_pc) = SLOT.unpack(payload)
    require((first, second) == sites[job['elf']],
            f'{window}/slot.bin: wrong clock return sites')
    require(primer_bound == 1 and idle_start > 0, f'{window}/slot.bin: priming was not bound')
    require(idle_start < idle_end <= spin_start < spin_end <= mark,
            f'{window}/slot.bin: priming or handoff order')
    require(40 * MS <= idle_end - idle_start <= 45 * MS,
            f'{window}/slot.bin: idle priming outside 40-45 ms')
    require(40 * MS <= cpu_end - cpu_start <= 41 * MS,
            f'{window}/slot.bin: CPU priming outside 40-41 ms')
    require(cpu_end - cpu_start <= spin_end - spin_start <= 60 * MS,
            f'{window}/slot.bin: priming wall time outside its bound')
    require(mark - spin_end <= 2 * MS, f'{window}/slot.bin: exec mark more than 2 ms late')

    text = (directory / 'stdout').read_text()
    fields = text.strip().split('\t')
    require(len(fields) == 5, f'{window}/stdout: expected five fields')
    tag, count, duration_text, input_checksum, work_checksum = fields
    require(tag == request['mode'], f'{window}/stdout: mode mismatch')
    require(count == '48', f'{window}/stdout: repetitions are not 48')
    duration = parse_uint(duration_text, f'{window}/stdout: duration')
    require(duration > 0, f'{window}/stdout: non-positive duration')
    require(input_checksum == request['input_checksum'],
            f'{window}/stdout: input checksum mismatch')
    require(work_checksum == request['work_checksum'],
            f'{window}/stdout: work checksum mismatch')

    record = check_record(directory / 'record.json', duration, instrumented)
    require(record['prime_idle_ns'] == idle_end - idle_start,
            f'{window}: idle priming disagrees with slot.bin')
    require(record['prime_cpu_ns'] == cpu_end - cpu_start,
            f'{window}: CPU priming disagrees with slot.bin')
    require(record['prime_wall_ns'] == spin_end - spin_start,
            f'{window}: priming wall time disagrees with slot.bin')
    require(record['prime_end_ns'] == spin_end, f'{window}: priming end disagrees with slot.bin')
    require(record['exec_mark_ns'] == mark, f'{window}: exec mark disagrees with slot.bin')

    exit_path = directory / 'exit.json'
    require(exit_path.is_file(), f'{window}/exit.json: missing on a complete window')
    try:
        exit_record = json.loads(exit_path.read_text())
    except ValueError as error:
        fail(f'{window}/exit.json: unreadable ({error})')
    require(isinstance(exit_record, dict) and set(exit_record) == {'status', 'eof_ns', 'reap_ns'},
            f'{window}/exit.json: unexpected keys')
    require(exit_record['status'] == 0, f'{window}/exit.json: benchmark child did not exit 0')
    require(exit_record['eof_ns'] == record['eof_ns'],
            f'{window}/exit.json: exec witness disagrees with record.json')
    reap = exit_record['reap_ns']
    require(isinstance(reap, int) and not isinstance(reap, bool) and reap >= record['eof_ns'],
            f'{window}/exit.json: post-exit witness precedes the exec witness')
    if instrumented:
        # The handoff EOF is at exec, before the measured clock begin; the
        # post-exit witness therefore cannot precede the measured end.
        require(reap >= record['end_ns'],
                f'{window}/exit.json: post-exit witness precedes the measured end')
    else:
        require(reap >= record['exec_mark_ns'],
                f'{window}/exit.json: post-exit witness precedes the exec mark')

    if instrumented:
        require(child_bound == 1, f'{window}/slot.bin: child binding was not confirmed')
        require(hits == 2, f'{window}/slot.bin: expected exactly two clock hits')
        require((begin_pc, end_pc) == sites[job['elf']],
                f'{window}/slot.bin: clock return points differ from the frozen table')
        require(begin == record['begin_ns'] and end == record['end_ns'],
                f'{window}/slot.bin: boundaries disagree with record.json')
        require((directory / 'frequency.tsv').is_file(), f'{window}/frequency.tsv: missing')
        derived = read_frequency(directory / 'frequency.tsv', record['begin_ns'], record['end_ns'])
        for key in RECORD_FREQ_KEYS:
            require(record[key] == derived[key],
                    f'{window}: {key} disagrees with the raw frequency stream')
    else:
        require(not any((hits, begin, end, child_bound, begin_pc, end_pc)),
                f'{window}/slot.bin: stock arm recorded clock boundaries')
        require(not (directory / 'frequency.tsv').exists(),
                f'{window}/frequency.tsv: present on the stock arm')
    return duration


def read_window_duration(directory):
    fields = (Path(directory) / 'stdout').read_text().strip().split('\t')
    require(len(fields) == 5, f'{Path(directory).name}/stdout: expected five fields')
    return parse_uint(fields[2], f'{Path(directory).name}/stdout: duration')


def check_partial_window(directory, job, instrumented, sites):
    """A window the runner stopped on: keep what exists, demand internal consistency."""
    directory = Path(directory)
    request = directory / 'request.json'
    if (directory / 'record.json').is_file():
        check_window(directory, job, instrumented, sites)
    else:
        if request.is_file():
            check_request(request, job, instrumented)
        present = {path.name for path in directory.iterdir()}
        require(present <= WINDOW_FILES | STAGING,
                f'{directory.name}: unexpected entries {sorted(present - WINDOW_FILES - STAGING)}')


def middle_pair(values):
    ordered = sorted(Fraction(value) for value in values)
    require(len(ordered) == 8, 'preflight: median pair needs eight windows')
    return ordered[3] + ordered[4]


def preflight_job(tables, lane, fixture, mode, variant):
    for job in tables[lane]:
        if (job['fixture'], job['mode'], job['variant']) == (fixture, mode, variant):
            return job
    fail(f'preflight: no scheduled job for {lane}/{fixture}/{mode}/{variant}')


def check_preflight_item(item_root, job, sites, expect_ratio):
    """Sixteen ordered windows of one item, or an honest partial when it stopped."""
    item_root = Path(item_root)
    require({path.name for path in item_root.iterdir()} <=
            {f'{index:02d}' for index in range(1, 17)},
            f'preflight: unexpected entries in {item_root.name}')
    windows = sorted(path.name for path in item_root.iterdir())
    require(windows == [f'{index:02d}' for index in range(1, len(windows) + 1)],
            f'preflight: window numbering in {item_root.name}')
    complete = [name for name in windows if (item_root / name / 'record.json').is_file()]
    if expect_ratio:
        require(len(windows) == 16 and len(complete) == 16,
                f'preflight: item {item_root.name} is incomplete but claims a ratio')
    elif complete != windows[:len(complete)]:
        fail(f'preflight: item {item_root.name} has a gap before its stop')
    elif len(complete) < len(windows) and len(windows) - len(complete) != 1:
        fail(f'preflight: item {item_root.name} stopped with more than one incomplete window')
    for name in windows:
        index = int(name)
        window = item_root / name
        if name in complete:
            check_window(window, job, index % 4 in (2, 3), sites)
        else:
            require(not expect_ratio and name == windows[-1],
                    f'preflight: item {item_root.name}/{name} lacks record.json')
            check_partial_window(window, job, index % 4 in (2, 3), sites)
    if not expect_ratio:
        return None
    durations = {False: [], True: []}
    for index in range(1, 17):
        window = item_root / f'{index:02d}'
        durations[index % 4 in (2, 3)].append(read_window_duration(window))
    return Fraction(middle_pair(durations[True]), middle_pair(durations[False]))


def check_preflight(root, tables, sites, campaign, incomplete):
    preflight = Path(root) / 'preflight'
    if campaign['phase'] == 'preflight':
        require(not (Path(root) / 'timing').exists(),
                'timing: a formal batch exists after the preflight stopped')
    if not preflight.is_dir():
        require(incomplete and campaign['phase'] == 'preflight',
                'preflight: missing; a formal phase needs the eight adjudicated items')
        return
    require({path.name for path in preflight.iterdir()} <=
            {'items.tsv'} | {f'{index:02d}' for index in range(1, 9)},
            'preflight: unexpected entries')
    items = preflight / 'items.tsv'
    if not items.is_file():
        require(incomplete and campaign['phase'] == 'preflight',
                'preflight: items.tsv missing; a formal phase needs its item ledger')
        return
    rows = read_table(items, ITEM_HEADER)
    require(len(rows) <= len(PREFLIGHT_ITEMS), 'preflight: more than eight recorded items')
    # Every item window is on the same monotonic stream in acquisition order.
    check_chronology(collect_preflight_chronology(root))
    terminal_invalid = False
    for index, row in enumerate(rows, 1):
        item, elf, fixture, mode, ratio_text, status = row
        require(item == str(index), f'preflight: item {index} numbering mismatch')
        lane, want_fixture, want_mode, variant = PREFLIGHT_ITEMS[index - 1]
        job = preflight_job(tables, lane, want_fixture, want_mode, variant)
        require((elf, fixture, mode) == (job['elf'], job['fixture'], job['mode']),
                f'preflight: item {index} identity mismatch')
        item_root = preflight / f'{index:02d}'
        require(item_root.is_dir(), f'preflight: item {index} directory missing')
        if status == 'invalid':
            require(index == len(rows) and campaign['status'] == 'invalid',
                    f'preflight: item {index} is invalid outside a terminal stop')
            require(ratio_text == '-', f'preflight: invalid item {index} reports a ratio')
            check_preflight_item(item_root, job, sites, expect_ratio=False)
            terminal_invalid = True
            break
        require(status in ('pass', 'perturbation'),
                f'preflight: item {index} has an unknown status {status!r}')
        ratio = check_preflight_item(item_root, job, sites, expect_ratio=True)
        expected = 'pass' if Fraction(99, 100) <= ratio <= Fraction(101, 100) else 'perturbation'
        require(status == expected,
                f'preflight: item {index} status is not reproducible from raw windows')
        require(close(parse_ratio(ratio_text, f'preflight: item {index} ratio'), ratio),
                f'preflight: item {index} ratio is not reproducible from raw windows')
        if status == 'perturbation':
            require(index == len(rows) and campaign['status'] == 'perturbation',
                    f'preflight: perturbation at item {index} did not stop the campaign')

    for index in range(len(rows) + 1, 9):
        partial = preflight / f'{index:02d}'
        if not partial.exists():
            continue
        require(campaign['status'] == 'invalid',
                f'preflight: unrecorded item {index} is only valid on a terminal invalid')
        lane, want_fixture, want_mode, variant = PREFLIGHT_ITEMS[index - 1]
        job = preflight_job(tables, lane, want_fixture, want_mode, variant)
        check_preflight_item(partial, job, sites, expect_ratio=False)

    if campaign['phase'] == 'formal':
        require(len(rows) == len(PREFLIGHT_ITEMS), 'preflight: formal started with fewer items')
        require(all(row[5] == 'pass' for row in rows),
                'preflight: formal started without eight passing items')
    elif campaign['status'] == 'perturbation':
        require(rows and rows[-1][5] == 'perturbation',
                'campaign.json: perturbation without a recorded failing item')
    elif not incomplete:
        require(terminal_invalid or len(rows) < len(PREFLIGHT_ITEMS)
                or (preflight / f'{len(rows) + 1:02d}').exists(),
                'campaign.json: invalid without any retained preflight evidence')


def check_delay_witness(control, delay):
    """The delayed-exec primer must be rejected on the handoff bound alone."""
    delay = Path(delay)
    require(delay.is_dir(), 'synthetic: delay witness missing beside a passing verdict')
    require({path.name for path in delay.iterdir()} ==
            {'slot.bin', 'stdout', 'stderr', 'rejection', 'exit.json'},
            'synthetic: delay witness has unexpected members')
    for name in ('slot.bin', 'stdout', 'stderr', 'rejection', 'exit.json'):
        require((delay / name).is_file(), f'synthetic: delay/{name} missing')
    require((delay / 'rejection').read_text() == 'handoff bounds\n',
            'synthetic: delay rejection is not the frozen handoff-bounds failure')
    text = (delay / 'stdout').read_text().strip()
    require(DURATION.fullmatch(text) is not None, 'synthetic: delay target produced no duration')
    duration = int(text)
    require(duration > 0, 'synthetic: delay duration is not positive')

    sites_path = Path(control) / 'synthetic-sites.tsv'
    require(sites_path.is_file(), 'control: synthetic-sites.tsv missing')
    fields = sites_path.read_text().split()
    require(len(fields) == 2, 'synthetic-sites.tsv: expected two addresses')
    sites = (int(fields[0], 16), int(fields[1], 16))

    payload = (delay / 'slot.bin').read_bytes()
    require(len(payload) == SLOT.size, 'synthetic: delay/slot.bin has the wrong size')
    fields = SLOT.unpack(payload)
    (first, second, idle_start, idle_end, spin_start, spin_end, cpu_start, cpu_end,
     mark, primer_bound, child_bound, hits, begin, end, begin_pc, end_pc) = fields
    require((first, second) == sites, 'synthetic: delay/slot.bin has the wrong clock sites')
    require(primer_bound == 1 and idle_start > 0, 'synthetic: delay priming was not bound')
    require(idle_start < idle_end <= spin_start < spin_end <= mark,
            'synthetic: delay priming or handoff order')
    require(40 * MS <= idle_end - idle_start <= 45 * MS,
            'synthetic: delay idle priming outside 40-45 ms')
    require(40 * MS <= cpu_end - cpu_start <= 41 * MS,
            'synthetic: delay CPU priming outside 40-41 ms')
    require(cpu_end - cpu_start <= spin_end - spin_start <= 60 * MS,
            'synthetic: delay priming wall time outside its bound')
    require(mark - spin_end <= 2 * MS,
            'synthetic: delay exec mark more than 2 ms after priming')
    require(child_bound == 1 and hits == 2, 'synthetic: delay clock binding or hits')
    require((begin_pc, end_pc) == sites,
            'synthetic: delay clock return points differ from the synthetic table')
    require(mark <= begin < end and end - begin == duration,
            'synthetic: delay boundaries disagree with the reported duration')

    exit_record = check_synthetic_exit(delay, fields)
    require(set(exit_record) == EXIT_KEYS and exit_record['status'] == 0,
            'synthetic: delay target did not exit 0 with an exec witness')
    eof = exit_record['eof_ns']
    require(eof - spin_end > 5 * MS,
            'synthetic: delay witness does not exceed the 5 ms handoff bound')


EXIT_KEYS = {'status', 'eof_ns', 'reap_ns'}
ABORT_KEYS = EXIT_KEYS | {'retired', 'timed_out', 'error'}


def check_synthetic_exit(window, fields):
    evidence = window / 'exit.json'
    label = f'synthetic: {window.name}'
    require(evidence.is_file(), f'{label} retirement not recorded')
    try:
        record = json.loads(evidence.read_text())
    except ValueError as error:
        fail(f'{label}/exit.json unreadable ({error})')
    require(isinstance(record, dict) and set(record) in (EXIT_KEYS, ABORT_KEYS),
            f'{label} exit record shape')
    status, eof, reap = (record[key] for key in ('status', 'eof_ns', 'reap_ns'))
    require(status is None or type(status) is int, f'{label} bad wait status')
    if set(record) == ABORT_KEYS:
        require(type(record['retired']) is bool and type(record['timed_out']) is bool and
                isinstance(record['error'], str) and record['error'],
                f'{label} malformed interruption facts')
        require(record['retired'] == (reap is not None),
                f'{label} retirement disagrees with the reap witness')
    else:
        require(status is not None and eof is not None and reap is not None,
                f'{label} incomplete normal exit receipt')
    if reap is not None:
        require(type(reap) is int and status is not None and
                reap >= max(1, fields[2], fields[8], fields[12], fields[13]),
                f'{label} reap precedes the committed start or end')
    if eof is not None:
        require(type(eof) is int and eof >= max(1, fields[8]) and
                (reap is None or eof <= reap),
                f'{label} EOF witness is outside the window')
    return record


def check_synthetic(root, campaign, control):
    directory = Path(root) / 'synthetic'
    if not directory.is_dir():
        require(campaign['status'] == 'invalid' and campaign['phase'] == 'preflight',
                'synthetic: self-check output missing before a formal phase')
        return
    verdict = directory / 'verdict'
    complete = verdict.is_file()
    if complete:
        require(verdict.read_text() == 'pass\n', 'synthetic: self-check did not pass')
        check_delay_witness(control, directory / 'delay')
    else:
        require(campaign['status'] == 'invalid' and campaign['phase'] == 'preflight',
                'synthetic: incomplete self-check outside an early terminal invalid')
    modes = ('same', 'different', 'hold') if complete else ('same', 'different', 'delay', 'hold')
    for mode in modes:
        window = directory / mode
        if not window.is_dir():
            require(not complete and campaign['status'] == 'invalid' and
                    campaign['phase'] == 'preflight',
                    f'synthetic: {mode} missing outside an early terminal invalid')
            continue
        allowed = {'slot.bin', 'stdout', 'stderr', 'exit.json', 'exit.json.part'}
        if mode == 'delay':
            allowed.add('rejection')
        require({path.name for path in window.iterdir()} <= allowed,
                f'synthetic: unexpected entries in {mode}')
        if not complete and not (window / 'exit.json').is_file():
            # The runner can stop before Popen or after initializing its slot
            # and sinks. A staged receipt does not establish retirement.
            continue
        slot = window / 'slot.bin'
        require(slot.is_file(), f'synthetic: {mode}/slot.bin missing with committed exit')
        payload = slot.read_bytes()
        require(len(payload) == SLOT.size, f'synthetic: {mode}/slot.bin has the wrong size')
        fields = SLOT.unpack(payload)
        evidence = check_synthetic_exit(window, fields)
        if not complete:
            continue
        if mode == 'hold':
            require(fields[11] == 1 and 0 < fields[8] <= fields[12] and fields[13] == 0,
                    'synthetic: hold window lost its committed start boundary')
            require((window / 'stdout').read_text() == 'start\n',
                    'synthetic: hold window did not report its start')
            require(set(evidence) == ABORT_KEYS and evidence['retired'] is True and
                    evidence['timed_out'] is True,
                    'synthetic: hold was not retired on timeout')
            require(type(evidence['status']) is int and evidence['status'] < 0,
                    'synthetic: hold did not record a termination status')
        else:
            require(set(evidence) == EXIT_KEYS and evidence['status'] == 0,
                    f'synthetic: {mode} target did not exit 0 with an exec witness')
            text = (window / 'stdout').read_text()
            require(DURATION.fullmatch(text.strip()) is not None,
                    f'synthetic: {mode} produced no duration')
            require(fields[11] == 2, f'synthetic: {mode} did not record two clock hits')


def verdict_of(ratio, cv2):
    if ratio is not None and ratio > Fraction(21, 20):
        return 'regression'
    if cv2 > Fraction(1, 400):
        return 'noisy'
    return 'candidate-only' if ratio is None else 'within'


def cv_squared(values):
    n = len(values)
    total = sum(values)
    return Fraction(n * (n * sum(value * value for value in values) - total * total),
                    (n - 1) * total * total)


def median(values):
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return Fraction(ordered[middle])
    return Fraction(ordered[middle - 1] + ordered[middle], 2)


def close(reported, truth):
    return abs(float(reported) - float(truth)) <= max(5e-12, abs(float(truth)) * 2e-16)


def raw_boundaries(window):
    """Surviving raw boundaries for one window directory, or None if none survive.

    `slot.bin` and `exit.json` are the clock witnesses; `record.json` only carries
    a summary. An abort before exec legitimately has `eof_ns=null`, and a cleanup
    that has not reaped the child legitimately lacks `reap_ns`; each surviving
    timestamp still orders the run, and a missing one is not an ordering claim.
    """
    window = Path(window)
    facts = {'idle_start': None, 'eof_ns': None, 'reap_ns': None,
             'measured_end': None, 'slot_end': None}
    slot = window / 'slot.bin'
    if slot.is_file():
        payload = slot.read_bytes()
        if len(payload) == SLOT.size:
            fields = SLOT.unpack(payload)
            idle_start = fields[2]
            if isinstance(idle_start, int) and idle_start > 0:
                facts['idle_start'] = idle_start
            # The recorder's committed end is a raw witness even when the summary
            # or exit record never survived.
            slot_end = fields[13]
            if fields[11] == 2 and 0 < fields[12] < slot_end:
                facts['slot_end'] = slot_end
    exit_path = window / 'exit.json'
    if exit_path.is_file():
        try:
            exit_record = json.loads(exit_path.read_text())
        except ValueError:
            exit_record = None
        if isinstance(exit_record, dict):
            for key in ('eof_ns', 'reap_ns'):
                value = exit_record.get(key)
                if type(value) is int and value > 0:
                    facts[key] = value
    record_path = window / 'record.json'
    if record_path.is_file():
        try:
            record = json.loads(record_path.read_text())
        except ValueError:
            record = None
        if isinstance(record, dict):
            value = record.get('end_ns')
            if type(value) is int and value > 0:
                facts['measured_end'] = value
    if facts['idle_start'] is None and all(facts[key] is None for key in
                                           ('eof_ns', 'reap_ns', 'measured_end',
                                            'slot_end')):
        return None
    return facts


def check_chronology(segments):
    """Reject overlapping or reordered windows across lanes, items and attempts.

    Each window opens when its single primer's idle wait begins. The handoff EOF
    is taken at exec and is not an end-of-run time; the closed boundary is the
    latest surviving measured end, exec witness and post-exit witness. A run
    cannot open a window before the previous one closed. `None` marks a gap where
    no boundary survives; ordering across a gap is unprovable, so the chain
    restarts there instead of inventing an order.
    """
    total = 0
    previous = None
    for where, facts in segments:
        if facts is None:
            previous = None
            continue
        closes = [facts[key] for key in ('eof_ns', 'reap_ns', 'measured_end', 'slot_end')
                  if facts.get(key) is not None]
        idle_start = facts['idle_start']
        # Even with a missing open, every surviving timestamp must follow the
        # previous window. A lone open also bounds when the next can start.
        first = idle_start if idle_start is not None else min(closes)
        if previous is not None and previous[1] > first:
            prior_where = previous[0]
            boundary = 'idle start' if idle_start is not None else 'retained timestamp'
            fail(f'{where}: {boundary} precedes the previous window close ({prior_where})')
        previous = (where, max(first, max(closes, default=first)))
        total += 1
    return total


def boundary_segment(window, name):
    """(name, surviving boundaries or None) for a scheduled window path."""
    return (name, raw_boundaries(window))


def collect_chronology(directory, tables, sites):
    """Raw boundaries in acquisition order; a gap resets the chain."""
    segments = []
    for lane in LANE_NAMES:
        section = Path(directory) / lane
        if not section.is_dir():
            continue
        for index in range(1, len(tables[lane]) + 1):
            window = section / f'{index:03d}'
            segments.append(boundary_segment(
                window, str(window.relative_to(Path(directory)))))
    return segments


def collect_global_chronology(root, tables):
    """One acquisition-ordered chain: preflight items, then attempts and lanes.

    Positions come from the frozen schedule, not from discovered directories, so
    a gap stays a gap and a bare next directory still occupies its slot. The
    sequence mirrors the runner: eight preflight items, then attempts in ledger
    order and lanes in their fixed order.
    """
    segments = []
    preflight = Path(root) / 'preflight'
    for item in range(1, 9):
        for index in range(1, 17):
            segments.append(boundary_segment(
                preflight / f'{item:02d}' / f'{index:02d}',
                f'preflight {item:02d}/{index:02d}'))
    timing = Path(root) / 'timing'
    attempts = sorted(path for path in timing.glob('attempt-*') if path.is_dir()) \
        if timing.is_dir() else []
    for attempt in attempts:
        for lane in LANE_NAMES:
            for index in range(1, len(tables[lane]) + 1):
                segments.append(boundary_segment(
                    attempt / lane / f'{index:03d}',
                    f'{attempt.name}/{lane}/{index:03d}'))
    return segments


def collect_preflight_chronology(root):
    """The eight items and their ordered windows, with gaps kept as gaps."""
    segments = []
    preflight = Path(root) / 'preflight'
    for item in range(1, 9):
        for index in range(1, 17):
            segments.append(boundary_segment(
                preflight / f'{item:02d}' / f'{index:02d}',
                f'preflight {item:02d}/{index:02d}'))
    return segments


def window_state(directory):
    """Classify a retained window without assuming shutdown completed.

    Returns one of: `complete` (satisfies the raw completed predicates), `aborted`
    (an explicit exit record for a child that did not complete), `partial`
    (incomplete evidence) or `absent`.
    """
    directory = Path(directory)
    if not directory.is_dir():
        return 'absent'
    exit_path = directory / 'exit.json'
    if not exit_path.is_file():
        return 'partial'
    try:
        record = json.loads(exit_path.read_text())
    except ValueError:
        return 'partial'
    if isinstance(record, dict) and record.get('timed_out') is True:
        return 'aborted'
    if isinstance(record, dict) and record.get('retired') is True and record.get('status') != 0:
        return 'aborted'
    if not (directory / 'record.json').is_file():
        return 'partial'
    return 'complete'


def check_attempt(attempt, tables, sites):
    """Validate a complete attempt and re-derive its case table."""
    attempt = Path(attempt)
    groups = {}
    for lane in LANE_NAMES:
        section = attempt / lane
        require(section.is_dir(), f'{attempt.name}: lane {lane} missing')
        jobs = tables[lane]
        for name in {job['fixture'] for job in jobs}:
            fixture = section / f'{name}.json'
            require(fixture.is_file(), f'{lane}/{name}.json: missing')
            expected = next(job['input_sha256'] for job in jobs if job['fixture'] == name)
            require(digest(fixture) == expected, f'{lane}/{name}.json: digest mismatch')
        windows = {path.name for path in section.iterdir() if path.is_dir()}
        require(windows == {f'{index:03d}' for index in range(1, len(jobs) + 1)},
                f'{lane}: window directories do not match the schedule')
        samples = read_table(section / 'samples.tsv', SAMPLE_HEADER)
        require(len(samples) == len(jobs), f'{lane}: samples.tsv row count')
        for index, job in enumerate(jobs, 1):
            row = samples[index - 1]
            require(tuple(row[:7]) == (job['fixture'], job['mode'], job['input_sha256'],
                                       job['pair'], job['position'], job['variant'], '48'),
                    f'{lane}: samples.tsv diverges from the frozen schedule')
            duration = check_window(section / f'{index:03d}', job, True, sites)
            require(parse_uint(row[7], f'{lane}: sample duration') == duration,
                    f'{lane}: samples.tsv duration differs from the raw window')
            require((row[8], row[9]) == (job['input_checksum'], job['work_checksum']),
                    f'{lane}: samples.tsv guard differs from the reference')
            groups.setdefault((lane, job['fixture'], job['mode'], job['variant']), []).append(duration)
    check_chronology(collect_chronology(attempt, tables, sites))
    return summarize(attempt, groups)


def summarize(attempt, groups):
    records = []
    max_ratio = None
    max_cv = Fraction(0)
    noisy = 0
    for lane in LANE_NAMES:
        names = ('exact',) if lane == 'exact' else ('small', 'edges')
        for name in names:
            for mode in MODES[lane]:
                base = groups.get((lane, name, mode, 'baseline'), [])
                cand = groups[(lane, name, mode, 'candidate')]
                require(len(cand) == 11, f'{lane}/{name}/{mode}: incomplete candidate arm')
                require(len(base) == (0 if lane == 'exact' else 11),
                        f'{lane}/{name}/{mode}: incomplete baseline arm')
                cvb = cv_squared(base) if base else None
                cvc = cv_squared(cand)
                b = median(base) if base else None
                c = median(cand)
                ratio = Fraction(c, b) if b is not None else None
                if ratio is not None:
                    max_ratio = ratio if max_ratio is None else max(max_ratio, ratio)
                worst = max(cvb or 0, cvc)
                max_cv = max(max_cv, worst)
                noisy += worst > Fraction(1, 400)
                records.append((lane, name, mode, b, c, ratio, cvb, cvc,
                                verdict_of(ratio, worst)))
    require(len(records) == 22, 'timing: case inventory is not 22')
    require(len(groups) == 42 and all(len(values) == 11 for values in groups.values()),
            'timing: observations are not 42 arms of 11 windows')
    labels = [record[-1] for record in records]
    if 'regression' in labels:
        status = 'regression'
    elif 'noisy' in labels:
        status = 'noisy'
    else:
        require(labels.count('within') == 20 and labels.count('candidate-only') == 2,
                'timing: bad case inventory')
        status = 'pass'
    reported = read_table(Path(attempt) / 'cases.tsv', CASE_HEADER)
    require(len(reported) == 22, f'{attempt.name}: cases.tsv row count')
    for row, truth in zip(reported, records, strict=True):
        surface, fixture, mode, baseline_ns, candidate_ns, ratio_text, base_cv, cand_cv, label = row
        require((surface, fixture, mode) == truth[:3],
                f'{attempt.name}: cases.tsv order mismatch')
        require(label == truth[-1], f'{attempt.name}: cases.tsv verdict mismatch')
        require(close(Fraction(candidate_ns), Fraction(truth[4], 48)),
                f'{attempt.name}: cases.tsv candidate median')
        require(close(Fraction(cand_cv), Fraction(math.sqrt(truth[7]))),
                f'{attempt.name}: cases.tsv candidate CV')
        if truth[5] is None:
            require((baseline_ns, ratio_text, base_cv) == ('-', '-', '-'),
                    f'{attempt.name}: candidate-only row reports baseline values')
        else:
            require(close(Fraction(baseline_ns), Fraction(truth[3], 48)),
                    f'{attempt.name}: cases.tsv baseline median')
            require(close(Fraction(ratio_text), truth[5]), f'{attempt.name}: cases.tsv ratio')
            require(close(Fraction(base_cv), Fraction(math.sqrt(truth[6]))),
                    f'{attempt.name}: cases.tsv baseline CV')
    return {'status': status, 'observations': sum(len(values) for values in groups.values()),
            'max_ratio': max_ratio, 'max_cv': math.sqrt(float(max_cv)), 'noisy': noisy}


def read_allocation(path):
    rows = read_table(path, ALLOC_HEADER)
    require(len(rows) == 4, 'allocation.tsv: row count')
    observed = {}
    for row, expected in zip(rows, ALLOC_ROWS, strict=True):
        name, mode, base_bytes, cand_bytes, guard, work = row
        require((name, mode, base_bytes, cand_bytes) == expected,
                'allocation.tsv: row identity mismatch')
        require(DURATION.fullmatch(guard or '') and DURATION.fullmatch(work or ''),
                'allocation.tsv: guard is not an unsigned checksum')
        observed[(name, mode)] = (guard, work)
    return observed


def check_allocation_arms(attempt, observed):
    """Every raw arm must agree with the table row the runner in fact wrote."""
    for (fixture, mode), (guard, work) in observed.items():
        for arm in ('base', 'candidate'):
            stem = Path(attempt) / f'{fixture}-{mode}-value-{arm}'
            raw = stem.with_suffix('.stdout')
            require(raw.is_file(), f'{stem.name}.stdout: missing')
            require(stem.with_suffix('.stderr').is_file(), f'{stem.name}.stderr: missing')
            fields = raw.read_text().strip().split('\t')
            require(len(fields) == 5, f'{stem.name}.stdout: expected five fields')
            tag, count, size, initial, work_seen = fields
            require((tag, count) == (mode, '48'), f'{stem.name}.stdout: mode or count')
            require(parse_uint(size, f'{stem.name}.stdout: size') == ALLOC_BYTES,
                    f'{stem.name}.stdout: allocation size')
            require((initial, work_seen) == (guard, work),
                    f'{stem.name}.stdout: guard or work checksum differs from allocation.tsv')


def check_allocation(attempt, reference):
    path = Path(attempt) / 'allocation.tsv'
    frozen = Path(reference) / 'allocation.tsv'
    require(path.is_file(), 'allocation.tsv: missing from a passing attempt')
    require(path.read_bytes() == frozen.read_bytes(),
            'allocation.tsv: not byte-identical to the frozen reference')
    check_allocation_arms(attempt, read_allocation(path))


def check_no_allocation(attempt):
    attempt = Path(attempt)
    require(not (attempt / 'allocation.tsv').exists(),
            'allocation.tsv: present without a recomputed passing attempt')
    stray = sorted(path.name for path in attempt.iterdir()
                   if path.is_file() and '-alloc-' in path.name)
    require(not stray, f'allocation witnesses without a passing attempt: {stray}')


def check_rejected_allocation(attempt, reference):
    """A failed allocating attempt may keep the table it built before the compare."""
    path = Path(attempt) / 'allocation.tsv'
    if not path.is_file():
        return
    frozen = Path(reference) / 'allocation.tsv'
    require(path.read_bytes() != frozen.read_bytes(),
            'allocation.tsv: an invalid attempt carries the passing table')
    check_allocation_arms(attempt, read_allocation(path))


def check_partial_attempt(attempt, tables, sites):
    _check_partial_attempt(attempt, tables, sites)
    segments = []
    for lane in LANE_NAMES:
        section = Path(attempt) / lane
        if not section.is_dir():
            continue
        for index in range(1, len(tables[lane]) + 1):
            window = section / f'{index:03d}'
            segments.append(boundary_segment(
                window, f'{Path(attempt).name}/{lane}/{index:03d}'))
    check_chronology(segments)


def _check_partial_attempt(attempt, tables, sites):
    """A terminal invalid attempt: keep the windows already captured."""
    attempt = Path(attempt)
    if not attempt.is_dir():
        return
    for child in attempt.iterdir():
        if child.name in LANE_NAMES:
            jobs = tables[child.name]
            names = {f'{index:03d}' for index in range(1, len(jobs) + 1)}
            check_scheduled_directories(child, names)
            for index, job in enumerate(jobs, 1):
                window = child / f'{index:03d}'
                if window.is_dir():
                    check_partial_window(window, job, True, sites)
            samples = child / 'samples.tsv'
            if samples.is_file():
                rows = read_table(samples, SAMPLE_HEADER)
                require(len(rows) <= len(jobs), f'{child.name}: samples.tsv exceeds the schedule')
                for row, job in zip(rows, jobs):
                    require(tuple(row[:7]) == (job['fixture'], job['mode'],
                                               job['input_sha256'], job['pair'],
                                               job['position'], job['variant'], '48'),
                            f'{child.name}: partial samples.tsv diverges from the schedule')
        elif child.suffix in ('.stdout', '.stderr') or child.suffix == '.json' \
                or child.name in ('samples.tsv', 'cases.tsv', 'allocation.tsv'):
            require(child.is_file(), f'{attempt.name}: {child.name} is not a regular file')
        else:
            fail(f'{attempt.name}: unexpected entry {child.name!r}')


def check_scheduled_directories(parent, expected):
    if parent.is_dir():
        for child in parent.iterdir():
            if child.is_dir() or child.name in expected:
                require(child.is_dir() and child.name in expected,
                        f'{parent.name}: off-schedule directory {child.name!r}')



def check_recovered_prefix(root, control, sites):
    """Validate every retained window a died supervisor left, never a verdict.

    Positions come from the frozen schedule: the eight preflight items and every
    formal attempt/lane/index. Each retained request is checked against the job
    and arm scheduled at its path, so a copied valid window cannot pass in
    another position. A gap keeps its place and resets the chronology chain; a
    bare next directory still counts as incomplete. The synthetic tree carries
    its own schema and is never mistaken for a benchmark window.
    """
    root = Path(root)
    complete = 0
    incomplete = 0
    segments = []
    reference = Path(control) / 'reference'
    early_failure = {'status': 'invalid', 'phase': 'preflight'}
    tables = bind_reference(reference,
                            check_fixtures(root, reference, early_failure, partial=True))
    check_synthetic(root, early_failure, control)

    def consider(window, name, job, instrumented):
        nonlocal complete, incomplete
        segments.append(boundary_segment(window, name))
        if not window.is_dir():
            # A missing scheduled position keeps its place as a gap; ordering
            # across it is unprovable, so the chain resets there.
            return
        if window_state(window) != 'complete':
            check_partial_window(window, job, instrumented, sites)
            incomplete += 1
            return
        check_window(window, job, instrumented, sites)
        complete += 1

    preflight_root = root / 'preflight'
    check_scheduled_directories(preflight_root, {f'{i:02d}' for i in range(1, len(PREFLIGHT_ITEMS) + 1)})
    item_windows = {f'{i:02d}' for i in range(1, 17)}
    for index, (lane, fixture, mode, variant) in enumerate(PREFLIGHT_ITEMS, 1):
        job = preflight_job(tables, lane, fixture, mode, variant)
        check_scheduled_directories(preflight_root / f'{index:02d}', item_windows)
        for window_index in range(1, 17):
            consider(preflight_root / f'{index:02d}' / f'{window_index:02d}',
                     f'preflight {index:02d}/{window_index:02d}', job,
                     window_index % 4 in (2, 3))

    timing = root / 'timing'
    check_scheduled_directories(timing, {f'attempt-{i:02d}' for i in range(1, MAX_ATTEMPTS + 1)})
    lane_windows = {lane: {f'{i:03d}' for i in range(1, len(tables[lane]) + 1)}
                    for lane in LANE_NAMES}
    for number in range(1, MAX_ATTEMPTS + 1):
        attempt = timing / f'attempt-{number:02d}'
        check_scheduled_directories(attempt, LANE_NAMES)
        for lane in LANE_NAMES:
            check_scheduled_directories(attempt / lane, lane_windows[lane])
            for index, job in enumerate(tables[lane], 1):
                consider(attempt / lane / f'{index:03d}',
                         f'{attempt.name}/{lane}/{index:03d}', job, True)

    check_chronology(segments)
    return f'{complete} complete and {incomplete} incomplete retained windows'


def check_formal(root, tables, sites, campaign, reference):
    root = Path(root)
    status_expected = campaign['status']
    require(campaign['phase'] == 'formal' and status_expected in PHASE_STATES['formal'],
            'campaign.json: invalid formal verdict')
    ledger_path = root / 'attempts.tsv'
    ledger = read_table(ledger_path, LEDGER_HEADER) if ledger_path.is_file() else []
    require(len(ledger) <= MAX_ATTEMPTS, 'timing: more than five attempts')
    if status_expected == 'noisy':
        require(len(ledger) == MAX_ATTEMPTS and ledger[-1][2] == 'noisy',
                'timing: terminal noisy before the fifth batch is a stop failure')
    recorded = [f'attempt-{index:02d}' for index in range(1, len(ledger) + 1)]
    directories = sorted(path.name for path in root.iterdir() if path.is_dir()) if root.is_dir() else []
    # A hard failure can occur while creating the next eligible attempt or
    # before its ledger row is written. It does not turn completed noise into
    # the terminal campaign verdict.
    between_attempts = (status_expected == 'invalid' and len(ledger) < MAX_ATTEMPTS
                        and (not ledger or ledger[-1][2] == 'noisy'))
    unrecorded = f'attempt-{len(ledger) + 1:02d}'
    require(directories == recorded or (between_attempts and directories == [*recorded, unrecorded]),
            'timing: attempt directories do not match the ledger')
    final = None
    accepted = None
    for number, row in enumerate(ledger, 1):
        attempt_name, observations, status, max_ratio, max_cv, noisy = row
        require(attempt_name == str(number), f'timing: ledger row {number} is misnumbered')
        require(status in PHASE_STATES['formal'], f'timing: attempt {number} has an unknown status')
        path = root / f'attempt-{number:02d}'
        if status == 'invalid':
            require(number == len(ledger), 'timing: an invalid attempt is not terminal')
            observed = parse_uint(observations, 'timing: observations')
            if (max_ratio, max_cv, noisy) == ('-', '-', '-'):
                check_partial_attempt(path, tables, sites)
                check_no_allocation(path)
            else:
                summary = check_attempt(path, tables, sites)
                require(observed == 462,
                        f'timing: attempt {number} reports {observed} observations')
                require(close(parse_ratio(max_ratio, 'timing: max_ratio'),
                              summary['max_ratio']),
                        f'timing: attempt {number} max_ratio differs from its raw windows')
                require(close(parse_ratio(max_cv, 'timing: max_cv'), summary['max_cv']),
                        f'timing: attempt {number} max_cv differs from its raw windows')
                require(parse_uint(noisy, 'timing: noisy_cases') == summary['noisy'],
                        f'timing: attempt {number} noisy_cases differs from its raw windows')
                if summary['status'] == 'pass':
                    check_rejected_allocation(path, reference)
                else:
                    check_no_allocation(path)
            final = status
            continue
        summary = check_attempt(path, tables, sites)
        require(summary['status'] == status,
                f'timing: attempt {number} status differs from its raw windows')
        require(parse_uint(observations, 'timing: observations') == summary['observations'] == 462,
                f'timing: attempt {number} does not hold 462 observations')
        require(close(parse_ratio(max_ratio, 'timing: max_ratio'), summary['max_ratio']),
                f'timing: attempt {number} max_ratio differs from its raw windows')
        require(close(parse_ratio(max_cv, 'timing: max_cv'), summary['max_cv']),
                f'timing: attempt {number} max_cv differs from its raw windows')
        require(parse_uint(noisy, 'timing: noisy_cases') == summary['noisy'],
                f'timing: attempt {number} noisy_cases differs from its raw windows')
        if status == 'pass':
            require(number == len(ledger), 'timing: a passing attempt is followed by another')
            require(summary['max_ratio'] <= Fraction(21, 20),
                    'timing: a passing attempt exceeds the 1.05 bound')
            require(summary['max_cv'] <= 0.05,
                    'timing: a passing attempt exceeds the 5% CV bound')
            check_allocation(path, reference)
            final = status
            accepted = number
            continue
        check_no_allocation(path)
        if number < len(ledger):
            require(status == 'noisy' and number < MAX_ATTEMPTS,
                    'timing: only a noisy attempt under the five-attempt cap may be retried')
        final = status
    if between_attempts:
        if unrecorded in directories:
            path = root / unrecorded
            require(ledger_path.is_file(), 'timing: attempt started before its ledger')
            check_partial_attempt(path, tables, sites)
        return 'invalid', None
    require(final == status_expected, 'campaign.json: status disagrees with the ledger')
    return final, accepted


V3_VERIFIER = Path(__file__).resolve().parent.parent / 'yjson-y08-timing-v3' / 'verify.py'
V3_VERIFIER_SHA256 = 'c543e89853176e8eb3eb9662f10ed915089999a14a640a1309755336b3689859'


def delegate_v3(argv):
    """Historical v3 archives are verified by the retained verifier, never this file."""
    require(V3_VERIFIER.is_file(), 'schema v3: retained v3 verifier is missing')
    require(digest(V3_VERIFIER) == V3_VERIFIER_SHA256,
            'schema v3: retained verifier bytes changed')
    import runpy
    import sys as _sys
    saved = _sys.argv
    _sys.argv = [str(V3_VERIFIER), *argv]
    try:
        namespace = runpy.run_path(str(V3_VERIFIER), run_name='__main__')
    finally:
        _sys.argv = saved
    return namespace if namespace is None else 0


def main(argv):
    # Accept both the shell form and a `main(sys.argv)` call.
    if argv and Path(argv[0]).name == 'verify.py':
        argv = argv[1:]
    if argv[:1] == ['--schema']:
        require(len(argv) >= 2 and argv[1] in ('v3', 'hardened'),
                'schema selector must be v3 or hardened')
        if argv[1] == 'v3':
            return delegate_v3(argv[2:])
        argv = argv[2:]
    # Five documented positional arguments after the optional selector.
    if len(argv) != 5:
        fail('usage: verify.py [--schema hardened|v3] RESULT_TAR EXEC_SHA '
             'CONTROL_ARCHIVE_SHA CONTROL_DIR EXTRACTED_DIR')
    result_tar, exec_sha, control_sha, control_dir, extracted_dir = argv
    control, extracted = Path(control_dir), Path(extracted_dir)
    require(HEX64.fullmatch(exec_sha) is not None, 'EXEC_SHA: not 64 lowercase hex digits')
    require(HEX64.fullmatch(control_sha) is not None,
            'CONTROL_ARCHIVE_SHA: not 64 lowercase hex digits')
    require(Path(result_tar).is_file(), f'{result_tar}: result archive missing')
    require(control.is_dir(), f'{control}: control directory missing')
    DESIGN = HARDENED_DESIGN
    check_control(control, exec_sha, DESIGN)
    check_inputs(control)
    sites = check_clock_sites(control)

    archive = Archive(result_tar)
    archive.extract(extracted)
    check_top(archive)
    recovered = check_recovery(extracted, exec_sha)
    launch = check_host_launch(extracted, recovered)
    # Podman's exit is the container process status once it started. The runner
    # only ever returns 0 (pass) or 2 (any other verdict), so any other code is
    # an observed termination and governs the outcome even when the runner
    # committed a verdict before it was killed.
    outcome = host_outcome(extracted, launch)
    check_host_exit(extracted, launch)
    abnormal = outcome in ('precontainer', 'poststart')
    verified = check_receipts(extracted, exec_sha, recovered, control_sha)
    facts = check_container(extracted, verified, recovered,
                            interrupted=recovered is not None or abnormal)
    check_approval(extracted, exec_sha, control_sha)
    campaign = check_campaign(extracted) if (extracted / 'campaign.json').is_file() else None
    if outcome == 'precontainer':
        check_host_start_failure(extracted, launch)
    else:
        check_admission_binding(extracted, facts, campaign)
    check_preflight_ledger_boundary(extracted)
    if recovered is not None:
        detail = 'no runner verdict; supervisor retired before closure'
        if campaign is not None:
            detail = f"retained runner verdict {campaign['status']}: {campaign['detail']}"
        validated = check_recovered_prefix(extracted, control, sites)
        print(f'PASS recovered failure {recovered["terminal-rc"]}; detail: {detail}')
        print(f'PASS retained prefix: {validated}')
        print(f'PASS raw archive sha256 {archive.digest}')
        return 2
    if abnormal:
        # Podman can fail before Python exists, or the container can die after a
        # complete verdict. Both are host-observed failures; the verdict is kept
        # as evidence and never promoted.
        if outcome == 'poststart':
            detail = 'no runner verdict'
            if campaign is not None:
                detail = f"retained runner verdict {campaign['status']}: {campaign['detail']}"
            validated = check_recovered_prefix(extracted, control, sites)
            label = ('post-start termination' if facts is not None or
                     (extracted / 'campaign.json').is_file()
                     else 'abnormal host exit without proven container start')
            print(f'PASS {label}; {detail}; prefix: {validated}')
        else:
            print('PASS host start failure; no container verdict was produced')
        print(f'PASS raw archive sha256 {archive.digest}')
        return 2
    require(campaign is not None, 'campaign.json: missing without an abnormal host exit')
    code = check_runner_exit(extracted, campaign)
    if code == 0:
        require(launch is not None and launch['container-started'] is True,
                'formal pass: the container never started')
        require(verified, 'formal pass: no container verification receipt')
        require(facts is not None and facts.get('admitted') is True,
                'formal pass: container admission was not verified')
    if not verified:
        for name in WORKLOAD_EVIDENCE:
            require(not (extracted / name).exists(), f'{name}: exists without verified inputs')
    check_topology(extracted, campaign)
    fixtures = check_fixtures(extracted, control / 'reference', campaign)
    if not fixtures:
        require(archive.kind('timing') is None and archive.kind('synthetic') is None,
                'synthetic or timing evidence exists without frozen fixtures')
        preflight = extracted / 'preflight'
        require(not preflight.is_dir() or not any(preflight.iterdir()),
                'preflight: evidence exists without frozen fixtures')
        require(campaign['phase'] == 'preflight' and campaign['status'] == 'invalid',
                'campaign.json: a campaign must stop invalid to lack fixtures')
        print(f'PASS preflight invalid before fixtures; detail: {campaign["detail"]}')
        print(f'PASS raw archive sha256 {archive.digest}')
        return 0
    tables = bind_reference(control / 'reference', fixtures)
    # One chain covers the preflight items and every retained attempt window.
    check_chronology(collect_global_chronology(extracted, tables))
    check_synthetic(extracted, campaign, control)
    check_preflight(extracted, tables, sites, campaign,
                    incomplete=campaign['status'] == 'invalid')

    if campaign['phase'] == 'formal':
        final, accepted = check_formal(extracted / 'timing', tables, sites, campaign,
                                       control / 'reference')
        summary = (f'formal {final}; accepted attempt {accepted}' if accepted
                   else f'formal {final}; no accepted attempt')
    else:
        summary = f'preflight {campaign["status"]}'
    print(f'PASS {summary}; detail: {campaign["detail"]}')
    print(f'PASS raw archive sha256 {archive.digest}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
