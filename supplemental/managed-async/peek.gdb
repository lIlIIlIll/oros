set non-stop on
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
handle SIGUSR1 SIGUSR2 nostop noprint pass
start
python
import gdb, time
from pathlib import Path
inf=gdb.selected_inferior()
state={'task':None,'held':False}
def machine(name,off,expected):
    addr=int(gdb.parse_and_eval("&'%s'"%name))+off
    if bytes(inf.read_memory(addr,len(bytes.fromhex(expected))))!=bytes.fromhex(expected):
        raise gdb.GdbError('unexpected pinned SDK layout: '+name)
def word(addr): return int.from_bytes(inf.read_memory(addr,8),'little')
machine('CJ_WaitqueuePark',0x139,'4c893848b8ffffffffffffff7f')
machine('CJ_CJThreadExecute',0,'488b0e488b5110')
class Park(gdb.Breakpoint):
    def stop(self):
        f=gdb.newest_frame(); chain=[]
        while f and len(chain)<28:
            chain.append(f.name() or ''); f=f.older()
        if not any('peek_witness7observeH' in x for x in chain): return False
        if not any('9OperationIG_E5awaitHv' in x for x in chain) or 'MCC_MonitorWait' not in chain:
            raise gdb.GdbError('not the public Operation wait')
        f=gdb.newest_frame(); node=int(f.read_register('r15')); queue=int(f.read_register('r13'))
        if word(node+0x10)!=queue or state['task'] is not None: raise gdb.GdbError('bad queue registration')
        state['task']=word(node+0x18)
        Path('parked').touch(exist_ok=False)
        print('OBSERVE peek Operation.await registered on runtime wait queue')
        return False
class Resume(gdb.Breakpoint):
    def stop(self):
        if state['held'] or int(gdb.newest_frame().read_register('rdi'))!=state['task']: return False
        state['held']=True
        print('HOLD same logical observer before SDK context restore')
        return True
Park("*('CJ_WaitqueuePark'+0x13c)",internal=True)
Resume("*'CJ_CJThreadExecute'",internal=True)
end
continue -a
python
if not state['held']: raise gdb.GdbError('observer never resumed')
# Return to the debugger event loop. The external driver sends `continue -a`
# only after the inferior, still running on other threads, writes `aborted`.
Path('held').touch(exist_ok=False)
end
