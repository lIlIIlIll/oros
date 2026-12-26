#!/usr/bin/env python3
"""Export a verified Oros release as one deterministic, relocatable USTAR archive."""
import argparse
import hashlib
import io
import os
import re
import stat
import subprocess
import tarfile
import tempfile
from pathlib import Path

import release_inputs as inputs
import verify_delivery

STATIC_EXAMPLES = (*inputs.EXAMPLES, 'linux_file', 'process', 'process_tool', 'http_loopback', 'config_http', 'resolver')
FIXED_SOURCES = {*inputs.SPECIFICATION_MEMBERS,
                 *inputs.PSL_INPUTS,
                 'docs/oros/api.md', 'docs/oros/encoding-streams.md',
                 'src/core/cjpm.toml', 'src/platforms/linux/cjpm.toml',
                 'src/platforms/linux/src/cfg.toml', 'src/platforms/linux/build_native.sh',
                 inputs.PROCESS_SCAN_WRAPPER,
                 *(f'examples/{name}/cjpm.toml' for name in STATIC_EXAMPLES)}
FIXED_ARTIFACTS = {'oros-specification.tar': 'oros-specification.tar',
                   'native/LICENSE': 'native/LICENSE',
                   'native/liboros_linux_native.a': 'native/liboros_linux_native.a',
                   'process-tool-target/release/bin/main': 'bin/oros-process-tool',
                   'config-http-target/release/bin/main': 'bin/oros-config-http'}
COMBINED = 'source/combined-delivery/'
JSON_DELIVERY = 'source/json-delivery/'
PSL_LIST = 'third_party/public_suffix/public_suffix_list.dat'
# The audited upstream bytes contain public IANA /domains/root/db/ URLs.
# Keep the exception bound to those bytes and the two declared PSL members.
PSL_IANA_URLS_SHA256 = '4b673689999dbaca60b93fa3e1da5752505ef9717b1c4dc44acbfdafd35679ea'
READ_BLOCK = 128 * 1024
GUIDE = b'''Oros for the pinned Linux x86_64 Cangjie Daily 1.3.0-alpha.20261126001016

For public APIs and selection boundaries see docs/oros/api.md.
From the extracted root, run: sha256sum -c SHA256SUMS
Use this SDK for both CJPM and execution. This is not a minimum SDK claim.
The specification (including provenance) is in oros-specification.tar.
The notices and license travel with the archive. This is not a native combined,
TLS/HTTPS, libuv, or other libc/OS/architecture release. The oros.testing
public sources are optional static imports; no native qualification overlay
and no testing code in the pure combined shared object are shipped.
When present, json-delivery/ contains the separately selected JSON extensions;
the core JSON API uses combined/oros. Each distribution carries its own notices.

Before building either consumer, run these commands from the extracted root in
the same shell. The fresh build directory must be outside the extract:
    root=$PWD
    mkdir -p -m 700 "$HOME/.cache/agent-tmp"
    scratch=$(mktemp -d "$HOME/.cache/agent-tmp/oros-consumer.XXXXXXXX") || exit 1

Static source consumers (keep core/, linux/ and examples/ as siblings):
    (cd examples/process
        export OROS_PROCESS_CJC="$(command -v cjc)"
        export PATH="$root/linux/process-cfg:$PATH"
        OROS_NATIVE_DIR="$root/native" cjpm build --target-dir "$scratch/process")
    "$scratch/process/release/bin/main"
Expect PASS linux-process. Use this scanner shim only with the process-enabled
manifests (process and process_tool). linux_file selects file/stream without
that flag. http_loopback/config_http select numeric cleartext networking, and
resolver selects system resolution.
Do not replace the explicit archive path with a test/qualification archive.
The two ready-built applications are bin/oros-process-tool and bin/oros-config-http.
config-http accepts numeric http:// origins and a separate request target, not
HTTPS or host names. Parsing URI references does not select a network provider.

Relocatable pure combined consumer (no native provider):
    (cd combined/http_core && cjpm build --target-dir "$scratch/combined")
    export LD_LIBRARY_PATH="$root/combined/oros${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    binary="$scratch/combined/release/bin/main"
    readelf -d "$binary" | grep -F 'Shared library: [liboros.so]'
    env -u LD_PRELOAD LD_TRACE_LOADED_OBJECTS=1 "$binary" |
        grep -F "liboros.so => $root/combined/oros/liboros.so"
    env -u LD_PRELOAD "$binary"
Expect PASS http-core. Run this from a newly extracted/moved directory, not the
build evidence tree. combined/url, combined/bytes and combined/pure_io use the
same relative bin-dependencies. combined/oros is the supplied .so/.cjo provider.
After both consumers exit, remove the temporary build directory if desired:
    rm -r -- "$scratch"
'''


def export_source_name(name):
    if name.startswith('src/core/'):
        return 'core/' + name.removeprefix('src/core/')
    if name.startswith('src/platforms/linux/'):
        return 'linux/' + name.removeprefix('src/platforms/linux/')
    return name


def export_build_input(source_name, data):
    if source_name == 'src/platforms/linux/build_native.sh':
        return data.replace(b'$root/../../../LICENSE', b'$root/../LICENSE')
    if source_name == 'src/platforms/linux/cjpm.toml':
        return data.replace(b'path = "../../core"', b'path = "../core"')
    if source_name.startswith('examples/') and source_name.endswith('/cjpm.toml'):
        return (data.replace(b'path = "../../src/core"', b'path = "../../core"')
                    .replace(b'path = "../../src/platforms/linux"', b'path = "../../linux"'))
    return data


def read_regular_bytes(name, source):
    if source.resolve(strict=True) != source:
        raise ValueError(f'non-regular export input: {name}')
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode):
            raise ValueError(f'non-regular export input: {name}')
        return stream.read()


def production_source(name):
    if name in FIXED_SOURCES:
        return True
    parts = Path(name).parts
    if len(parts) < 3 or parts[-1].endswith('_test.cj'):
        return False
    if parts[:3] == ('src', 'core', 'src') or parts[:4] == ('src', 'platforms', 'linux', 'src'):
        # Keep the normal private *_qualification.cj stubs. Production calls
        # these even though the qualification overlay replacing them is private.
        return name.endswith('.cj')
    if parts[:4] == ('src', 'platforms', 'linux', 'native'):
        return Path(name).suffix in ('.c', '.h')
    return (len(parts) >= 4 and parts[0] == 'examples' and parts[1] in STATIC_EXAMPLES
            and parts[2] == 'src' and name.endswith('.cj'))


def combined_entry(name):
    if not name.startswith(COMBINED):
        return None
    tail = name[len(COMBINED):]
    parts = Path(tail).parts
    if tail in ('LICENSE', 'THIRD_PARTY_NOTICES.md', 'third_party/rfc7541/LICENSE',
                'oros/liboros.so', *inputs.JSON_LICENSES[:2]):
        return 'combined/' + tail
    if tail.startswith('mpl-source/') and tail.removeprefix('mpl-source/') in inputs.PSL_SOURCE:
        return 'combined/mpl-source/' + export_source_name(tail.removeprefix('mpl-source/'))
    if len(parts) == 2 and parts[0] == 'oros' and parts[1].endswith('.cjo'):
        return 'combined/' + tail
    if parts[0] in inputs.COMBINED_EXAMPLES:
        if len(parts) == 2 and parts[1] in ('cjpm.toml', 'cjpm.lock'):
            return 'combined/' + tail
        if len(parts) == 3 and parts[1] == 'src' and parts[2].endswith('.cj'):
            return 'combined/' + tail
    return None


def select(first, sources, artifacts):
    missing = FIXED_SOURCES - sources.keys()
    if missing:
        raise ValueError('missing required export source: ' + ', '.join(sorted(missing)))
    items = {}
    for name, digest in sources.items():
        if not production_source(name):
            continue
        target = export_source_name(name)
        source = first / 'inputs' / name
        if name in ('src/platforms/linux/cjpm.toml', 'src/platforms/linux/build_native.sh') or (
                name.startswith('examples/') and name.endswith('/cjpm.toml')):
            raw = read_regular_bytes(name, source)
            if hashlib.sha256(raw).hexdigest() != digest:
                raise ValueError(f'export input changed before packaging: {name}')
            rewritten = export_build_input(name, raw)
            if rewritten != raw:
                items[target] = (rewritten, hashlib.sha256(rewritten).hexdigest())
                continue
        items[target] = (source, digest)
    items['native/THIRD_PARTY_NOTICES.md'] = items['THIRD_PARTY_NOTICES.md']
    for name, target in FIXED_ARTIFACTS.items():
        items[target] = (first / name, artifacts[name])
    if inputs.JSON_GATE in sources:
        for member in inputs.json_delivery_members():
            name = JSON_DELIVERY + member
            items['json-delivery/' + member] = (first / name, artifacts[name])
    for name, digest in artifacts.items():
        target = combined_entry(name)
        if target is not None:
            items[target] = (first / name, digest)
    return items


def mode(name):
    executable = name.startswith('bin/') or name in ('linux/build_native.sh', 'linux/process-cfg/cjc')
    return 0o755 if executable else 0o644


def add(archive, name, stream, size):
    item = tarfile.TarInfo(name)
    item.size = size
    item.mode = mode(name)
    archive.addfile(item, stream)


def add_file(archive, name, source):
    if source.resolve(strict=True) != source:
        raise ValueError(f'non-regular export input: {name}')
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode):
            raise ValueError(f'non-regular export input: {name}')
        add(archive, name, stream, metadata.st_size)


def check_archive(file, expected, private):
    file.seek(0)
    overlap = max(map(len, private)) - 1
    with tarfile.open(fileobj=file, mode='r:') as archive:
        for name, digest in sorted(expected.items()):
            member = archive.next()
            if (member is None or member.name != name or member.type != tarfile.REGTYPE
                    or member.mode != mode(name) or member.uid or member.gid
                    or member.uname or member.gname or member.mtime or member.pax_headers):
                raise ValueError(f'wrong exported member or metadata: {name}')
            blocked = private
            if digest == PSL_IANA_URLS_SHA256 and name in (PSL_LIST, 'combined/mpl-source/' + PSL_LIST):
                blocked = private - {b'/root/'}
            with archive.extractfile(member) as payload:
                actual = hashlib.sha256()
                tail = b''
                for block in iter(lambda: payload.read(READ_BLOCK), b''):
                    actual.update(block)
                    window = tail + block if tail else block
                    if any(prefix in window for prefix in blocked):
                        raise ValueError(f'private directory in exported payload: {name}')
                    tail = window[-overlap:]
            if actual.hexdigest() != digest:
                raise ValueError(f'exported payload differs from its bound input: {name}')
        if archive.next() is not None:
            raise ValueError('unexpected member in exported archive')


def export(daily, first, second, anchor, output):
    daily, first, second, anchor, output = map(Path, (daily, first, second, anchor, output))
    if output.exists() or output.is_symlink():
        raise ValueError('export output already exists')
    # Work only from a full release verified by the live trusted checker.
    verify_delivery.verify(daily, first, second, anchor)
    daily, first, second = (path.resolve(strict=True) for path in (daily, first, second))
    parent = output.parent.resolve(strict=True)
    if any(run == parent or run in parent.parents for run in (daily, first, second)):
        raise ValueError('export output cannot be placed inside gate evidence')
    # Check the two copied inventories against the anchored packaging receipt,
    # not merely against whatever manifests happen to be present now.
    record = next(item for item in verify_delivery.load_anchor(anchor)['gates'] if item['gate'] == 'packaging-a')
    receipt_path = first / record['receipt']
    receipt = inputs.verify_manifest(first, receipt_path)
    if inputs.sha256_file(receipt_path) != record['receipt_sha256']:
        raise ValueError('packaging receipt changed before export')
    sources = inputs.verify_manifest(first / 'inputs', first / 'sources.sha256')
    artifacts = inputs.verify_manifest(first, first / 'artifacts.sha256')
    for manifest in ('sources.sha256', 'artifacts.sha256'):
        if inputs.sha256_file(first / manifest) != receipt[manifest]:
            raise ValueError(f'inventory changed before export: {manifest}')
    items = select(first, sources, artifacts)
    sums = {name: digest for name, (_, digest) in items.items()}
    sums['README.txt'] = hashlib.sha256(GUIDE).hexdigest()
    checksums = ''.join(f'{digest}  {name}\n' for name, digest in sorted(sums.items())).encode()
    sums['SHA256SUMS'] = hashlib.sha256(checksums).hexdigest()
    _, trimpath = inputs.trimpath_option(first)
    build = Path(trimpath.removeprefix('--trimpath=')).parent
    roots = (daily, first, second, build, Path.home(), Path(__file__).resolve().parent.parent)
    private = {os.fsencode(path) + b'/' for path in roots if path != Path('/')}
    private.update((b'/home/', b'/Users/', b'/root/', b'/run/user/', b'\\Users\\'))
    with tempfile.NamedTemporaryFile(dir=parent, prefix='.oros-export-') as pending:
        with tarfile.open(fileobj=pending, mode='w', format=tarfile.USTAR_FORMAT) as archive:
            for name in sorted(sums):
                if name == 'README.txt' or name == 'SHA256SUMS':
                    content = GUIDE if name == 'README.txt' else checksums
                    add(archive, name, io.BytesIO(content), len(content))
                elif isinstance(items[name][0], bytes):
                    content = items[name][0]
                    add(archive, name, io.BytesIO(content), len(content))
                else:
                    add_file(archive, name, items[name][0])
        pending.flush()
        check_archive(pending, sums, private)
        os.fsync(pending.fileno())
        digest = inputs.sha256_file(pending.name)
        os.chmod(pending.name, 0o644)
        # Publish atomically, without overwriting an output created meanwhile.
        os.link(pending.name, parent / output.name)
    return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--anchor', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    for name in ('daily', 'first', 'second'):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    try:
        digest = export(args.daily, args.first, args.second, args.anchor, args.output)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError, tarfile.TarError) as error:
        parser.exit(1, f'Cannot export delivery: {error}\n')
    print(f'{digest}  {args.output.name}')


if __name__ == '__main__':
    main()
