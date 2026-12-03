# Daily Linux x86_64, typed qualification consumer p1-authority, escaped-invoke, or nm-m23-alloc-fail.
# Recalibrate against objdump if the guarded method/capture layouts change.
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
set startup-with-shell off
handle SIGPIPE nostop noprint pass
handle SIGUSR1 nostop noprint pass
handle SIGUSR2 nostop noprint pass
python
import collections
import gdb

ARGS = gdb.execute('show args', to_string=True).split('\"', 2)[1].split()
if not ARGS or ARGS[0] not in ('p1-authority', 'escaped-invoke', 'nm-m23-alloc-fail'):
    raise gdb.GdbError('use p1-authority, escaped-invoke, or nm-m23-alloc-fail')
ESCAPED = ARGS[0] == 'escaped-invoke'
M23 = ARGS[0] == 'nm-m23-alloc-fail'
PREPARATION_CALLER = 'LinuxEngine6submitH' if M23 else 'LinuxEngine15failPreparationH'
DIRECT_FACADE = 'DirectFile6readAtH' if M23 else 'DirectFile4readH'

OP = '_CN7oros.io9OperationIG_E6finishHRNY_10CompletionE'
TERM = '_CN7oros.io14ProviderEngine14finishTerminalHCNY_9AdmissionERNY_10CompletionE'
CLOSURE = '_CN7oros.io14ProviderEngine15prepareTerminalHCNY_9FileStateEEL4_E'
PUBLISH = '_CN7oros.io14ProviderEngine7publishHCNY_9AdmissionERNY_10CompletionEb'
RETIRE = '_CN7oros.io14ProviderEngine16authorityRetiredHCNY_9AdmissionE'
SEQUENCE = '_CN7oros.io9Admission8sequencepgHv'

entries = collections.Counter()
stores = collections.Counter()
returns = collections.Counter()
terminal_admissions = collections.Counter()
errors = []
live = []
layout_checked = False
publish_arg = None
observed = []

def symbol(name):
    return int(gdb.parse_and_eval("&'%s'" % name))

def read(address, width=8):
    return int.from_bytes(gdb.selected_inferior().read_memory(address, width), 'little')

def reg(frame, name):
    return int(frame.read_register(name))

def chain(frame):
    frames = []
    while frame and len(frames) < 40:
        frames.append(frame)
        frame = frame.older()
    return frames

def frame_arg(frame, offset):
    return read(reg(frame, 'rbp') + offset)

def key(admission):
    if not admission or read(admission) != symbol('oros.io:Admission.ti'):
        raise ValueError('not a live Admission')
    return read(admission + 8)

def machine(address, expected):
    actual = bytes(gdb.selected_inferior().read_memory(address, len(expected)))
    if actual != expected:
        raise ValueError('unsupported Daily method layout: actual=%s expected=%s' % (actual.hex(), expected.hex()))

def check_layout():
    global publish_arg
    # Verify exact instructions that define the receiver/TypeInfo spills,
    # result offset, wait-key offset, admission sequence and closure captures.
    machine(symbol(OP) + 0x1d, bytes.fromhex('48898d30ffffff48899538ffffff4889b540ffffff'))
    machine(symbol(OP) + 0xfc, bytes.fromhex('488b40208b4008488d740708'))
    machine(symbol(OP) + 0x122, bytes.fromhex('e8'))
    machine(symbol(OP) + 0x127, bytes.fromhex('488b8530ffffff488bb520ffffff'))
    machine(symbol(OP) + 0x166, bytes.fromhex('488b40208b401c488d540608'))
    machine(symbol(SEQUENCE) + 0xb, bytes.fromhex('488b4008'))
    machine(symbol(TERM) + 0x24, bytes.fromhex('48899598f9ffff'))
    # Verify the prologue instruction that saves the incoming Admission (rdx).
    spill = bytes(gdb.selected_inferior().read_memory(symbol(PUBLISH) + 0x24, 7))
    publish_arg = {bytes.fromhex('488995b8fdffff'): -0x248,
                   bytes.fromhex('488995c8fdffff'): -0x238}.get(spill)
    if publish_arg is None:
        raise ValueError('unsupported ProviderEngine.publish Admission spill')
    machine(symbol(RETIRE) + 0x1d, bytes.fromhex('488995c0fbffff'))
    machine(symbol(CLOSURE) + 0xa3, bytes.fromhex('48898d78fdffff48898570fdffff'))

def trace(stage, identity):
    observed.append((stage, *identity))
    print('[i1] %s key=%d projection=%s' % (stage, *identity))


def i1_events_ok(observed, expected):
    by_identity = collections.defaultdict(list)
    for stage, key, projection in observed:
        by_identity[key, projection].append(stage)
    return dict(by_identity) == dict.fromkeys(expected, ['entry', 'stored', 'normal-return'])


class Done(gdb.FinishBreakpoint):
    def __init__(self, frame, identity):
        super().__init__(frame, internal=True)
        self.identity = identity

    def stop(self):
        returns[self.identity] += 1
        trace('normal-return', self.identity)
        return False

    def out_of_scope(self):
        errors.append('nonreturn key=%d projection=%s' % self.identity)

class Terminal(gdb.Breakpoint):
    def stop(self):
        try:
            terminal_admissions[key(reg(gdb.newest_frame(), 'rdx'))] += 1
        except Exception as e:
            errors.append('terminal entry: ' + str(e))
        return False

def operation_stage(stage):
    global layout_checked
    newest = gdb.newest_frame()
    frames = chain(newest)
    names = {f.name(): f for f in frames}
    if not layout_checked:
        check_layout()
        # Verify the actual pre-store instruction targets the runtime barrier.
        call = symbol(OP) + 0x122
        disp = bytes(gdb.selected_inferior().read_memory(call + 1, 4))
        target = call + 5 + int.from_bytes(disp, 'little', signed=True)
        if 'CJ_MCC_WriteStructField' not in gdb.execute('info symbol %d' % target, to_string=True):
            raise ValueError('Operation.finish result store is not the runtime write barrier')
        layout_checked = True
    if stage == 'entry':
        receiver, type_info = reg(newest, 'rsi'), reg(newest, 'rcx')
    else:
        receiver, type_info = frame_arg(newest, -0xe0), frame_arg(newest, -0xd0)
    if not receiver or read(receiver) != type_info:
        raise ValueError('unexpected Operation.finish receiver ABI')
    layout = read(type_info + 0x20)
    result_addr = receiver + 8 + read(layout + 8, 4)
    wait_key = read(receiver + 8 + read(layout + 28, 4))
    if ESCAPED:
        source_key = key(frame_arg(names[RETIRE], -0x440)) if RETIRE in names else None
        bound_key = key(wait_key) if wait_key and read(wait_key) == symbol('oros.io:Admission.ti') else None
        if 1 not in (source_key, bound_key):
            return
        if source_key != 1:
            errors.append('key=1 settled outside authority retirement')
        sequence, projection = 1, 'escaped-submitted'
    elif TERM in names:
        sequence = key(frame_arg(names[TERM], -0x668))
        closure = names[CLOSURE]
        close_op = frame_arg(closure, -0x288)
        abort_op = frame_arg(closure, -0x290)
        if not close_op or not abort_op or close_op == abort_op:
            raise ValueError('terminal closure does not hold distinct projections')
        if receiver == close_op:
            projection = 'close'
        elif receiver == abort_op:
            projection = 'abort'
        else:
            raise ValueError('finish receiver not held by terminal closure')
    elif RETIRE in names:
        sequence, projection = key(frame_arg(names[RETIRE], -0x440)), 'submitted'
    elif PUBLISH in names and any(PREPARATION_CALLER in (n or '') for n in names):
        sequence = key(frame_arg(names[PUBLISH], publish_arg))
        projection = 'pre-direct' if any(DIRECT_FACADE in (n or '') for n in names) else 'pre-async'
    elif 'ProviderEngine6<init>' in (frames[1].name() or ''):
        sequence, projection = 0, 'engine-ready'
    else:
        raise ValueError('unclassified Operation.finish')
    identity = sequence, projection
    if sequence != 0 and not wait_key:
        errors.append('missing wait key for key=%d projection=%s' % identity)
    if projection in ('submitted', 'escaped-submitted', 'pre-direct', 'pre-async') and key(wait_key) != sequence:
        raise ValueError('operation belongs to another Admission')
    result = read(result_addr, 1)
    if stage == 'entry':
        entries[identity] += 1
        trace('entry', identity)
        live.append(Done(newest, identity))
    elif stage == 'pre-store':
        if result != 1 or reg(newest, 'rsi') != result_addr or read(reg(newest, 'rcx'), 1) != 0:
            errors.append('not first None-to-Some write key=%d projection=%s' % identity)
    else:
        if result != 0:
            errors.append('result storage did not become Some key=%d projection=%s' % identity)
        stores[identity] += 1
        trace('stored', identity)

class OperationStage(gdb.Breakpoint):
    def __init__(self, offset, stage):
        super().__init__("*('%s'+%d)" % (OP, offset), internal=True)
        self.stage = stage

    def stop(self):
        try:
            operation_stage(self.stage)
        except Exception as e:
            errors.append(self.stage + ': ' + str(e))
        return False

if not ESCAPED:
    Terminal("*'%s'" % TERM, internal=True)
OperationStage(0, 'entry')
OperationStage(0x122, 'pre-store')
OperationStage(0x127, 'post-store')
end
run
python
expected = {(0, 'engine-ready'): 1, (1, 'pre-async'): 1, (2, 'pre-direct'): 1, (3, 'submitted'): 1,
            (4, 'close'): 1, (4, 'abort'): 1, (5, 'close'): 1, (5, 'abort'): 1}
expected_terminals = {4: 1, 5: 1}
if ESCAPED:
    expected = {(1, 'escaped-submitted'): 1}
    expected_terminals = {}
if (int(gdb.parse_and_eval('$_exitcode')) != 0 or errors or terminal_admissions != expected_terminals
        or entries != expected or stores != expected or returns != expected or not i1_events_ok(observed, expected)):
    raise gdb.GdbError('FAIL I1 entries=%s stores=%s returns=%s terminal=%s errors=%s' % (
        sorted(entries.items()), sorted(stores.items()), sorted(returns.items()), dict(terminal_admissions), errors))
if ESCAPED:
    print('PASS I1 escaped-invoke key=1 first-write=1 normal-return=1')
elif M23:
    print('PASS M23 native allocation refused keys=1,2 actual-stores=1,1 first-write=true')
else:
    print('PASS I1 per-Admission normal-return 1:pre-async=1 2:pre-direct=1 3:submitted=1 4:close=1,abort=1 5:close=1,abort=1 first-write=true')
end
