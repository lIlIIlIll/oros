#!/usr/bin/env python3
"""Export a verified Oros release as one deterministic, relocatable USTAR archive."""
import argparse
import hashlib
import io
import os
import posixpath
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
GUIDE_BODY = b'''\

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


def sdk_version(sdk):
    match = re.fullmatch(rb'Cangjie Compiler: (1\.3\.0(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?) \(cjnative\)\n'
                         rb'Target: x86_64-unknown-linux-gnu\n', sdk)
    if not match:
        raise ValueError('invalid Linux x86_64 cjnative Daily SDK record')
    return match[1].decode('ascii')


def delivery_guide(sdk):
    return f'Oros for the pinned Linux x86_64 Cangjie Daily {sdk_version(sdk)}\n'.encode() + GUIDE_BODY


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


# These references describe the source checkout, not installable components.
REPOSITORY_ONLY = {
    'DECISIONS.md', 'SUPPORT.md', 'docs/engineering/PROGRESS.md',
    'docs/oros/collection.md', 'docs/oros/collection-c1-c5-design.md', 'docs/oros/json-linear-regex.md',
    'examples/README.md', 'tests/consumer/src/collection_values.cj',
    *(f'examples/{name}/src/main.cj' for name in ('archive_index', 'archive_metrics', 'bundle')),
}
DOC_LINK = re.compile(r'\[([^\]\n]+)\]\(([^)\n]+)\)')
MANUALS = ('docs/oros/api.md', 'docs/oros/encoding-streams.md', 'THIRD_PARTY_NOTICES.md',
           'native/THIRD_PARTY_NOTICES.md', 'combined/THIRD_PARTY_NOTICES.md')


def installation_doc(name, raw, members):
    base = posixpath.dirname(name)

    def link(match):
        label, url = match.groups()
        if url.startswith(('https://', 'http://', '#')):
            return match[0]
        target, marker, anchor = url.partition('#')
        # The notices have one source root but three installation locations.
        origin = '' if name.endswith('THIRD_PARTY_NOTICES.md') else base
        relative = posixpath.normpath(posixpath.join(origin, target))
        installed = export_source_name(relative)
        if installed in members or installed == 'README.txt':
            return f'[{label}]({posixpath.relpath(installed, base)}{marker}{anchor})'
        if relative in REPOSITORY_ONLY or relative.startswith('evidence/'):
            return f'{label}（源码仓库：`{relative}{marker}{anchor}`）'
        raise ValueError(f'unresolved installation link in {name}: {url}')

    text = raw.decode().replace('`src/core/', '`core/')
    if name == 'docs/oros/api.md':
        text = text.replace('### 从源码运行', '### 从完整源码仓库运行（非安装包命令）')
        text = text.replace('# Oros API 入口与迁移\n', '# Oros API 入口与迁移\n\n'
                            '> 本包的安装范围见 [README.txt](../../README.txt)。标注“源码仓库”的资料、'
                            '未选配的 Provider 及源码构建命令不在本包内。\n', 1)
    return DOC_LINK.sub(link, text).encode()


def project_manuals(items):
    for name in MANUALS:
        source, digest = items[name]
        raw = read_regular_bytes(name, source)
        if hashlib.sha256(raw).hexdigest() != digest:
            raise ValueError(f'export input changed before packaging: {name}')
        data = installation_doc(name, raw, items)
        items[name] = data, hashlib.sha256(data).hexdigest()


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
        # Keep the original notice and its relative license link valid in both packages.
        for prefix in ('combined/', 'json-delivery/'):
            items[prefix + 'third_party/yjson/native/vendor/yyjson/LICENSE'] = items[
                'json-delivery/third_party/yyjson/LICENSE']
    for name, digest in artifacts.items():
        target = combined_entry(name)
        if target is not None:
            items[target] = (first / name, digest)
    project_manuals(items)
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


def check_manual_links(archive, members):
    for name in members:
        if name not in MANUALS and not name.endswith('/yjson/THIRD_PARTY_NOTICES.md'):
            continue
        with archive.extractfile(name) as stream:
            text = stream.read().decode()
        for _, url in DOC_LINK.findall(text):
            if url.startswith(('https://', 'http://', '#')):
                continue
            path = posixpath.normpath(posixpath.join(posixpath.dirname(name), url.partition('#')[0]))
            if path not in members:
                raise ValueError(f'unresolved installation link in {name}: {url}')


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
        check_manual_links(archive, expected)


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
    sdk = read_regular_bytes('sdk.txt', first / 'sdk.txt')
    if hashlib.sha256(sdk).hexdigest() != receipt['sdk.txt']:
        raise ValueError('SDK record changed before export')
    guide = delivery_guide(sdk)
    sums['README.txt'] = hashlib.sha256(guide).hexdigest()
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
                    content = guide if name == 'README.txt' else checksums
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
