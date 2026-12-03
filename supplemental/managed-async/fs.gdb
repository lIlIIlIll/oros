set non-stop on
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
handle SIGUSR1 SIGUSR2 SIGPIPE nostop noprint pass
start
python
import gdb
from pathlib import Path
class Detach(gdb.Breakpoint):
    def stop(self):
        if Path('detach-held').exists() or not Path('detach-armed').exists(): return False
        f=gdb.newest_frame().older()
        if f is None or not f.name() or '14ProviderEngine14finishTerminal' not in f.name(): raise gdb.GdbError('wrong detach caller')
        print('HOLD real LinuxFile.shutdown inside ProviderEngine.finishTerminal, before detach')
        return True
Detach("*'_CN10oros_linux9LinuxFile8shutdownHv'",internal=True)
end
continue -a
python
Path('detach-held').touch(exist_ok=False)
end
