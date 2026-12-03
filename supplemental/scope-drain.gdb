# Linux x86_64 pinned Daily; external examples/testing main managed-lifetimes.
# Only observe breakpoints, registers, and memory. No inferior calls or writes.
set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
set startup-with-shell off
handle SIGPIPE nostop noprint pass
handle SIGUSR1 nostop noprint pass
handle SIGUSR2 nostop noprint pass
tbreak *'_CN20oros_testing_exampleUlifetimes$15scopedOwnershipHv'
run
python
import gdb

ROOT = '_CN20oros_testing_exampleUlifetimes$15scopedOwnershipHv'
PARENT = ROOT + 'EL_E'
CHILD = ROOT + 'EL_L_E'
REGISTER = '_CN15oros.concurrent9TaskScope18registerRetirementHF0uE'
RETIRE = '_CN15oros.concurrent22RetirementRegistration7retiredHv'
DRAIN = '_CN15oros.concurrent9TaskScope5drainHv'
CURRENT = '_CN15oros.concurrent9TaskScope7currentHv'
DECREMENT = '_CN15oros.concurrent9TaskScope12unregisteredHv'
AWAIT = '_CN15oros.concurrent9ScopeTaskIG_E5awaitHv'
SCOPE_TASK_CTOR = '_CN15oros.concurrent9ScopeTaskIG_E6<init>HCNY_9TaskScopeEF0G_E'
SCOPE_CTOR = '_CN15oros.concurrent9TaskScope6<init>Hv'
PARK = 'CJ_WaitqueuePark'
PARK_UNLOCK = 'CJ_WaitqueueParkUnlock'
READY = 'CJ_CJThreadReady'
WAKE_ALL = 'CJ_WaitqueueWakeAll'
MONITOR_WAIT = '_CNab7Monitor4waitHRNat8DurationE'

errors = []
events = []
child_scope = None
child_task = None
parent_task = None
parent_scope = None
awaited_scope = None
registration = None
wait_node = None
wait_queue = None


def symbol(name):
    return int(gdb.parse_and_eval("&'%s'" % name))


def read(address, size=8):
    return int.from_bytes(gdb.selected_inferior().read_memory(address, size), 'little')


def machine(name, offset, hexbytes):
    expected = bytes.fromhex(hexbytes)
    if bytes(gdb.selected_inferior().read_memory(symbol(name) + offset, len(expected))) != expected:
        raise gdb.GdbError('unsupported scope witness layout: ' + name)


def direct_call(name, offset, target):
    pc = symbol(name) + offset
    bytes_ = bytes(gdb.selected_inferior().read_memory(pc, 5))
    if bytes_[0] != 0xe8 or pc + 5 + int.from_bytes(bytes_[1:], 'little', signed=True) != symbol(target):
        raise gdb.GdbError('unexpected call target at ' + name)


def reg(frame, name):
    return int(frame.read_register(name))


def slot(frame, offset):
    return read(reg(frame, 'rbp') + offset)


def logical_task(frame):
    # On managed frames r15 is the runtime TLS base. The scheduler's current
    # task slot is TLS+0x10 (see CJ_CJThreadGetArg). No OS-thread ID is used.
    task = read(reg(frame, 'r15') + 0x10)
    if not task:
        raise ValueError('no current logical task')
    return task


def stack(frame):
    result = {}
    while frame and len(result) < 45:
        result.setdefault(frame.name(), frame)
        frame = frame.older()
    return result


def scope_id(ref):
    if not ref or read(ref) != symbol('oros.concurrent:TaskScope.ti'):
        raise ValueError('receiver is not a live TaskScope')
    return read(ref + 8)


def registration_owner(ref):
    if not ref or read(ref) != symbol('oros.concurrent:RetirementRegistration.ti'):
        raise ValueError('receiver is not a live RetirementRegistration')
    return scope_id(read(ref + 0x10))


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def event(label):
    events.append(label)
    print('[scope-drain] ' + label)


def observe(stage, frame):
    global child_scope, child_task, parent_task, parent_scope, awaited_scope, wait_node, wait_queue, registration
    caller = frame.older().name() if frame.older() else None
    if stage == 'parent-current':
        parent_scope = scope_id(reg(frame, 'rax'))
        parent_task = logical_task(frame)
        require(parent_task != root_task, 'parent scope used the fixture root execution')
    elif stage == 'register' and caller == CHILD:
        child_scope = scope_id(reg(frame, 'rdi'))
        child_task = logical_task(frame)
        require(child_scope > 0 and parent_scope is not None and child_scope != parent_scope and
                child_task != root_task and child_task != parent_task, 'child and caller are not independent')
    elif stage == 'registered':
        require(logical_task(frame) == child_task, 'registration result escaped the child execution')
        registration = reg(frame, 'rax')
        require(registration_owner(registration) == child_scope, 'registration result changed owner')
        event('registered')
    elif stage == 'drain' and child_scope is not None:
        owner = reg(frame, 'rsi')
        if scope_id(owner) != child_scope:
            return
        require(logical_task(frame) == child_task and read(owner + 0x28) == 1, 'child not draining its one responsibility')
        event('drain-enter')
    elif stage == 'drain-return' and child_scope is not None:
        owner = slot(frame, -0x78)
        if scope_id(owner) != child_scope:
            return
        require(logical_task(frame) == child_task and read(owner + 0x28) == 0, 'child left drain before retirement')
        event('drain-return')
    elif stage == 'queue':
        chain = stack(frame)
        if DRAIN not in chain or MONITOR_WAIT not in chain or 'MCC_MonitorWait' not in chain or child_scope is None:
            return
        drain = chain[DRAIN]
        owner = slot(drain, -0x28)
        if scope_id(owner) != child_scope:
            return
        require(drain.pc() == symbol(DRAIN) + 0x14d, 'monitor wait is not the drain predicate call site')
        # MonitorWait may park again while reacquiring the mutex after notify.
        # That slow-path call is not an enrollment on the condition queue.
        route = chain['MonitorWait'].pc() - symbol('MonitorWait')
        if route == 0x76:
            return
        require(route == 0x4a, 'unexpected native MonitorWait path')
        require(read(owner + 0x20, 1) == 1 and read(owner + 0x28) == 1, 'wrong drain predicate state')
        wait_queue = reg(frame, 'r13')
        wait_node = reg(frame, 'r15')
        require(wait_queue == read(owner + 0x10) + 0x18 and
                reg(chain['MCC_MonitorWait'], 'rbx') == read(owner + 0x10), 'queue is not the child scope monitor')
        require(read(wait_node + 0x10) == wait_queue and read(wait_node + 0x18) == child_task,
                'enrollment did not link the child task into the drain queue')
        require(reg(frame, 'r14') == (1 << 63) - 1, 'unexpected timer on the drain queue')
        event('drain-queue-enrolled')
    elif stage == 'parked' and wait_queue is not None and reg(frame, 'rdi') == wait_queue:
        require(reg(frame, 'rsi') == child_task and read(child_task + 0x60, 4) == 3,
                'queue unlock without a physical park of the enrolled child')
        event('drain-parked')
    elif stage == 'retire' and caller == ROOT and registration is not None:
        handle = reg(frame, 'rsi')
        if registration_owner(handle) != child_scope:
            return
        require(handle == registration and logical_task(frame) == root_task,
                'retirement not issued by fixture root on the registered handle')
        require(read(child_task + 0x60, 4) == 3 and read(read(handle + 0x10) + 0x28) == 1,
                'retirement did not see the same child parked with one outstanding responsibility')
        event('retire-enter')
    elif stage == 'decrement' and child_scope is not None:
        owner = reg(frame, 'rcx')
        if scope_id(owner) != child_scope:
            return
        chain = stack(frame)
        require(RETIRE in chain and ROOT in chain and logical_task(frame) == root_task and
                slot(chain[RETIRE], -0x20) == registration and read(owner + 0x28) == 0,
                'remaining=0 did not come from retirement of the tracked handle')
        event('remaining-zero')
    elif stage == 'ready' and child_task is not None and slot(frame, -0x20) == child_task:
        chain = stack(frame)
        if WAKE_ALL not in chain or reg(chain[WAKE_ALL], 'r14') != wait_queue:
            return
        require(reg(chain[WAKE_ALL], 'rbx') == wait_node and read(child_task + 0x60, 4) == 1 and
                DECREMENT in chain and RETIRE in chain and ROOT in chain,
                'wrong node, state, or causal caller for the drain queue wake')
        event('drain-runnable')
    elif stage == 'wait-return' and child_scope is not None:
        owner = slot(frame, -0x28)
        if scope_id(owner) != child_scope:
            return
        require(logical_task(frame) == child_task and read(owner + 0x28) == 0,
                'child drain monitor returned without reacquiring the gate after retirement')
        event('drain-wait-return')
    elif stage == 'join' and caller == PARENT:
        receiver = reg(frame, 'rsi')
        require(read(receiver) == symbol('oros.concurrent:ScopeTask<Int64>.ti'), 'inner join receiver is not an Int64 ScopeTask')
        awaited_scope = scope_id(read(receiver + 0x10))
        require(logical_task(frame) == parent_task and parent_task != child_task,
                'inner join did not run in the registered parent')
    elif stage == 'inner-return':
        require(logical_task(frame) == parent_task, 'inner join returned in a different logical caller')
        event('inner-joined')
    elif stage == 'join' and caller == ROOT and 'retire-enter' in events and 'outer-joined' not in events:
        require(logical_task(frame) == root_task, 'outer join did not run from the fixture root')
        receiver = reg(frame, 'rsi')
        require(read(receiver) == symbol('oros.concurrent:ScopeTask<Int64>.ti') and
                scope_id(read(receiver + 0x10)) == parent_scope, 'outer join did not target the registered parent')
    elif stage == 'outer-return':
        require(logical_task(frame) == root_task, 'outer join returned in a different logical caller')
        event('outer-joined')


class Observe(gdb.Breakpoint):
    def __init__(self, name, offset, stage):
        super().__init__("*('%s'+%d)" % (name, offset), internal=True)
        self.stage = stage

    def stop(self):
        try:
            observe(self.stage, gdb.newest_frame())
        except Exception as error:
            errors.append(self.stage + ': ' + str(error))
        return False


def drain_order_ok(observed):
    return observed == ['registered', 'drain-enter', 'drain-queue-enrolled', 'drain-parked', 'retire-enter',
                        'remaining-zero', 'drain-runnable', 'drain-wait-return', 'drain-return',
                        'inner-joined', 'outer-joined']


machine('CJ_CJThreadGetArg', 0xd, '488b4010')
machine(SCOPE_CTOR, 0x113, '48894808')
machine(SCOPE_TASK_CTOR, 0xd5, '4883c210')
machine(DRAIN, 0xe5, '4883782800')  # predicate reads remaining at scope +0x28
direct_call(DRAIN, 0x148, MONITOR_WAIT)
machine(DRAIN, 0x14d, 'eb00')
machine(DRAIN, 0x1d4, '488b45c04881c4900000005dc3')
direct_call(CHILD, 0x300, REGISTER)
direct_call(PARENT, 0x137, CURRENT)
direct_call(PARENT, 0x2ed, AWAIT)
direct_call(ROOT, 0x437, AWAIT)
machine(DECREMENT, 0xc3, '488951284883792800')  # store, then test while gate is held
direct_call('MonitorWait', 0x45, 'MRT_SuspendWithTimeout')
machine('MonitorWait', 0x6b, '4889df4c89fee8cafbffff')  # relock slow-path call
machine(PARK, 0x139, '4c893848b8ffffffffffffff7f')
machine(READY, 0x10c, 'f00fb151600f858a000000488b45e0')
machine(WAKE_ALL, 0xc9, '488b7b18e8')
root_task = logical_task(gdb.newest_frame())
Observe(PARENT, 0x13c, 'parent-current')
Observe(REGISTER, 0, 'register')
Observe(CHILD, 0x305, 'registered')
Observe(DRAIN, 0, 'drain')
Observe(PARK, 0x13c, 'queue')
Observe(PARK_UNLOCK, 0, 'parked')
Observe(RETIRE, 0, 'retire')
Observe(DECREMENT, 0xc7, 'decrement')
Observe(READY, 0x117, 'ready')
Observe(DRAIN, 0x14d, 'wait-return')
Observe(DRAIN, 0x1d4, 'drain-return')
Observe(AWAIT, 0, 'join')
Observe(PARENT, 0x2f2, 'inner-return')
Observe(ROOT, 0x43c, 'outer-return')
end
continue
python
if (int(gdb.parse_and_eval('$_exitcode')) != 0 or errors or not drain_order_ok(events)
        or awaited_scope is None or awaited_scope != child_scope):
    raise gdb.GdbError('FAIL nested scope drain: %s errors=%s' % (events, errors))
print('PASS nested scope drain same-registration=true same-child-task=true physical-drain-park=true remaining-zero-before-wake=true child-before-parent-return=true')
end
