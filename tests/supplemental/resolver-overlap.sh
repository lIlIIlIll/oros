#!/usr/bin/env bash
# Run in pinned Daily shell: bash resolver-overlap.sh <daily> <new-disk-workdir> [independently-verified-new-daily-pass.sha256-file-digest]
set -euo pipefail
verify_gate() (
cd -- "$1"
if (($# == 2)); then sha256sum -c <<'PIN'
0713cc96c3051f862238fbc7402cb52f09ae764dacef7a4577bbd4a7427c8cb5  sources.sha256
597cd79b4f7bd626e4ab680b4c8aa19de97eaa3c5d0903ef56a54a8e7566d641  target/release/oros_linux/liboros_linux.net.resolver.a
a1c892c11a6f883cb6a5f7d1e8226b3a6dba63951597f82f97b89ca955367d22  target/release/oros_linux/oros_linux.net.resolver.cjo
10fe2e9c4d0529144e382c825fa0d435fa091f8512dbb5dafb93ad7d120c449b  native/liboros_linux_native.a
PIN
printf 'AUTH frozen-original\n'
elif (($# == 3)) && [[ $3 =~ ^[a-f0-9]{64}$ ]]; then
 # The caller must have authenticated the new receipt with the trusted verifier.
 printf '%s  daily-pass.sha256\n' "$3" | sha256sum -c -
 sha256sum --quiet -c daily-pass.sha256
 (cd source; sha256sum --quiet -c ../sources.sha256)
 printf 'AUTH verified-daily-pass=%s\n' "$3"
else exit 2; fi
)

# The CLI requires verify_gate first. A source-bound build rehearsal can
# separately measure these checks without claiming a completed Daily gate.
measure_overlap() (
umask 077
here=$(dirname "$(realpath "${BASH_SOURCE[0]}")"); d=$(realpath "$1"); mkdir -m700 "$2"; cd "$2"; mkdir tmp; export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"; ulimit -c 0
unset LD_PRELOAD
cjc -v | diff - "$d/sdk.txt"
grep -Fxq 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)' "$d/sdk.txt"
grep -Fxq 'Target: x86_64-unknown-linux-gnu' "$d/sdk.txt"
[[ $(uname -sm) == 'Linux x86_64' ]]
(cd "$here"; printf '%s  resolver-overlap.cj\n' f0f65cdd183d0d2836329b210fcd1881a3e5ff51e127cda5f424bacee51df00b | sha256sum -c -)
case $(sha256sum < "$d/source/linux/src/net/resolver/system_resolver.cj" | cut -d' ' -f1) in
 311f10f9f57905995284d41ffb3ea5db518311b3d045045c50d840e716de28f4)
    profile=frozen; io=86e20fc5c4b5c9a57723ccb0aa900e36ef63ba7ce5b8a4b17fd34b877f8f252c ;;
 49aa02e48d32ca15959fc3eeae9652be273e1bb0670d5638675f86e8ae284c22)
    io=$(sha256sum < "$d/source/core/src/io/contracts.cj" | cut -d' ' -f1)
    case "$io" in
      eb430fe9809b4ac574ad89739ccbf9dfe32586d002f55f59b72ed9af2d6318ab) profile=enum ;;
      6a5a80e32c139c2ad69f2d63980dfc20c676aa4787e623d0f8d1ff5f035aaad8) profile=enum-count ;;
      *) echo 'unreviewed typed completion source' >&2; exit 1 ;;
    esac ;;
 *) echo 'unreviewed resolver source' >&2; exit 1 ;;
esac
(cd "$d"
printf '%s  source/core/src/io/contracts.cj\n' "$io" | sha256sum -c -
cmp source/core/src/io/contracts.cj qualification/core/src/io/contracts.cj
sha256sum -c <<'PIN'
d9304f4a49af7849e91ec5f2101062e7803682737480bac8db79c3f57ea8512d  source/linux/native/ol_resolver.c
e35d1b549b4eb3f6aa2198aaabca05445257a08ff8ac28495c3c8e53490189c1  source/linux/native/ol_resolver.h
91cd52e843394dafdaa58b0e51e2fc9983aa3e5589c8bd63e8fcae225bf74a2a  qualification/linux/src/net/resolver/resolver_qualification.cj
PIN
cmp qualification/linux/src/net/resolver/system_resolver.cj source/linux/src/net/resolver/system_resolver.cj
cmp qualification/linux/src/net/resolver/resolver_qualification.cj source/consumer/qualification/resolver_qualification.cj
sha256sum sources.sha256 target/release/bin/main target/release/oros_linux/*resolver* native/liboros_linux_native.a)
printf '#include <unistd.h>\nint probe_released(void) {return access("both-waits",F_OK)==0;}\n' > signal.c
cc -c signal.c -o signal.o; ar rcs libsignalfixture.a signal.o
r="$d/target/release"; cp "$here/resolver-overlap.cj" overlap.cj
cjc --import-path="$r" overlap.cj -L "$r/oros" -L "$r/oros_linux" -L "$d/native" -L . -loros_linux.net.resolver -loros_linux -loros.net -loros.process -loros.fs -loros.env -loros.path -loros.io -loros.concurrent -loros.time -loros.bytes -loros.iter -lsignalfixture -loros_linux_native -lpthread -o probe > compile.log 2>&1
sym='_CN23oros_linux.net.resolver19LinuxSystemResolver8shutdownHv'
# Bind unrelocated method bytes independently of private compiler paths and
# load addresses; check the whole ordered landmark list in *both* linked ELFs.
python3 - "$sym" "$r/bin/main" "$r/oros_linux/liboros_linux.net.resolver.a" "$profile" "$r/oros/liboros.io.a" <<'PY'
import hashlib,sys,re,subprocess
from pathlib import Path
s=sys.argv[1]
def disassembly(exe,method=s):
 return subprocess.check_output(['objdump','-dw','--disassemble='+method,exe],text=True)
def fingerprint(t):
 return hashlib.sha256(b''.join(bytes.fromhex(h) for h in re.findall(r'^\s*[0-9a-f]+:\t([0-9a-f ]+)\t',t,re.M))).hexdigest()
profile=sys.argv[4]
digest,final_await={'frozen':('20b6ccdbadd9b4dbb3cbbb59c13daff9f8ff945f5d141ff470ab675be01d56fd',0xefd),
                    'typed':('2da16f1e21a1d550ce07a977de1a80c3f245dc205ff2d442db7868816152f50e',0xee1)}['frozen' if profile=='frozen' else 'typed']
if fingerprint(disassembly(sys.argv[3]))!=digest: raise SystemExit('unreviewed shutdown object code')
# Both typed versions have identical shutdown landmarks. Distinguish the new
# count guard in the actual I/O archive and both linked images, not by sources alone.
access='_CN7oros.io10Completion10laterCauseHl'
count='_CN7oros.io10Completion15laterCauseCountpgHv'
getter='cd2cc1df4d3f4222ec57be6a38cbb46f0bb2cd3bd1bf9fd72e6443295d0b5a99'
bounded=profile=='enum-count'
if bounded and (fingerprint(disassembly(sys.argv[5],access))!='2c73926c169e334428a3434e5bd5582f00b0614162e5ddf44e3e6288ebb0441b' or fingerprint(disassembly(sys.argv[5],count))!=getter):
 raise SystemExit('unreviewed later cause accessor object code')
wait='_CNab7Monitor4waitHRNat8DurationE'
join='_CN15oros.concurrent9ScopeTaskIG_E5awaitHv'
fault='_CN23oros_linux.net.resolver19LinuxSystemResolver15recordHardFaultHi'
expected=[(0x1e8,wait),(0x3ee,join),(0x4ff,wait),(0x60c,fault),(final_await,join)]
for exe in ('probe',sys.argv[2]):
 t=disassembly(exe)
 base=int(re.search(r'^([0-9a-f]+) <'+re.escape(s)+r'>:',t,re.M)[1],16)
 found=[(int(pc,16)-base,target) for pc,target in re.findall(r'^\s*([0-9a-f]+):[^\n]*\bcall\s+\S+ <([^>]+)>',t,re.M) if target in (wait,join,fault)]
 if found!=expected: raise SystemExit('unexpected qualified or probe ELF shutdown landmarks')
 if bounded:
  t=disassembly(exe,access)
  base=int(re.search(r'^([0-9a-f]+) <'+access+r'>:',t,re.M)[1],16)
  for off,instruction in [(0x37,r'jge\s+\S+ <'+access+r'\+0x138>'),(0x74,r'call\s+\S+ <_CNat25IndexOutOfBoundsException6<init>HRNat6StringE>'),(0x7d,r'call\s+\S+ <CJ_MCC_ThrowException@plt>'),(0x140,r'cmp\s+0x50\(%rcx\),%rax'),(0x144,r'setge\s+%al')]:
   if not re.search(r'^\s*'+format(base+off,'x')+r':\t[0-9a-f ]+\t'+instruction+r'$',t,re.M): raise SystemExit('unreviewed linked later cause bounds')
  if fingerprint(disassembly(exe,count))!=getter: raise SystemExit('unreviewed linked later cause count')
if bounded: print('CAUSE-INDEX lower=nonnegative upper=actual-count outside=IndexOutOfBoundsException verified-elfs=2')
w=[off for off,target in expected if target==wait]
print(f'PROFILE {profile} shutdown-text-sha256={digest} follower=+0x{w[0]:x} owner=+0x{w[1]:x} verified-elfs=2')
Path('observer.gdb').write_text('''set pagination off
set confirm off
set print thread-events off
set debuginfod enabled off
handle SIGUSR1 SIGUSR2 nostop noprint pass
python
from pathlib import Path
entries=0; seen=set(); destroys=0
class Mark(gdb.Breakpoint):
 def __init__(self,pc,role):
  super().__init__(pc,internal=True); self.role=role
 def stop(self):
  global entries,destroys
  if self.role=='entry': entries+=1
  elif self.role=='destroy':
   destroys+=1
   if not (seen=={'follower','owner'} and entries==2): raise gdb.GdbError('destroy ordering violation')
  else:
   seen.add(self.role)
   if len(seen)==2 and not Path('both-waits').exists():
    if entries!=2 or destroys!=0: raise gdb.GdbError('non-overlap')
    print('OBSERVE public-entries=2 follower=shutdownDone.wait owner=preparing.wait real-destroy-entries=0')
    Path('both-waits').touch(exist_ok=False)
  return False
'''+f'''Mark("*'{s}'",'entry')
Mark("*'{s}'+{w[0]}",'follower')
Mark("*'{s}'+{w[1]}",'owner')
Mark('*ol_resolver_destroy','destroy')
end
run
python
if entries!=3 or destroys!=1 or seen!={{'follower','owner'}} or int(gdb.parse_and_eval('$_exitcode'))!=0: raise gdb.GdbError('incomplete execution')
print('OBSERVE public-entries=3 sequential-replay=1 real-destroy-entries=1')
end
''')
PY
mkdir preflight
(cd preflight; timeout -k 2 15 ../probe preflight > public.log 2>&1)
grep -Fx 'PASS preflight public-empty=argument public-nul=argument unscoped=state lookup=0 scope-stop=Closed(0) staged-lookup=0 successor=65535 cap=1 wide>1 real-lookups=2' preflight/public.log
for mode in decision report epipe; do
 mkdir "$mode"; (cd "$mode"; timeout -k 3 30 gdb -nx -nh -q -batch -x ../observer.gdb --args ../probe "$mode" > debugger.log 2>&1)
 grep -Fx 'OBSERVE public-entries=2 follower=shutdownDone.wait owner=preparing.wait real-destroy-entries=0' "$mode/debugger.log"
 grep -Fx "PASS overlap mode=$mode lookups=1 staged=Closed(0) callers=2 original=same destroyAtEachReturn=1 sequentialReplay=same" "$mode/debugger.log"
 grep -Fx 'OBSERVE public-entries=3 sequential-replay=1 real-destroy-entries=1' "$mode/debugger.log"
done
)

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    (( $# == 2 || $# == 3 )) || exit 2
    verify_gate "$@"
    measure_overlap "$1" "$2"
fi
