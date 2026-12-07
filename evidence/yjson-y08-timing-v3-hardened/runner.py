"""Acquire v3 evidence. The host worker, not this module, owns the campaign claim."""
import csv
from hashlib import sha256 as sha256_bytes
from fractions import Fraction
from hashlib import file_digest
import json
import os
import math
import re
from pathlib import Path
import runpy
import selectors
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate

CONTROL = Path('/bench/control')
BUNDLE = Path('/bench/bundle')
OUT = Path('/bench/out')
APPROVAL = Path('/bench/approval.tsv')
CPU = Path('/sys/devices/system/cpu')
ENV = gate.ENV
MS = 1_000_000
SECOND = 1000 * MS
SLOT = struct.Struct('<16Q')
FREQ_FIELDS = ('tick','scheduled_ns','read_begin_ns','read_end_ns','khz')
REFERENCE = CONTROL / 'reference'
PREFLIGHT = (
    ('value','small','render-stream','baseline'), ('value','small','render-stream','candidate'),
    ('typed-dom','small','typed-render','baseline'), ('typed-dom','small','typed-render','candidate'),
    ('native','small','custom-parse','baseline'), ('native','small','custom-parse','candidate'),
    ('exact','exact','parse-exact-memory','candidate'), ('exact','exact','parse-exact-stream','candidate'),
)


def require(condition, explanation):
    if not condition:
        raise ValueError(explanation)


def now():
    return time.monotonic_ns()


def before(deadline, scope):
    remaining = deadline - now()
    if remaining <= 0:
        raise TimeoutError(f'{scope} deadline')
    return remaining / SECOND


def container_facts():
    """Facts only the live container can observe; the receipt binds their digest."""
    mounts={}
    for line in Path('/proc/self/mountinfo').read_text().splitlines():
        left,right=line.split(' - ',1)
        fields=left.split()
        target=fields[4]
        if target in ('/bench/control','/bench/bundle','/bench/approval.tsv'):
            options=fields[5].split(',')
            mounts[target]=dict(options=sorted(options),read_only='ro' in options,
                                mounted=True)
    return dict(schema='oros-y08-timing-hardened-container-v1',
                containerenv=Path('/run/.containerenv').is_file(),
                environment='canonical',mounts=mounts)


def verify_mounted_control(manifest_bytes):
    """Verify members against the exact manifest bytes whose digest was approved.

    Reading the file again would let a host swap in a matching replacement between
    the approval digest and this check. The same bytes object drives the digest,
    member verification and the receipt.
    """
    rows=[]
    for line in manifest_bytes.decode().splitlines():
        if not line.strip():
            continue
        parsed=re.fullmatch(r'([a-f0-9]{64}) [ *](.+)',line)
        require(parsed is not None,'mounted control manifest line')
        rows.append(parsed.groups())
    require(rows,'mounted control manifest empty')
    names=set()
    for checksum,name in rows:
        relative=Path(name)
        # sha256sum may emit "./name"; reject aliases, parent references and
        # absolute paths before resolving files under the mounted control.
        normalized=name.removeprefix('./')
        require(not relative.is_absolute() and '..' not in relative.parts and
                normalized == relative.as_posix() and normalized != '.',
                'mounted control manifest path')
        require(normalized not in names,'mounted control manifest duplicates')
        names.add(normalized)
        target=CONTROL/relative
        require(target.is_file() and not target.is_symlink(),
                f'mounted control member missing: {name}')
        require(digest(target)==checksum,f'mounted control member changed: {name}')
    return len(rows)


REQUIRED_MOUNTS=('/bench/control','/bench/bundle','/bench/approval.tsv')


def require_container(facts):
    """The admission predicate; a refusal records which of these failed."""
    require(facts['containerenv'] is True,'container runtime evidence missing')
    require(set(facts['mounts'])==set(REQUIRED_MOUNTS),'container mount inventory')
    for target in REQUIRED_MOUNTS:
        entry=facts['mounts'][target]
        require(entry.get('mounted') is True,f'{target} is not mounted in the container')
        require(entry['read_only'] is True,f'{target} is not mounted read-only in the container')


def digest(path):
    with path.open('rb') as stream:
        return file_digest(stream,'sha256').hexdigest()


def terminate(process):
    """Retire the whole process group and return the actual wait status."""
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    return process.wait(timeout=5)


IO_INTERRUPTS = {signal.SIGINT, signal.SIGTERM}


def restore_io_mask(mask, primary):
    try:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
    except BaseException as interruption:
        if primary is None:
            raise
        # Synthetic hold deliberately consumes a timeout. A cancellation
        # arriving while that child is reaped must still stop the campaign.
        if isinstance(primary, TimeoutError):
            raise interruption from primary
        primary.add_note(f'Additional interruption while restoring signals: {type(interruption).__name__}')


def write_pipe_output(sink, data):
    count = sink.write(data)
    if count == len(data):
        return
    view = memoryview(data)
    while True:
        if not count:
            raise OSError('output sink made no progress')
        view = view[count:]
        if not view:
            return
        count = sink.write(view)


def collect_child(process, deadline, sinks, handoff, observed=None):
    """Drain raw pipes plus the one-writer CLOEXEC witness; include closure in the deadline.

    `observed` receives the exec-witness EOF and reaped status as soon as they are
    known, so a caller that aborts still holds the truth about this child.
    """
    if observed is None:
        observed = {}
    with selectors.DefaultSelector() as selector:
        for source, sink in sinks:
            os.set_blocking(source.fileno(), False)
            selector.register(source, selectors.EVENT_READ, sink)
        os.set_blocking(handoff, False)
        selector.register(handoff, selectors.EVENT_READ, None)
        eof = None
        while selector.get_map():
            events = selector.select(before(deadline, 'child'))
            for key, _ in sorted(events, key=lambda event: event[0].data is not None):
                # A nonblocking pipe read consumes bytes/EOF immediately. Do
                # not allow a pending signal to land before their observation
                # is recorded or those bytes are accounted for by the sink.
                mask = signal.pthread_sigmask(signal.SIG_BLOCK, IO_INTERRUPTS)
                primary = None
                try:
                    try:
                        data = os.read(key.fd, 65536)
                    except BlockingIOError:
                        continue
                    if data:
                        require(key.data is not None, 'nonempty exec witness')
                        write_pipe_output(key.data, data)
                    else:
                        if key.data is None:
                            eof = now()
                            observed['eof_ns'] = eof
                        selector.unregister(key.fileobj)
                except BaseException as error:
                    primary = error
                    raise
                finally:
                    restore_io_mask(mask, primary)
        status = process.wait(timeout=before(deadline, 'child'))
        observed['status'] = status
        observed['reap_ns'] = now()
        before(deadline, 'child')
        require(eof is not None, 'missing exec witness')
        return status, eof


def frequency_coverage(path, start, end):
    """Check the worst possible gaps, not time spent inside sysfs reads."""
    reads = []
    previous = 0
    origin = None
    with path.open(newline='') as stream:
        table = csv.reader(stream, delimiter='\t')
        require(tuple(next(table)) == FREQ_FIELDS, 'frequency header')
        for i, row in enumerate(table):
            require(len(row) == 5 and int(row[0]) == i, 'frequency tick sequence')
            scheduled = int(row[1])
            if origin is None:
                origin = scheduled
            require(scheduled == origin + i * MS, 'frequency tick schedule')
            if row[4] == 'skip':
                require(row[2:4] == ['-', '-'], 'skip frequency record')
                continue
            a,b = map(int, row[2:4])
            require(scheduled <= a <= b and previous <= a, 'frequency read ordering')
            previous = b
            if row[4] == 'error':
                continue
            khz = int(row[4])
            require(khz > 0, 'frequency value')
            if start <= a and b <= end and b-a <= MS//2:
                reads.append((i, a, b, khz))
    require(len(reads) >= 2, 'frequency coverage: fewer than two reads')
    gaps = [reads[0][2]-start, end-reads[-1][1]]
    gaps.extend(r[2]-p[1] for p,r in zip(reads,reads[1:]))
    gap = max(gaps)
    require(gap <= 3*MS, 'frequency coverage: gap exceeds 3 ms')
    values = [r[3] for r in reads]
    return dict(frequency_indices=[r[0] for r in reads], frequency_count=len(values),
                frequency_min_khz=min(values), frequency_median_khz=statistics.median(values),
                frequency_max_khz=max(values), frequency_gap_ns=gap)


def await_observer(process, fd, deadline):
    os.set_blocking(fd, False)
    with selectors.DefaultSelector() as selector:
        selector.register(fd, selectors.EVENT_READ)
        if not selector.select(before(deadline, 'observer readiness')):
            raise TimeoutError('observer readiness deadline')
        before(deadline, 'observer readiness')
        require(os.read(fd, 1) == b'1' and process.poll() is None, 'observer exited before ready')
        before(deadline, 'observer readiness')


def stop_observer(process, deadline):
    require(process.poll() is None, 'observer died during window')
    process.terminate()
    require(process.wait(timeout=before(deadline, 'lane or preflight item')) == 0, 'observer exit')
    before(deadline, 'lane or preflight item')


def read_slot(raw, sites, eof, duration, instrumented):
    (first, second, idle_start, idle_end, spin_start, spin_end, cpu_start, cpu_end,
     mark, primer_bound, child_bound, hits, begin, end, begin_pc, end_pc) = SLOT.unpack(raw)
    # The EOF is the CLOEXEC handoff witness taken at exec, so it precedes the
    # measured clock begin; it is not an end-of-run timestamp.
    require((first, second)==sites and primer_bound == 1 and idle_start>0 and idle_end<=spin_start<=spin_end<=mark<=eof,
            'priming and handoff order')
    require(40*MS <= idle_end-idle_start <= 45*MS and 40*MS <= cpu_end-cpu_start <= 41*MS and
            cpu_end-cpu_start <= spin_end-spin_start <= 60*MS, 'priming bounds')
    require(mark-spin_end<=2*MS and eof-spin_end<=5*MS, 'handoff bounds')
    if instrumented:
        require(child_bound == 1 and hits == 2 and (begin_pc,end_pc)==sites and mark<=begin<end and end-begin==duration,
                'clock return points, binding or exact duration')
    else:
        require(not any((hits,begin,end,child_bound,begin_pc,end_pc)), 'stock arm recorded boundaries')
    return dict(prime_idle_ns=idle_end-idle_start, prime_cpu_ns=cpu_end-cpu_start,
                prime_wall_ns=spin_end-spin_start, prime_end_ns=spin_end, exec_mark_ns=mark, eof_ns=eof,
                begin_ns=begin if instrumented else None, end_ns=end if instrumented else None)


def witness(raw_path, mode, guard, work):
    tag,count,duration,input_checksum,work_checksum = raw_path.read_text().strip().split('\t')
    require((tag,count,input_checksum,work_checksum)==(mode,'48',guard,work) and int(duration)>0,
            'stdout count, checksum or duration')
    return int(duration)


def retire_and_record(path, error, child, observed, sinks):
    """Retire the child, persist known facts, then drain best-effort.

    Facts are written before draining so a failing output sink cannot destroy the
    reaped status or an already observed exec witness. Further interrupts are
    deferred across the single cleanup wait and the record write.
    """
    blocked = signal.pthread_sigmask(signal.SIG_BLOCK, IO_INTERRUPTS)
    try:
        retired = 'reap_ns' in observed
        status = observed.get('status')
        if child is not None:
            try:
                status = terminate(child)
                retired = True
                # The cleanup wait is a real retirement; stamp it so a timeout
                # after a successful kill is not recorded as an open child.
                observed.setdefault('reap_ns', now())
            except Exception as cleanup:
                error.add_note(f'Child retirement failed: {cleanup}')
        try:
            save_abort(path, error, status, retired, observed)
        except OSError as cleanup:
            error.add_note(f'Exit evidence could not be published: {cleanup}')
        for src, dst in sinks:
            if src is None or src.closed or dst.closed:
                continue
            try:
                os.set_blocking(src.fileno(), False)
                while True:
                    try:
                        block = os.read(src.fileno(), 65536)
                    except BlockingIOError:
                        break
                    if not block:
                        break
                    write_pipe_output(dst, block)
            except (OSError, ValueError) as cleanup:
                error.add_note(f'Output drain failed: {cleanup}')
    finally:
        restore_io_mask(blocked, error)


def publish_json(path, value):
    publish_text(path, json.dumps(value, sort_keys=True) + '\n')


def publish_text(path, text):
    """Atomically publish a text record; a failed write leaves only `.part`."""
    staging = path.with_name(path.name + '.part')
    with staging.open('w') as stream:
        stream.write(text)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(staging, path)


def save_exit(path, value):
    """Publish exit evidence once; a retried window keeps its first record."""
    target = path/'exit.json'
    if target.exists():
        return
    publish_json(target, value)


def save_abort(path, error, status, retired, observed):
    """Persist the reaped status and any observed exec EOF before propagating a fault.

    A window that never reached `record.json` is still evidence: the runner writes
    the actual retirement outcome, whether it was a timeout, and the error class.
    """
    save_exit(path, dict(status=status, retired=retired,
                         eof_ns=observed.get('eof_ns'),
                         reap_ns=observed.get('reap_ns'),
                         timed_out=isinstance(error, TimeoutError),
                         error=type(error).__name__))


def run_tracked_child(path, deadline, launch):
    """Own the child and its pipes until actual exit evidence is durable."""
    r = w = -1
    child = out = err = primary = None
    sinks = ()
    observed = {}
    blocked = signal.pthread_sigmask(signal.SIG_BLOCK, IO_INTERRUPTS)
    try:
        r, w = os.pipe2(os.O_CLOEXEC)
        out = (path/'stdout').open('xb', buffering=0)
        err = (path/'stderr').open('xb', buffering=0)
        child = launch(w)
        sinks = ((child.stdout, out), (child.stderr, err))
        os.close(w)
        w = -1
        # A pending interruption may land in restoration itself. The handle
        # and both sinks already belong to the handler below.
        restore_io_mask(blocked, None)
        status, eof = collect_child(child, deadline, sinks, r, observed)
        signal.pthread_sigmask(signal.SIG_BLOCK, IO_INTERRUPTS)
        save_exit(path, dict(status=status, eof_ns=eof, reap_ns=observed['reap_ns']))
        return status, eof
    except BaseException as error:
        primary = error
        retire_and_record(path, error, child, observed, sinks)
        raise
    finally:
        signal.pthread_sigmask(signal.SIG_BLOCK, IO_INTERRUPTS)
        try:
            if child is not None:
                child.stdout.close()
                child.stderr.close()
            if out is not None:
                out.close()
            if err is not None:
                err.close()
            if r >= 0:
                os.close(r)
            if w >= 0:
                os.close(w)
        finally:
            restore_io_mask(blocked, primary)


def scope_window(path, job, sites, fixture, instrumented, lane_deadline):
    before(lane_deadline, 'lane or preflight item')
    path.mkdir(mode=0o700)
    elf = BUNDLE / 'bin' / job['elf']
    env = {**ENV, 'cjHeapSize':'128mb'}
    preload = str(CONTROL/'clock.so') if instrumented else '-'
    publish_json(path/'request.json',
                 {**job, 'instrumented':instrumented, 'argv':[str(elf),job['mode'],str(fixture),'48'],
                  'env':{**env,'LD_PRELOAD':preload} if instrumented else env})
    observer = None
    with (path/'slot.bin').open('w+b') as storage:
        storage.write(SLOT.pack(*sites, *([0]*14)))
        storage.flush()
        try:
            if instrumented:
                ready_deadline = min(now()+5*SECOND, lane_deadline)
                ready_read,ready_write = os.pipe2(os.O_CLOEXEC)
                try:
                    with (path/'frequency.tsv').open('xb') as trace, (path/'frequency.stderr').open('xb') as err:
                        observer = subprocess.Popen([CONTROL/'observer',str(ready_write)], stdout=trace, stderr=err,
                                                    env=ENV, start_new_session=True, pass_fds=(ready_write,))
                finally:
                    os.close(ready_write)
                    if observer is None:
                        os.close(ready_read)
                try:
                    await_observer(observer, ready_read, ready_deadline)
                finally:
                    os.close(ready_read)
            def launch(handoff):
                return subprocess.Popen([CONTROL/'warm',str(storage.fileno()),str(handoff),preload,elf,
                                         job['mode'],fixture,'48'], pass_fds=(storage.fileno(),handoff),
                                        env=env, cwd=BUNDLE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        start_new_session=True)

            status,eof = run_tracked_child(path, min(now()+20*SECOND, lane_deadline), launch)
            require(status == 0, f'benchmark child exit {status}')
            if observer is not None:
                stop_observer(observer,lane_deadline)
                observer = None
            duration = witness(path/'stdout',job['mode'],job['input_checksum'],job['work_checksum'])
            storage.seek(0)
            timed = read_slot(storage.read(SLOT.size),sites,eof,duration,instrumented)
            if instrumented:
                timed.update(frequency_coverage(path/'frequency.tsv',timed['begin_ns'],timed['end_ns']))
            before(lane_deadline, 'lane or preflight item')
            publish_json(path/'record.json',dict(wall_ns=duration,**timed))
            before(lane_deadline, 'lane or preflight item')
            return duration
        finally:
            if observer is not None and observer.poll() is None:
                terminate(observer)


def load_jobs():
    fixtures = {p.stem:(p,digest(p)) for p in (CONTROL/'fixtures').glob('*.json')}
    require(set(fixtures)=={'small','edges','exact'}, 'frozen fixture inventory')
    fixture_evidence = OUT/'input-fixtures'
    fixture_evidence.mkdir(mode=0o700)
    for source,_ in fixtures.values():
        destination=fixture_evidence/source.name
        staged=destination.with_suffix('.json.part')
        shutil.copyfile(source,staged)
        staged.replace(destination)
    jobs = {}
    for lane,(binary,modes) in gate.LANES.items():
        refs = gate.read_table(REFERENCE/f'{lane}-samples.tsv',gate.SAMPLE_HEADER)
        cases = [(name,mode) for name in (('exact',) if lane=='exact' else ('small','edges')) for mode in modes]
        ordered = []
        for turn in range(11):
            rotation=turn%len(cases)
            current=cases[rotation:]+cases[:rotation]
            variants=('candidate',) if lane=='exact' else ('baseline','candidate')
            if turn%2:
                current.reverse()
                variants=variants[::-1]
            ordered.extend((name,mode,fixtures[name][1],str(turn+1),str(i),variant,'48')
                           for name,mode in current for i,variant in enumerate(variants,1))
        lanes=[]
        guards={}
        for raw, expected in zip(refs,ordered,strict=True):
            require(tuple(raw[:7])==expected, f'{lane}: reference schedule or fixture mismatch')
            name,mode,sha,pair,position,variant,count=expected
            guard,work=raw[8:]
            require(guards.setdefault((name,mode),(guard,work))==(guard,work),'frozen reference work mismatch')
            lanes.append(dict(lane=lane, fixture=name, mode=mode, variant=variant,
                              elf=f'{binary}-{"base" if variant=="baseline" else "candidate"}',
                              input_sha256=sha, input_checksum=guard, work_checksum=work, pair=pair,position=position))
        jobs[lane]=lanes
    require(sum(map(len,jobs.values()))==462,'job count')
    return jobs, {name:p for name,(p,_) in fixtures.items()}


def bind_execution():
    os.sched_setaffinity(0,{37})
    require(os.sched_getaffinity(0)=={37},'collector CPU')
    topology={}
    for i in (36,37):
        base=CPU/f'cpu{i}'
        siblings=(base/'topology/thread_siblings_list').read_text().strip()
        topology[i]=dict(siblings=siblings, policy=(base/'cpufreq').resolve().name,
                         related_cpus=(base/'cpufreq/related_cpus').read_text().strip())
    require(topology[36]['siblings']=='36,84' and topology[37]['siblings']=='37,85', 'distinct CPU topology')
    publish_json(OUT/'topology.json',topology)
    sites={}
    for elf,sha,begin,end in gate.read_table(CONTROL/'clock-sites.tsv',('elf','sha256','begin_pc','end_pc')):
        require(elf not in sites and digest(BUNDLE/'bin'/elf)==sha, 'clock-site ELF identity')
        sites[elf]=(int(begin,16),int(end,16))
    require(set(sites)=={p.name for p in (BUNDLE/'bin').iterdir()}, 'clock-site inventory')
    return sites


def preflight(jobs,fixtures,sites):
    root=OUT/'preflight'
    root.mkdir(mode=0o700)
    with (root/'items.tsv').open('x',newline='',buffering=1) as stream:
        ledger=csv.writer(stream,delimiter='\t',lineterminator='\n')
        ledger.writerow(('item','elf','fixture','mode','ratio','status'))
        for i,item in enumerate(PREFLIGHT,1):
            deadline=now()+600*SECOND
            lane,fixture,mode,variant=item
            path=root/f'{i:02d}'
            path.mkdir(mode=0o700)
            job=next(j for j in jobs[lane] if (j['fixture'],j['mode'],j['variant'])==(fixture,mode,variant))
            times={False:[],True:[]}
            for j in range(8):
                for k,full in enumerate((False,True) if j%2==0 else (True,False),1):
                    result=scope_window(path/f'{2*j+k:02d}',job,sites[job['elf']],fixtures[fixture],full,deadline)
                    times[full].append(result)
            ratio=Fraction(statistics.median_low(times[True])+statistics.median_high(times[True]),
                           statistics.median_low(times[False])+statistics.median_high(times[False]))
            status='pass' if Fraction(99,100)<=ratio<=Fraction(101,100) else 'perturbation'
            before(deadline, 'preflight item')
            ledger.writerow((i,job['elf'],fixture,mode,f'{float(ratio):.12f}',status))
            before(deadline, 'preflight item')
            print(f'PREFLIGHT {i} {status} {float(ratio):.12f}',flush=True)
            if status!='pass':
                return status, f'{job["elf"]}/{fixture}/{mode}: full versus stock ratio {float(ratio):.12f}'
    return 'pass','eight preflight items passed'


def summarize_validated(path, records):
    require(len(records)==22, 'case inventory incomplete')
    def fmt(v):
        return '-' if v is None else f'{float(v):.12f}'
    gate.write_table(path/'cases.tsv',gate.CASE_HEADER,(
        (*r[:3],fmt(Fraction(r[3],48) if r[3] is not None else None),fmt(Fraction(r[4],48)),fmt(r[5]),
         fmt(math.sqrt(r[6]) if r[6] is not None else None),fmt(math.sqrt(r[7])),r[8]) for r in records))
    cv2=[max(r[6] or 0,r[7]) for r in records]
    return (gate.attempt_status([r[-1] for r in records]),fmt(max(r[5] for r in records if r[5] is not None)),
            fmt(math.sqrt(max(cv2))),sum(cv>Fraction(1,400) for cv in cv2))


def formal(jobs, fixtures, sites):
    root=OUT/'timing'
    root.mkdir(mode=0o700)
    with (root/'attempts.tsv').open('x',newline='',buffering=1) as stream:
        ledger=csv.writer(stream,delimiter='\t',lineterminator='\n')
        ledger.writerow(gate.LEDGER_HEADER)
        for number in range(1,gate.MAX_ATTEMPTS+1):
            path=root/f'attempt-{number:02d}'
            path.mkdir(mode=0o700)
            count=0
            ratio=cv=noisy='-'
            try:
                gate.check_bundle()
                validated=[]
                for lane, entries in jobs.items():
                    deadline=now()+600*SECOND
                    section=path/lane
                    section.mkdir(mode=0o700)
                    for job in entries:
                        name=job['fixture']
                        if not (section/f'{name}.json').exists():
                            shutil.copyfile(fixtures[name],section/f'{name}.json')
                    with (section/'samples.tsv').open('x',newline='',buffering=1) as output:
                        records=csv.writer(output,delimiter='\t',lineterminator='\n')
                        records.writerow(gate.SAMPLE_HEADER)
                        for i,job in enumerate(entries,1):
                            name=job['fixture']
                            wall=scope_window(section/f'{i:03d}',job,sites[job['elf']],fixtures[name],True,deadline)
                            count+=1
                            records.writerow((name,job['mode'],job['input_sha256'],job['pair'],job['position'],
                                              job['variant'],48,wall,job['input_checksum'],job['work_checksum']))
                    validated.extend(gate.classify(path,REFERENCE,lane))
                    before(deadline, 'lane')
                gate.check_bundle()
                require(count==462, 'formal observation count')
                status,ratio,cv,noisy=summarize_validated(path,validated)
                if status=='pass':
                    gate.bind()
                    try:
                        gate.allocate(path)
                    finally:
                        os.sched_setaffinity(0,{37})
            except BaseException:
                ledger.writerow((number,count,'invalid',ratio,cv,noisy))
                raise
            ledger.writerow((number,count,status,ratio,cv,noisy))
            print(f'COHORT {number} {status} ratio={ratio} cv={cv}',flush=True)
            if gate.next_action(status,number)=='stop':
                break
    return status,f'{number} formal attempt(s); final ratio {ratio} CV {cv}'


def check_approval(exec_sha, archive_sha):
    manifest=CONTROL/'SHA256SUMS'
    require(manifest.is_file() and not manifest.is_symlink(),
            'mounted control manifest missing')
    manifest_bytes=manifest.read_bytes()
    require(sha256_bytes(manifest_bytes).hexdigest()==exec_sha,
            'executor manifest mismatch')
    require(len(archive_sha)==64 and all(c in '0123456789abcdef' for c in archive_sha), 'invalid control archive digest')
    design=digest(CONTROL/'design.sha256')
    lines=('scope\tvalue',f'design-manifest\t{design}',f'executable-manifest\t{exec_sha}',f'control-archive\t{archive_sha}',
           'clock-correctness\tapproved','evidence-custody\tapproved','authorization\tpreflight-then-formal')
    require(APPROVAL.read_bytes()==('\n'.join(lines)+'\n').encode(),
            'missing or mismatched independent execution approval')
    return manifest_bytes, design


def main(args):
    if args==['synthetic-only']:
        require(dict(os.environ)==ENV, 'noncanonical controller environment')
        os.sched_setaffinity(0,{37})
        runpy.run_path(str(CONTROL/'test_synthetic.py'))['actual_bound_tests'](OUT/'synthetic')
        print('PASS synthetic ELF only',flush=True)
        return 0
    require(len(args)==3 and args[0]=='campaign', 'usage: runner.py synthetic-only | campaign EXEC_SHA CONTROL_ARCHIVE_SHA')
    phase='preflight'
    # Receipt state must exist before any fallible check, so a refused mount can
    # still record its verdict instead of raising an unbound-name error.
    inputs_verified=False
    try:
        require(dict(os.environ)==ENV, 'noncanonical controller environment')
        facts=container_facts()
        try:
            require_container(facts)
        except ValueError as error:
            # A failed container admission is still a container-side result: it is
            # recorded before any workload evidence so a host-side launch failure
            # can never be mistaken for a verified mount or a checked workload.
            publish_json(OUT/'container.json',
                         dict(facts,admitted=False,detail=str(error)))
            raise
        publish_json(OUT/'container.json',
                     dict(facts,admitted=True,
                          detail='read-only mounts and runtime evidence verified'))
        publish_text(OUT/'container-started','admitted\n')
        manifest_bytes, design=check_approval(args[1],args[2])
        require(all(os.statvfs(path).f_flag & os.ST_RDONLY for path in (BUNDLE,CONTROL,CONTROL/'fixtures')),
                'workload and fixture mounts must be read-only')
        verify_mounted_control(manifest_bytes)
        gate.check_bundle()
        inputs_verified=True
        sites=bind_execution()
        jobs,fixtures=load_jobs()
        runpy.run_path(str(CONTROL/'test_synthetic.py'))['actual_bound_tests'](OUT/'synthetic')
        status,detail=preflight(jobs,fixtures,sites)
        if status=='pass':
            phase='formal'
            status,detail=formal(jobs,fixtures,sites)
    except (OSError,ValueError,RuntimeError,KeyError,StopIteration,subprocess.SubprocessError) as error:
        status,detail='invalid',str(error)
        for note in getattr(error, '__notes__', ()):
            print(note, file=sys.stderr, flush=True)
    publish_json(OUT/'campaign.json',dict(phase=phase,status=status,detail=detail))
    # The receipt asserts that this container verified its mounts, manifests and
    # workload. It is written only after those checks passed; a refused admission
    # or a rejected bundle leaves container.json as failure evidence alone.
    if inputs_verified and (OUT/'container.json').is_file():
        # The receipt is written by this container process after the mount and
        # workload checks; the host never writes it, so it cannot stand in for one.
        fields={key:value for key,value,_ in
                list(csv.reader((CONTROL/'inputs.tsv').read_text().splitlines(), delimiter='\t'))[1:]}
        receipt=('scope\tvalue\n'
                 f'workload-tar\t{fields["workload-tar-sha256"]}\n'
                 f'control-manifest\t{args[1]}\n'
                 f'container-image\t{fields["container-image-id"]}\n'
                 f'design-manifest\t{design}\n'
                 f'container-context\t{digest(OUT/"container.json")}\n')
        publish_text(OUT/'input-verified.tsv', receipt)
    return 0 if status=='pass' else 2


if __name__=='__main__':
    raise SystemExit(main(sys.argv[1:]))
