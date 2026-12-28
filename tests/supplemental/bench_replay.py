#!/usr/bin/env python3
"""Linux x86-64. Run under the pinned Daily SDK environment, passing a separately
trusted archive SHA, the repository (read-only), and a NEW disk-backed output directory
outside the checkout. public/ contains shareable results; private/ is not for publication.
Example: python3 bench_cold_replay.py --repo . --archive <tar> --archive-sha256 <sha> --out <new-dir>
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import statistics as st
import subprocess as sp
import tarfile

BASE = '9e62e2ab5e67e83ae3db9335ee2a92402130d763'
# Same audited three operations for both variants, independent of the growing development bench.
HARNESS_REV = '212580dccb654b8ef7b13758a13ae8995b005632'
HARNESS = {'bench/src/main.cj': '3fa8ccc596c8ba712a368ceeda6bcf4f561daf737d429c709c2a6f37e538d8e0',
           'bench/cjpm.toml': '094d52fbc519bc64b744563d8e88733380340bd17c35041f98ce603588b63108'}
HIST = '11805d6d6e40397cb97ea45a496461300647410c3dadd680a7f67558fdf0410b'
OPS = {'utf8-rune': (4096, 397312), 'path-normalize-128': (64, 32768), 'file-direct-readAt-4096': (64, 268352)}
HEADER = 'operation\titerations\telapsed_ns\tchecksum\n'

def require(ok, why):
    if not ok:
        raise SystemExit(why)

def digest(data):
    return hashlib.sha256(data).hexdigest()

def hashfile(p):
    with p.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()

def validate(text):
    rows = text.splitlines()
    require(len(rows) == 21, 'expected exactly 21 rows')
    values = {}
    for i, (op, (count, total)) in enumerate(OPS.items()):
        ns = []
        for line in rows[i*7:(i+1)*7]:
            fields = line.split('\t')
            require(len(fields) == 4 and fields[0] == op and fields[1] == str(count) and fields[3] == str(total)
                    and re.fullmatch(r'[1-9][0-9]*', fields[2]), 'invalid operation, iterations, duration or checksum')
            ns.append(int(fields[2]) / count)
        values[op] = ns
    return values

def stats(data):
    q1, _, q3 = st.quantiles(data, n=4, method='inclusive')
    return [st.median(data), q1, q3, q3-q1]

def selected(path):
    return path in ('core/cjpm.toml','linux/cjpm.toml') or path.startswith(('core/src/', 'linux/src/'))

def materialize(archive, root, candidate):
    with tarfile.open(fileobj=archive, mode='r:*') as tf:
        files = {}
        for m in tf:
            n = m.name
            p = PurePosixPath(n)
            require(not p.is_absolute() and '..' not in p.parts and str(p) == n and n not in files and (m.isfile() or m.isdir()), 'unsafe/duplicate archive member')
            files[n] = m
        sums = {}
        if candidate:
            for line in tf.extractfile(files['SHA256SUMS']).read().decode('ascii').splitlines():
                h, n = line.split('  ', 1)
                require(re.fullmatch('[0-9a-f]{64}', h) and n not in sums, 'invalid package manifest')
                sums[n] = h
        chosen = {}
        for n, m in files.items():
            if not m.isfile() or not (selected(n) or (n == 'native/liboros_linux_native.a' if candidate else n in ('linux/build_native.sh', 'LICENSE') or n.startswith('linux/native/'))):
                continue
            b = tf.extractfile(m).read()
            chosen[n] = digest(b)
            require(not candidate or sums.get(n) == chosen[n], 'candidate input differs from internal manifest')
            p = root/n
            p.parent.mkdir(parents=True,exist_ok=True)
            p.write_bytes(b)
        return chosen

def build_variants(repo, archive_copy, roots, harness, capture, logged, current=False):
    inputs, artifacts, executables = {}, {}, {}
    for v,root in roots.items():
        candidate=(v=='candidate'); root.mkdir()
        if candidate:
            with archive_copy.open('rb') as f:
                inputs[v]=materialize(f,root,True)
        else:
            git_tar=capture(['git','archive','--format=tar',BASE,'core','linux','LICENSE'],repo)
            inputs[v]=materialize(io.BytesIO(git_tar),root,False)
            logged(['bash','linux/build_native.sh','native'],root,'HEAD-native.log')
        for n,b in harness.items():
            p=root/n; p.parent.mkdir(parents=True,exist_ok=True); p.write_bytes(b)
        target=root/'target'; native=root/'native'; archive=native/'liboros_linux_native.a'
        require(archive.is_file() and not any(native.glob('*.so*')), 'expected private static native archive only')
        logged(['cjpm','build','-V','--target-dir',str(target)],root/'bench',v+'-build.log',{'OROS_NATIVE_DIR':str(native)})
        exe=target/'release/bin/main'; symbols=capture(['nm','-g','--defined-only',exe]).decode(); deps=capture(['readelf','-d',exe]).decode()
        required=['ol_engine_new','ol_file_dispose']
        lib_symbols=capture(['nm','-g','--defined-only',archive]).decode()
        require(all(re.search(r'\bT '+s+'$',t,re.M) for s in required for t in (symbols,lib_symbols)),'production native definitions missing in archive or executable')
        needed=re.findall(r'\(NEEDED\).*?\[(.*?)\]',deps); require(needed and not any('oros' in s for s in needed),'unexpected dynamic Oros dependency')
        buildlog=(root.parent/(v+'-build.log')).read_text(errors='replace')
        import shlex
        links=[shlex.split(line.split(' cjc ',1)[1]) for line in buildlog.splitlines() if line.startswith('Compiling package `oros_delivery_bench`:') and ' cjc ' in line]
        require(len(links)==1 and any(links[0][i:i+3]==['-L',str(native),'-loros_linux_native'] for i in range(len(links[0]))),'missing selected archive search/link option in executable command')
        profiles=json.loads((target/'.cjpm-history').read_bytes())['resolves']
        static_profiles=[row for row in profiles if row['output-type']=='static']
        static=len(static_profiles)
        expected_libs={'lib'+row['fullName']+'.a' for row in static_profiles}
        produced_libs={p.name for p in (target/'release').rglob('*.a')}
        explicit_opts=sorted({f"{row['rootPackageName']}:{row['compile-option']}"
                              for row in profiles if row['compile-option'] or row['native-compile-option']})
        if current and candidate:
            ok_opts=(all(row['native-compile-option']=='' for row in profiles) and
                     all(row['compile-option']=='-O2' for row in static_profiles) and
                     all(not row['compile-option'] for row in profiles if row['output-type']!='static') and
                     explicit_opts==['oros:-O2','oros_linux:-O2'])
        else:
            ok_opts=all(not row['compile-option'] and not row['native-compile-option'] for row in profiles)
        require(static>0 and static+1==len(profiles) and produced_libs==expected_libs and
                ok_opts and
                not any(re.fullmatch(r'-O\S*|-g',arg) for arg in links[0]),'unexpected resolved compiler profile or produced static library set')
        artifacts[v]={'native_sha256':hashfile(archive),'executable_sha256':hashfile(exe),'defined_native_symbols':required,
                      'native_source':'supplied archive member' if candidate else 'pinned baseline production build_native.sh',
                      'dynamic_oros_libraries':[], 'release_target':True, 'cjc_static_packages':static,'cjc_executables':1,
                      'explicit_package_compile_options':explicit_opts, 'explicit_entry_cjc_optimization_and_debug_flags':[], 'native_link_flags':['-L','<variant-native-dir>','-loros_linux_native']}
        executables[v]=exe
    return inputs, artifacts, executables


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for key in ('repo','archive','archive-sha256','out'):
        ap.add_argument('--'+key, required=True)
    ap.add_argument('--current', action='store_true', help='use measured Daily and pinned release harness')
    a = ap.parse_args()
    repo, arc, out = map(lambda x: Path(x).resolve(), (a.repo,a.archive,a.out))
    os.umask(0o077)
    require(platform.system() == 'Linux' and platform.machine() == 'x86_64', 'expected Linux x86_64')
    require(not out.is_relative_to(repo) and out.parent.is_dir(), 'new output directory must be outside checkout')
    fs = sp.check_output(['stat','-f','-c','%T',out.parent],text=True).strip()
    require(fs not in ('tmpfs','ramfs') and shutil.disk_usage(out.parent).free > 256*1024**2,'need disk-backed private workspace with >256 MiB free')
    out.mkdir(mode=0o700)
    private = out/'private'; private.mkdir()
    tmp = private/'tmp'; tmp.mkdir()
    home = private/'home'; home.mkdir()
    env = os.environ.copy()
    env.update(TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp), HOME=str(home), CJPM_HOME=str(home/'.cjpm'),
               XDG_CACHE_HOME=str(home/'.cache'), LC_ALL='C', DISABLE_ZOXIDE='1')
    env.pop('LD_PRELOAD',None)
    for k in ('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES'):
        env.pop(k,None)
    def capture(cmd, cwd=private):
        return sp.check_output(cmd,cwd=cwd,env=env,stderr=sp.DEVNULL)
    def logged(cmd, cwd, log, extra=None):
        with (private/log).open('wb') as f, (private/(log+'.stderr')).open('wb') as err:
            result = sp.run(cmd,cwd=cwd,env=env | (extra or {}),stdout=f,stderr=err)
        require(result.returncode == 0, 'failed; see private/'+log)
    cjc = capture(['cjc','-v']).decode().strip(); cjpm = capture(['cjpm','-v']).decode().strip()
    version = re.fullmatch(r'Cangjie Compiler: (1\.3\.0(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?) \(cjnative\)\n'
                           r'Target: x86_64-unknown-linux-gnu', cjc)
    require(version and (a.current or version[1] == '1.3.0-alpha.20261126001016')
            and re.fullmatch(r'Cangjie Project Manager: [0-9.a-zA-Z-]+',cjpm), 'wrong compiler, target or package manager')
    hist = (repo/'bench/baseline.tsv').read_bytes(); require(digest(hist)==HIST and hist.startswith(HEADER.encode()), 'wrong historical raw baseline')
    hist_body=hist[len(HEADER):]; historical=validate(hist_body.decode())
    require(digest(hist_body)=='68f8c0b2f7a6b2f4227ec21bbf79905f7ac33c75d353fda9271ea2ba2f09a9b5', 'historical raw payload mismatch')
    harness = {n: capture(['git', 'show', f'{HARNESS_REV}:{n}'], repo) if a.current else (repo/n).read_bytes()
               for n in HARNESS}
    require({n:digest(b) for n,b in harness.items()}==HARNESS,'benchmark harness has changed; review before using')
    roots = {v:private/v for v in ('HEAD','candidate')}
    archive_copy=private/'candidate.tar'; shutil.copyfile(arc,archive_copy)
    require(re.fullmatch('[0-9a-f]{64}',a.archive_sha256) and hashfile(archive_copy)==a.archive_sha256,'trusted archive hash mismatch')
    if a.current:
        with tarfile.open(archive_copy, 'r:') as package:
            expected = f'Oros for the pinned Linux x86_64 Cangjie Daily {version[1]}\n'
            require(package.extractfile('README.txt').readline() == expected.encode(), 'archive SDK differs from compiler')
    inputs, artifacts, executables = build_variants(repo, archive_copy, roots, harness, capture, logged, current=a.current)
    fixture=private/'input'; fixture.write_bytes(b'a'*4096)
    raw=['round\tvariant\tbatch\t'+HEADER.rstrip()]; per_run=['round\tvariant\toperation\tmedian_ns_op\tq1_ns_op\tq3_ns_op\tiqr_ns_op']; medians={v:{op:[] for op in OPS} for v in roots}
    for rnd,letter in enumerate('ABBABAAB',1):
        v='HEAD' if letter=='A' else 'candidate'
        with (private/f'run-{rnd}.stderr').open('wb') as err:
            run=sp.run([executables[v],fixture],cwd=roots[v],env=env,stdout=sp.PIPE,stderr=err,timeout=60,check=True)
        text=run.stdout.decode('ascii'); values=validate(text)
        require(fixture.read_bytes()==b'a'*4096,'input mutated')
        for i,line in enumerate(text.splitlines()): raw.append(f'{rnd}\t{v}\t{i%7+1}\t{line}')
        for op,val in values.items():
            numbers=stats(val); medians[v][op].append(numbers[0]); per_run.append('\t'.join([str(rnd),v,op,*[f'{x:.6f}' for x in numbers]]))
    public=out/'public'; public.mkdir()
    def table(name,lines): (public/name).write_text('\n'.join(lines)+'\n')
    table('paired.tsv',raw); table('per-process.tsv',per_run)
    summary=['variant\tunit\tn\toperation\tmedian_ns_op\tq1_ns_op\tq3_ns_op\tiqr_ns_op']
    for v,unit,d in [('historical-HEAD','batch',historical),*((v,'process-median',d) for v,d in medians.items())]:
        for op,val in d.items(): summary.append('\t'.join([v,unit,str(len(val)),op,*[f'{x:.6f}' for x in stats(val)]]))
    table('summary.tsv',summary)
    for v,inp in inputs.items(): table(v+'-inputs.sha256',[h+'  '+n for n,h in sorted(inp.items())])
    (public/'historical-baseline.tsv').write_bytes(hist)
    record={'scope':'Local replay only; no general speedup, regression, causality or qualification claim.', 'compiler':cjc.splitlines(), 'cjpm':cjpm,
            'build':('cjpm build -V --target-dir <fresh-target>; default release; no -g, -i or added optimization flags; HEAD unoptimized baseline, candidate static dependency manifests set compile-option = "-O2"'
                     if a.current else
                     'cjpm build -V --target-dir <fresh-target>; default release; no -g, -i or added optimization flags; both dependency manifests static'),
            'target':'Linux x86_64', 'baseline_commit':BASE, 'candidate_tar_sha256':a.archive_sha256,
            'harness_external_sha256':HARNESS,'historical_baseline_tsv_sha256':HIST,'historical_headerless_sha256':digest(hist_body),
            'fixture_sha256':hashfile(fixture),'protocol':'ABBA BAAB; A=fresh baseline; B=fresh candidate. Same fixture and harness. Each process: per op 1 excluded warmup then 7 checksummed batches. Not cold filesystem cache or timed startup.',
            'statistics':'elapsed_ns / iterations per batch; inclusive linear quantiles; IQR = Q3-Q1; per-process summary of 7 batches, replay summary of four process medians per variant. Historical single process stays separate.',
            'checksums':{k:{'iterations':v[0],'checksum':v[1]} for k,v in OPS.items()},'artifacts':artifacts}
    (public/'receipt.json').write_text(json.dumps(record,indent=2,sort_keys=True)+'\n')
    table('SHA256SUMS',[hashfile(p)+'  '+p.name for p in sorted(public.iterdir())])
    print('Validated 2 fresh release builds, 8 processes and 168 timed batches; public/summary.tsv contains the results.')

if __name__=='__main__': main()
