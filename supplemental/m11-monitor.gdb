# Daily Linux x86_64; run typed qualification m11-seal. Read-only evidence.
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
set startup-with-shell off
handle SIGPIPE nostop noprint pass
handle SIGUSR1 nostop noprint pass
handle SIGUSR2 nostop noprint pass
# Bootstrap after the pinned Cangjie runtime is loaded, before any observers exist.
tbreak *'_CN13oros_consumer16m11SealObserversHRN7oros.io9FileViewsEY2_CN10oros_linux10LinuxProbeE'
run
python
import collections
import re
import gdb

OBS = '_CN13oros_consumerUscope_matrix$10m11ObserveHCN7oros.io9OperationIlEl'
AWAIT = '_CN7oros.io9OperationIG_E5awaitHv'
FINISH = '_CN7oros.io9OperationIG_E6finishHRNY_10CompletionE'
RETIRE = '_CN7oros.io14ProviderEngine16authorityRetiredHCNY_9AdmissionE'
PARK = 'CJ_WaitqueuePark'
WAKE_ALL = 'CJ_WaitqueueWakeAll'
WAKE_ONE = 'CJ_WaitqueueWakeOne'
THREAD_READY = 'CJ_CJThreadReady'

queue = None
nodes = {}
registrations = collections.Counter()
handoffs = collections.Counter()
events = []
errors = []

def read(addr, width=8):
    return int.from_bytes(gdb.selected_inferior().read_memory(addr, width), 'little')

def machine(name, offset, code):
    address = int(gdb.parse_and_eval("&'%s'" % name)) + offset
    expected = bytes.fromhex(code)
    if bytes(gdb.selected_inferior().read_memory(address, len(expected))) != expected:
        raise gdb.GdbError('unsupported Daily ELF/runtime layout: ' + name)

def reg(frame, name):
    return int(frame.read_register(name))

def slot(frame, offset):
    return read(reg(frame, 'rbp') + offset)

def stack():
    frames = {}
    frame = gdb.newest_frame()
    for _ in range(35):
        if frame is None:
            break
        frames.setdefault(frame.name(), frame)
        frame = frame.older()
    return frames

def event(label):
    events.append(label)
    print('[m11-monitor] key=1 ' + label)

def key(admission):
    if not admission or read(admission) != int(gdb.parse_and_eval("&'oros.io:Admission.ti'")):
        raise ValueError('monitor did not carry a live Admission')
    return read(admission + 8)

class Register(gdb.Breakpoint):
    def stop(self):
        global queue
        try:
            chain = stack()
            if OBS not in chain or AWAIT not in chain or 'MCC_MonitorWait' not in chain or 'MRT_SuspendWithTimeout' not in chain:
                return False
            newest = gdb.newest_frame()
            ordinal = slot(chain[OBS], -0x58)
            op = slot(chain[AWAIT], -0x290)
            type_info = slot(chain[AWAIT], -0x298)
            wait_key = read(op + 8 + read(read(type_info + 0x20) + 28, 4))
            if key(wait_key) != 1 or ordinal not in (1, 2, 3, 4):
                raise ValueError('unexpected observer generation or ordinal')
            if reg(newest, 'r14') != (1 << 63) - 1:
                raise ValueError('the Operation wait unexpectedly has a timer')
            owner_queue = reg(newest, 'r13')
            node = reg(newest, 'r15')
            if queue is None:
                queue = owner_queue  # Runtime pins the Monitor for the duration of wait.
            if queue != owner_queue or read(node + 0x10) != queue or node in nodes:
                raise ValueError('observer did not enter the unique operation queue')
            nodes[node] = ordinal
            registrations[ordinal] += 1
            event('registered=' + str(ordinal))
        except Exception as e:
            errors.append('register: ' + str(e))
        return False

class Ready(gdb.Breakpoint):
    def stop(self):
        try:
            chain = stack()
            wake = chain.get(WAKE_ALL) or chain.get(WAKE_ONE)
            if wake is None or reg(wake, 'r14') != queue:
                return False
            # Successful CAS from parked to runnable, on the node already
            # unlinked by the operation's wait queue; not a notify attempt.
            node = reg(wake, 'rbx')
            if read(node + 0x18) != slot(gdb.newest_frame(), -0x20):
                raise ValueError('scheduler marked a different task runnable')
            ordinal = nodes.pop(node)
            if FINISH not in chain or RETIRE not in chain or key(slot(chain[RETIRE], -0x440)) != 1:
                errors.append('operation queue handed off outside key=1 public completion')
            else:
                receiver = slot(chain[FINISH], -0xe0)
                type_info = slot(chain[FINISH], -0xd0)
                result = read(receiver + 8 + read(read(type_info + 0x20) + 8, 4), 1)
                if result != 0:
                    errors.append('handoff before public result was stored')
            handoffs[ordinal] += 1
            event('ready=' + str(ordinal))
        except Exception as e:
            errors.append('scheduler handoff: ' + str(e))
        return False

class Marker(gdb.Breakpoint):
    labels = {
        '[scope] m11 before-seal waiting=3 cancelled-observer=2': 'before-seal',
        '[host] publish key=1': 'seal',
        '[scope] m11 sealed-not-observable early=3 late=1': 'sealed-not-observable',
        '[adapter] authority-returned key=1': 'authority-returned',
    }

    def stop(self):
        try:
            newest = gdb.newest_frame()
            message = bytes(gdb.selected_inferior().read_memory(reg(newest, 'rdi'), reg(newest, 'rsi'))).decode()
            if message in self.labels:
                event(self.labels[message])
            elif match := re.fullmatch(r'\[scope\] m11 observed=([1-4]) completed=true count=2', message):
                event('returned=' + match[1])
        except Exception as e:
            errors.append('marker: ' + str(e))
        return False

machine(OBS, 0x21, '488975a8')  # observer ordinal spill
machine(AWAIT, 0x1d, '48899568fdffff4889b570fdffff')  # await receiver/TypeInfo spills
machine(RETIRE, 0x1d, '488995c0fbffff')  # Admission argument spill
machine(FINISH, 0xa5, '48898520ffffff')  # live finish receiver under the Operation lock
machine(PARK, 0x139, '4c893848b8ffffffffffffff7f')  # last linked-list store, then untimed path
machine(WAKE_ALL, 0xc9, '488b7b18e8')  # node logical thread -> CJ_CJThreadReady
machine(WAKE_ONE, 0xcb, '488b7b18e8')
machine(THREAD_READY, 0x10c, 'f00fb151600f858a000000488b45e0')  # CAS then success fallthrough
Register("*('%s'+0x13c)" % PARK, internal=True)
Ready("*('%s'+0x117)" % THREAD_READY, internal=True)
Marker('*ol_qualification_log', internal=True)
end
continue
python
expected = {n: 1 for n in (1, 2, 3, 4)}
def m11_order_errors(events):
    def ordered(labels):
        if any(events.count(ev) != 1 for ev in labels):
            return False
        positions = [events.index(ev) for ev in labels]
        return positions == sorted(positions)

    failures = []
    for n in range(1, 5):
        trail = ['before-seal', 'seal', 'registered=4'] if n == 4 else ['registered=' + str(n), 'before-seal', 'seal']
        if not ordered(trail + ['sealed-not-observable', 'authority-returned', 'ready=' + str(n), 'returned=' + str(n)]):
            failures.append('observer %d violates wait/seal/ready/return ordering' % n)
    return failures

errors.extend(m11_order_errors(events))
if int(gdb.parse_and_eval('$_exitcode')) != 0 or errors or nodes or registrations != expected or handoffs != expected:
    raise gdb.GdbError('FAIL M11 scheduler registrations=%s handoffs=%s errors=%s' % (dict(registrations), dict(handoffs), errors))
print('PASS M11 key=1 native-runtime-queue registered-before-seal=1,2,3 registered-in-seal=4 ready-after-authority=1,2,3,4 no-earlier-handoff=true')
end
