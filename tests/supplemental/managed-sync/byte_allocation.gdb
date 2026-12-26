set pagination off
set debuginfod enabled off
set confirm off
set print thread-events off
python
import collections, re
import gdb
names = ['measuredReadBytes', 'measuredWriteBytes', 'measuredControlArrays', 'measuredBytesDone']
phases = []
counts = collections.defaultdict(collections.Counter)
objects = collections.defaultdict(collections.Counter)
raw_descriptors = collections.Counter()
phase = None
thread = None

def symbols(query):
    listing = gdb.execute('info functions ' + query, to_string=True)
    return set(re.findall(r'^0x[0-9a-f]+\s+(\S+)$', listing, re.M))

class Phase(gdb.Breakpoint):
    def __init__(self, name):
        candidates = [s for s in symbols(name) if re.fullmatch(r'_CN17oros_sync_example\d+' + name + 'H.*', s)]
        if len(candidates) != 1:
            raise RuntimeError('expected one native phase: ' + name)
        super().__init__(candidates[0], internal=True)
        self.phase_name = name
    def stop(self):
        global phase, thread
        thread = gdb.selected_thread().global_num
        phases.append(self.phase_name)
        phase = None if self.phase_name == names[-1] else self.phase_name
        return False

# Intercept the executable's compiler/runtime calls. Discover the array width,
# generic and local variants rather than counting only one chosen entry. The
# static Oros code and caller reside in this executable; count the PLT edge
# once, not recursive helpers inside the runtime. No production probe or FFI.
class Allocation(gdb.Breakpoint):
    def __init__(self, name):
        super().__init__("*'%s'" % name if '<init>' in name else name, internal=True)
        self.allocator = name.split('@')[0]
    def stop(self):
        if phase is not None and thread == gdb.selected_thread().global_num:
            if self.allocator.startswith('_CNat5Array'):
                raw_descriptors[phase] += 1
            elif 'Array' in self.allocator:
                counts[phase][self.allocator] += 1
            else:
                ti = gdb.execute('info symbol $rdi', to_string=True).split(' in section')[0].strip()
                objects[phase][ti] += 1
        return False

bound = sorted(s for s in symbols('CJ_MCC_New') if s.endswith('@plt') and ('Array' in s or 'Object' in s))
bound += sorted(symbols('CJ_MCC_New.*Fast') - set(bound))
if 'CJ_MCC_NewArray8@plt' not in bound:
    raise RuntimeError('byte array allocator not observable')
# Literal raw-array allocation may be an inline bump on the fast path; its
# Array descriptor is still constructed. Monitor this separately (a descriptor
# is not itself evidence that a new backing was allocated).
ctor = '_CNat5ArrayIG_E6<init>HA0_G_ll'
if ctor not in symbols('ArrayIG_E6<init>HA0'):
    raise RuntimeError('raw array descriptor constructor not observable')
bound.append(ctor)
for name in names:
    Phase(name)
for name in bound:
    Allocation(name)
end
run byte-allocation
python
ok = int(gdb.parse_and_eval('$_exitcode')) == 0 and phases == names
for name, expected in zip(names[:3], [0, 0, 64]):
    actual = sum(counts[name].values())
    print('[arrays] phase=%s calls=64 array-allocator-calls=%d raw-descriptors=%d object-types=%s' %
          (name, actual, raw_descriptors[name], dict(objects[name])))
    ok = ok and actual == expected and (expected != 0 or raw_descriptors[name] == 0)
ok = ok and not objects[names[0]]
if not ok:
    gdb.execute('quit 1')
print('PASS typed-byte-allocation')
end
