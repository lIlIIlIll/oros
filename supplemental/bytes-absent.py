#!/usr/bin/env python3
"""Provider-absent compiler replay. Archive SHA-256 must come from trusted publication input."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import mmap


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--archive', type=Path, required=True)
    ap.add_argument('--archive-sha256', required=True)
    ap.add_argument('--sdk-home', type=Path, required=True, help='installed Daily cangjie/ (not stdx)')
    ap.add_argument('--out', type=Path, required=True, help='new private directory on disk')
    ap.add_argument('--direct-cjc', action='store_true', help='also usable without even the package manager and its private compression implementation')
    args = ap.parse_args()
    os.umask(0o077)
    out = args.out.resolve(); out.mkdir(mode=0o700, exist_ok=False)
    sdk = args.sdk_home.resolve(strict=True)
    archive = args.archive.open('rb')
    if hashlib.file_digest(archive, 'sha256').hexdigest() != args.archive_sha256:
        raise ValueError('trusted archive digest mismatch')
    archive.seek(0)
    source = out / 'source'; source.mkdir()
    build = out / 'build'; build.mkdir(); (build / 'oros').mkdir()
    tmp = out / 'tmp'; tmp.mkdir()
    home = out / 'home'; home.mkdir()
    files = {}
    def bind(path, dest):
        path = path.resolve(strict=True)
        if not path.is_file() or dest in files:
            raise ValueError(dest)
        files[dest] = path
    platform = 'linux_x86_64_cjnative'
    runtime = f'runtime/lib/{platform}'
    lib = f'lib/{platform}'
    llvm = 'third_party/llvm'
    for item in ('bin/cjc', f'{llvm}/bin/opt', f'{llvm}/bin/llc', f'{llvm}/bin/llvm-objcopy', f'{llvm}/lib/libLLVM-15.so', f'modules/{platform}/std/std.core.cjo', f'{lib}/cjld.lds', f'{lib}/cjstart.o', f'{lib}/libcangjie-std-core.a', f'{lib}/libclang_rt-builtins.a', f'{lib}/libboundscheck.so', f'{runtime}/libcangjie-runtime.so'):
        bind(sdk/item, '/sdk/'+item)
    private_tool = '/sdk/tools/bin/cjpm'
    if not args.direct_cjc:
        bind(sdk/'tools/bin/cjpm', private_tool)
        # CJPM scans and compiles the core package, including the IOErrorKind
        # derive. Only the compiler loads these macro libraries.
        for pkg in ('ast binary collection convert deriving deriving.api deriving.builtins deriving.impl '
                    'deriving.resolve env fs io math net overflow sort sync time unicode').split():
            item = f'modules/{platform}/std/std.{pkg}.cjo'
            bind(sdk/item, '/sdk/'+item)
        macro_units = ('ast binary collection convert core deriving deriving.api deriving.builtins '
                       'deriving.impl deriving.resolve io math sync time unicode').split()
        for item in ('third_party/flatbuffers/modules/flatbuffers.cjo', f'{runtime}/libboundscheck.so',
                     *(f'{runtime}/libcangjie-std-{pkg}.so' for pkg in macro_units)):
            bind(sdk/item, '/sdk/'+item)
    # Standard tool names, real unmodified SDK LLVM executables (the host's GNU tools require libz).
    bind(sdk/llvm/'bin/llvm-ar', '/usr/bin/ar')
    bind(sdk/llvm/'bin/ld.lld', '/usr/bin/ld')
    bind(Path('/usr/bin/bash'), '/usr/bin/bash')
    for item in ('ld-linux-x86-64.so.2','libc.so.6','libpthread.so.0','libdl.so.2','libstdc++.so.6','libgcc_s.so.1','libm.so.6','libmvec.so.1','librt.so.1','libreadline.so.8','libncursesw.so.6','libc.so','libm.so','libc_nonshared.a','Scrt1.o','crti.o','crtn.o'):
        bind(Path('/usr/lib')/item, '/usr/lib/'+item)
    gcc_root = Path(subprocess.check_output(['gcc','-print-libgcc-file-name'],text=True).strip()).resolve().parent
    gcc_prefix = gcc_root.relative_to('/usr/lib/gcc')
    for item in ('crtbeginS.o', 'crtendS.o'):
        bind(gcc_root/item, '/usr/lib/gcc/'+str(gcc_prefix/item))
    # The source set is derived from the authenticated archive; include *all* files in both compiled packages.
    with archive, tarfile.open(fileobj=archive, mode='r:') as tar:
        for entry in tar:
            name = entry.name
            prefix = 'core/src/bytes/' if args.direct_cjc else 'core/src/'
            if not (name.startswith((prefix, 'examples/bytes/')) or name=='core/cjpm.toml'):
                continue
            if entry.isdir(): continue
            if not entry.isfile() or not re.fullmatch(r'(core/src(?:/[A-Za-z_0-9]+)*|examples/bytes/src)/[A-Za-z_0-9]+\.cj|(?:core|examples/bytes)/cjpm\.toml', name):
                raise ValueError('unexpected consumer input '+name)
            p = source/name; p.parent.mkdir(parents=True, exist_ok=True)
            with p.open('xb') as sink: sink.write(tar.extractfile(entry).read())
            bind(p, ('/source/' if args.direct_cjc else '/out/src/')+name)
        archive.seek(0)
        if hashlib.file_digest(archive, 'sha256').hexdigest() != args.archive_sha256:
            raise ValueError('archive changed during extraction')
    # Static provider signatures catch, in particular, the linked zlib in official cjpm that ldd misses.
    marks = re.compile(rb'(?: deflate | inflate )\d+\.\d+\.\d+ Copyright|OpenSSL [1-9]\.\d+\.\d+|SQLite format 3\x00')
    for dest,p in files.items():
        if dest == private_tool:
            if digest(p) != '25f5b447cd212575ed72b07ade4fec3ef6cb54acb08fa742d262117e56646e46':
                raise ValueError('unknown cjpm private implementation; review the new tool explicitly')
            continue
        if not p.stat().st_size: continue
        with p.open('rb') as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as payload:
            if (hit:=marks.search(payload)): raise ValueError(f'{dest}: {hit.group()!r}')
    inventory = {dest:digest(p) for dest,p in sorted(files.items())}
    native = {k:v for k,v in inventory.items() if k.startswith(('/usr/','/sdk/'))}
    toolchain = hashlib.sha256(json.dumps(native,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    expected = ('b2f7f133769829b3205fecdd73f86a12ab247bcd28a5db0d590946759c191851' if args.direct_cjc else 'd57270d0fcda8e6bd5328bd89db5cdc0556ce51e308a606c14c0797f1ff21e3b')
    if toolchain != expected: raise ValueError('unreviewed SDK/system input closure: '+toolchain)
    (out/'allowlist.json').write_text(json.dumps(inventory,sort_keys=True,indent=2)+'\n')
    ldpath = f'/sdk/{runtime}:/sdk/{lib}:/sdk/{llvm}/lib:/usr/lib'
    cmd = ['bwrap','--unshare-all','--die-with-parent','--new-session','--cap-drop','ALL','--clearenv','--proc','/proc','--dev','/dev','--symlink','usr/lib','/lib64','--symlink','usr/lib','/lib','--symlink','usr/bin','/bin','--symlink','bash','/usr/bin/sh','--bind',str(home),'/home/build','--bind',str(build),'/out','--bind',str(tmp),'/tmp','--setenv','HOME','/home/build','--setenv','PATH','/sdk/tools/bin:/sdk/bin:/usr/bin','--setenv','LANG','C','--setenv','LC_ALL','C','--setenv','TMPDIR','/tmp','--setenv','TMP','/tmp','--setenv','TEMP','/tmp','--setenv','CANGJIE_HOME','/sdk','--setenv','CANGJIE_SDK_ROOT','/sdk','--setenv','LD_LIBRARY_PATH',ldpath,'--setenv','CJ_SDK_LIBPATH',ldpath]
    for dest,p in sorted(files.items()): cmd += ['--ro-bind',str(p),dest]
    cmd += ['--remount-ro','/','--chdir','/out','/usr/bin/bash','-euc',r'''
shopt -s globstar dotglob nullglob
# Enumerate actual ordinary files (not aliases, pseudo-filesystems or any host root). No generated inputs yet.
for root in /*; do
  case "$root" in /proc|/dev) continue;; esac
  [[ ! -L $root ]] || continue
  [[ ! -f $root ]] || printf 'input %s\n' "$root"
  for x in "$root"/**/*; do [[ ! -L $x && -f $x ]] && printf 'input %s\n' "$x"; done
done
/sdk/bin/cjc -v
/usr/bin/ld --version
/usr/bin/ar --version
paths=(-L/usr/lib -L/sdk/lib/linux_x86_64_cjnative -L/sdk/runtime/lib/linux_x86_64_cjnative -L/sdk/third_party/llvm/lib)
/usr/bin/ld -shared /usr/lib/crti.o "${paths[@]}" -lm -o /tmp/control.so
printf 'linkable control -lm\n'
for name in ssl crypto z sqlite3 pq mysqlclient mariadb odbc; do
  if error=$(/usr/bin/ld -shared /usr/lib/crti.o "${paths[@]}" -l"$name" -o /tmp/check.so 2>&1); then exit 12; fi
  [[ $error == *"unable to find library -l$name"* ]] || { printf '%s\n' "$error"; exit 13; }
  printf 'unavailable -l%s\n' "$name"
done
if [[ -x /sdk/tools/bin/cjpm ]]; then
  cd /out/src/examples/bytes
  /sdk/tools/bin/cjpm build -V -j 4 --target-dir /out/target
  product=/out/target/release/bin/main
else
  /sdk/bin/cjc -V -p /source/core/src/bytes --output-type staticlib -o /out/oros/liboros.bytes.a
  /sdk/bin/cjc -V -p /source/examples/bytes/src --import-path /out/oros -L /out/oros -loros.bytes -o /out/bytes
  product=/out/bytes
fi
/lib64/ld-linux-x86-64.so.2 --list "$product"
"$product"
''']
    with (out/'sandbox.log').open('w') as log:
        result = subprocess.run(cmd,stdout=log,stderr=subprocess.STDOUT,env={'PATH':os.defpath},timeout=300)
    log = (out/'sandbox.log').read_text(); lines = log.splitlines()
    if result.returncode: raise SystemExit(f'sandbox exited {result.returncode}: {lines[-6:]}')
    observed = sorted(l[6:] for l in lines if l.startswith('input '))
    if observed != sorted(files): raise ValueError('root inventory mismatch '+str(set(observed)^set(files)))
    if not re.search(r'1\.3\.0-alpha\.20261126001016', log) or lines[-1:]!=['PASS bytes']:
        raise ValueError('unexpected compiler identity or consumer result')
    product = build/('bytes' if args.direct_cjc else 'target/release/bin/main')
    if any(digest(p) != inventory[dest] for dest,p in files.items()):
        raise ValueError('input changed during build')
    loader = sorted(re.findall(r'(?m)^\s*(\S+) => /(?:sdk|usr)/\S+ \(0x[0-9a-f]+\)$', log))
    if loader != sorted('libcangjie-runtime.so libboundscheck.so libm.so.6 libc.so.6 libstdc++.so.6 libgcc_s.so.1 libpthread.so.0 libdl.so.2'.split()):
        raise ValueError('unexpected consumer loader closure '+str(loader))
    marker = 'PASS minimal-environment no-openssl no-zlib no-db-drivers bytes-built'
    witness = {'scope':'packages 2.2(1), consumer providers absent; not release qualification', 'mode':'direct-cjc' if args.direct_cjc else 'cjpm', 'private_zlib_in_cjpm':not args.direct_cjc, 'trusted_archive':args.archive_sha256,'allowlist_sha256':digest(out/'allowlist.json'),'root_input_files':len(files),'product_sha256':digest(product),'observed_result':'PASS bytes', 'marker':marker}
    witness.update(toolchain_sha256=toolchain, loader_dsos=loader, link_positive='-lm', link_refused=[l.split()[-1] for l in lines if l.startswith('unavailable -l')])
    (out/'witness.json').write_text(json.dumps(witness,indent=2)+'\n'); print(json.dumps(witness)); print(lines[-1]); print(marker)

if __name__ == '__main__': main()
