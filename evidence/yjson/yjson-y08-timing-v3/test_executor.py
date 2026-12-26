"""Synthetic control checks; never loads a qualification workload."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0,str(Path(__file__).resolve().parent))
import runner as v3


class ControlTests(unittest.TestCase):
    def test_preflight_inventory(self):
        import verify
        self.assertEqual(verify.PREFLIGHT_ITEMS,v3.PREFLIGHT)
        self.assertEqual(len(v3.PREFLIGHT),8)
        self.assertEqual([item[3] for item in v3.PREFLIGHT if item[0]=='exact'],['candidate','candidate'])

    def test_frequency_worst_case(self):
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/'reads.tsv'
            def write(rows):
                path.write_text('\t'.join(v3.FREQ_FIELDS)+'\n'+'\n'.join('\t'.join(map(str,r)) for r in rows)+'\n')
            m=v3.MS
            write([(0,0,0,6*m,3500000),(1,m,6*m,12*m,3500000)])
            with self.assertRaisesRegex(ValueError,'fewer than two'):
                v3.frequency_coverage(path,0,12*m)
            write([(0,0,0,0,3500000),(1,m,'-','-','skip'),(2,2*m,'-','-','skip'),
                   (3,3*m,3*m,3*m,3600000),(4,4*m,4*m,4*m,3600000)])
            report=v3.frequency_coverage(path,0,4_658_775)
            self.assertEqual((report['frequency_indices'],report['frequency_gap_ns']),([0,3,4],3*m))
            with self.assertRaisesRegex(ValueError,'gap exceeds'):
                v3.frequency_coverage(path,0,8*m)
            write([(0,0,0,0,3500000),(1,m,3000000,3000001,3600000)])
            with self.assertRaisesRegex(ValueError,'gap exceeds'):
                v3.frequency_coverage(path,0,5*m)

    def test_silent_observer_keeps_pipe_open_but_timeout_wins(self):
        r,w=os.pipe2(os.O_CLOEXEC)
        child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)'],
                               pass_fds=(w,),start_new_session=True)
        os.close(w)
        start=v3.now()
        try:
            with self.assertRaisesRegex(TimeoutError,'observer readiness deadline'):
                v3.await_observer(child,r,start+50*v3.MS)
            self.assertLess(v3.now()-start,2*v3.SECOND)
            self.assertIsNone(child.poll())
        finally:
            os.close(r)
            v3.terminate(child)

    def test_ready_timestamp_is_checked_after_reading_token(self):
        r,w=os.pipe2(os.O_CLOEXEC)
        try:
            os.write(w,b'1')
            child=Mock()
            child.poll.return_value=None
            with patch.object(v3,'now',side_effect=[0,0,5*v3.SECOND+1]):
                with self.assertRaisesRegex(TimeoutError,'observer readiness deadline'):
                    v3.await_observer(child,r,5*v3.SECOND)
        finally:
            os.close(r)
            os.close(w)

    def test_lane_classification_cannot_run_after_its_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)
            fixture=path/'small.json'
            fixture.write_text('[]')
            clock=[0]
            def late_classifier(*_):
                clock[0]=601*v3.SECOND
                return []
            job=dict(fixture='small',elf='test-elf',mode='test',input_sha256='x',pair='1',
                     position='1',variant='baseline',input_checksum='0',work_checksum='0')
            with patch.object(v3,'OUT',path), patch.object(v3,'now',side_effect=lambda:clock[0]), \
                    patch.object(v3.gate,'check_bundle'), patch.object(v3,'scope_window',return_value=9), \
                    patch.object(v3.gate,'classify',side_effect=late_classifier):
                with self.assertRaisesRegex(TimeoutError,'lane deadline'):
                    v3.formal({'test':[job]},{'small':fixture},{'test-elf':(1,1)})
            self.assertEqual((path/'timing/attempts.tsv').read_text().splitlines()[-1],
                             '1\t1\tinvalid\t-\t-\t-')

    def test_exec_witness_and_group_timeout(self):
        with tempfile.TemporaryDirectory() as directory:
            p=Path(directory)
            for delay in (False,True):
                r,w=os.pipe2(os.O_CLOEXEC)
                code=('import os,sys,time; fd=int(sys.argv[1]); os.set_inheritable(fd,False); '
                      + ('time.sleep(60); ' if delay else '')
                      + 'os.execv(sys.executable,[sys.executable,"-c","print(1234)"])')
                child=subprocess.Popen([sys.executable,'-c',code,str(w)],pass_fds=(w,),
                                       stdout=subprocess.PIPE,stderr=subprocess.PIPE,start_new_session=True)
                os.close(w)
                try:
                    with child.stdout,child.stderr,(p/'stdout').open('wb') as out,(p/'stderr').open('wb') as err:
                        args=(child,v3.now()+((50*v3.MS) if delay else 3*v3.SECOND),
                              ((child.stdout,out),(child.stderr,err)),r)
                        if delay:
                            with self.assertRaisesRegex(TimeoutError,'child deadline'):
                                v3.collect_child(*args)
                        else:
                            status,eof=v3.collect_child(*args)
                            self.assertEqual(status,0)
                            self.assertGreater(eof,0)
                finally:
                    os.close(r)
                    if child.poll() is None:
                        v3.terminate(child)
                if not delay:
                    self.assertEqual((p/'stdout').read_text(),'1234\n')

    def test_skip_is_not_coverage_and_exact_clock_guard(self):
        m=v3.MS
        fields=[10,20,10*m,50*m,50*m,90*m,1,40*m+1,90*m+10,1,1,2,91*m,101*m,10,20]
        self.assertEqual(v3.read_slot(v3.SLOT.pack(*fields),(10,20),91*m,10*m,True)['begin_ns'],91*m)
        with self.assertRaisesRegex(ValueError,'exact duration'):
            v3.read_slot(v3.SLOT.pack(*fields),(10,20),91*m,10*m+1,True)
        with self.assertRaisesRegex(ValueError,'handoff bounds'):
            v3.read_slot(v3.SLOT.pack(*fields),(10,20),96*m,10*m,True)
        fields[12:16]=[91*m,0,10,0]
        fields[11]=1
        with self.assertRaisesRegex(ValueError,'exact duration'):
            v3.read_slot(v3.SLOT.pack(*fields),(10,20),91*m,10*m,True)


def actual_bound_tests(output):
    """Run only in the reviewed container, before starting any benchmark process."""
    output.mkdir(mode=0o700,exist_ok=False)
    first,second=(int(x,16) for x in (v3.CONTROL/'synthetic-sites.tsv').read_text().split())
    for mode in ('same','different','delay','hold'):
        path=output/mode
        path.mkdir(mode=0o700)
        sites=(first,first if mode in ('same','hold') else second)
        r,w=os.pipe2(os.O_CLOEXEC)
        with (path/'slot.bin').open('w+b') as storage,(path/'stdout').open('xb',buffering=0) as out,\
                (path/'stderr').open('xb',buffering=0) as err:
            storage.write(v3.SLOT.pack(*sites,*([0]*14)))
            storage.flush()
            try:
                deadline=v3.now()+3*v3.SECOND
                primer = 'warm-delayed' if mode=='delay' else 'warm'
                target_mode = 'different' if mode=='delay' else mode
                child=subprocess.Popen([v3.CONTROL/primer,str(storage.fileno()),str(w),v3.CONTROL/'clock.so',
                                        v3.CONTROL/'test-target',target_mode,'unused','48'], pass_fds=(storage.fileno(),w),
                                       stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=v3.ENV,start_new_session=True)
            except BaseException:
                os.close(r)
                raise
            finally:
                os.close(w)
            try:
                with child.stdout,child.stderr:
                    try:
                        code,eof=v3.collect_child(child,deadline,((child.stdout,out),(child.stderr,err)),r)
                        v3.require(mode!='hold' and code==0, f'synthetic {mode} exit {code}')
                        storage.seek(0)
                        duration=int((path/'stdout').read_text())
                        payload=storage.read(v3.SLOT.size)
                        if mode=='delay':
                            v3.save(path/'exit.json',dict(status=code,eof_ns=eof))
                            try:
                                v3.read_slot(payload,sites,eof,duration,True)
                            except ValueError as error:
                                v3.require(str(error)=='handoff bounds', f'unexpected delayed-exec rejection: {error}')
                                (path/'rejection').write_text(str(error)+'\n')
                            else:
                                raise RuntimeError('delayed native exec accepted')
                        else:
                            v3.read_slot(payload,sites,eof,duration,True)
                    except TimeoutError:
                        v3.require(mode=='hold', f'synthetic {mode} timed out')
                        v3.terminate(child)
                        storage.seek(0)
                        payload=v3.SLOT.unpack(storage.read(v3.SLOT.size))
                        v3.require(payload[11]==1 and payload[12]>0 and payload[13]==0 and payload[14]==first and
                                   (path/'stdout').read_text()=='start\n', 'killed synthetic lost its start boundary')
            finally:
                os.close(r)
                if child.poll() is None:
                    v3.terminate(child)
    (output/'verdict').write_text('pass\n')


if __name__=='__main__':
    unittest.main(exit=True)
