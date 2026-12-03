set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
python
import collections, os, gdb
mode = os.environ['QUIET_MODEL']
sequence = []
pending = collections.Counter()
edges = {}

class Returned(gdb.Breakpoint):
    def __init__(self, label, pc):
        super().__init__('*0x%x' % pc, internal=True)
        self.label = label
        self.pc = pc
    def stop(self):
        if pending[self.pc] > 0:
            pending[self.pc] -= 1
            sequence.append(self.label)
            print('[return] %s' % self.label)
        return False

class Entered(gdb.Breakpoint):
    def __init__(self, symbol, label):
        # Use the exact first machine instruction, before any frame prologue.
        super().__init__("*'%s'" % symbol, internal=True)
        self.label = label
    def stop(self):
        # x86_64 call pushes the normal-return PC. Observing that instruction
        # is stronger than observing the last store within either callee.
        pc = int(gdb.parse_and_eval('*(void **)$rsp'))
        if pc not in edges:
            edges[pc] = Returned(self.label, pc)
        elif edges[pc].label != self.label:
            raise gdb.GdbError('ambiguous return site')
        pending[pc] += 1
        return False

Entered('_CN11quiet_probe12heldCallbackHv', 'callback')
Entered('_CN15oros.concurrent24CancellationRegistration11unsubscribeHv', 'unsubscribe')
end
run
python
rc = int(gdb.parse_and_eval('$_exitcode'))
entry_count = sequence.count('unsubscribe')
if mode == 'positive':
    ok = rc == 0 and sequence == ['callback', 'unsubscribe', 'unsubscribe']
elif mode == 'early':
    ok = rc == 11 and sequence == ['unsubscribe', 'callback']
else:
    ok = rc == 12 and entry_count == 2 and sequence.count('callback') == 1 and sequence[0] == 'unsubscribe'
print('[trace] model=%s process-exit=%d observed=%s' % (mode, rc, ','.join(sequence)))
if not ok or any(pending.values()):
    gdb.execute('quit 1')
end
