set non-stop on
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
handle SIGUSR1 SIGUSR2 nostop noprint pass
start
python
from pathlib import Path
import gdb,re,subprocess
sym='_CN7oros.io17BufferedReadCache13deferredErrorHCNY_13CompositeCallE'
commit='_CN7oros.io13CompositeCall6commitIG_HF0G_E'
text=subprocess.check_output(['objdump','-d','--disassemble='+sym,gdb.current_progspace().filename],text=True)
base=int(re.search(r'^([0-9a-f]+) <'+sym+r'>:',text,re.M)[1],16)
# First instruction after the unique normal return from commit, not generic
# runComposite.finally, not result publication and not cleanup/unregistration.
next_pcs=re.findall(r'\bcall\s+[0-9a-f]+ <'+commit+r'>\n\s*([0-9a-f]+):',text)
if len(next_pcs)!=1: raise gdb.GdbError('cannot uniquely locate E commit return')
class Pop(gdb.Breakpoint):
    def stop(self):
        print('HOLD BufferedReadCache.deferredError immediately after CompositeCall.commit returned')
        return True
Pop("*('%s'+%d)"%(sym,int(next_pcs[0],16)-base),internal=True)
end
continue -a
python
Path('pop-held').touch(exist_ok=False)
end
