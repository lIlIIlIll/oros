#!/usr/bin/env python3
"""Test export authorization, filtering, checksums, metadata and failure atomicity.

Uses release_selftest's small synthetic producer only. Never a product qualification.
"""
import hashlib
import tarfile
import tempfile
from pathlib import Path

import release_export as exporter
import release_selftest as fixture


def check_archive(path):
    with tarfile.open(path, 'r:') as archive:
        members = archive.getmembers()
        names = [member.name for member in members]
        assert sorted(set(names)) == names
        required = {'README.txt', 'SHA256SUMS', 'LICENSE', 'THIRD_PARTY_NOTICES.md',
                    'core/cjpm.toml', 'core/src/x.cj', 'linux/cjpm.toml', 'linux/src/cfg.toml',
                    'linux/src/net/network_qualification.cj', 'linux/native/x.h',
                    'linux/build_native.sh', 'native/LICENSE', 'native/THIRD_PARTY_NOTICES.md',
                    'native/liboros_linux_native.a', 'bin/oros-process-tool', 'bin/oros-config-http',
                    'oros-specification.tar', 'combined/oros/liboros.so', 'combined/oros/oros.bytes.cjo',
                    'combined/bytes/cjpm.toml', 'combined/bytes/src/main.cj',
                    'examples/process/cjpm.toml', 'examples/process/src/main.cj', 'core/src/testing/t.cj'}
        required.update({'docs/oros/api.md', 'docs/oros/encoding-streams.md',
                         'examples/encoding_stream/cjpm.toml', 'examples/encoding_stream/src/main.cj',
                         'examples/json_stream/cjpm.toml', 'examples/json_stream/src/main.cj'})
        required.add('linux/process-cfg/cjc')
        for name in exporter.inputs.PSL_SOURCE:
            exported = exporter.export_source_name(name)
            embedded = 'combined/mpl-source/' + exported
            required.update((exported, embedded))
            assert archive.extractfile(exported).read() == archive.extractfile(embedded).read()
        assert required <= set(names), required - set(names)
        assert not {'combined/oros/oros.testing.cjo', 'core/src/not_publish_test.cj', 'unexpected.log'} & set(names)
        assert not any(name.startswith(('consumer/', 'source/', 'qualification/')) for name in names)
        combined_manifest = archive.extractfile('combined/bytes/cjpm.toml').read()
        assert b'path-option = ["../oros"]' in combined_manifest
        assert b'compile-option = "-O2"' in combined_manifest
        assert b'--trimpath=' not in combined_manifest
        checksums = {}
        for line in archive.extractfile('SHA256SUMS').read().decode().splitlines():
            digest, name = line.split('  ', 1)
            assert name not in checksums
            checksums[name] = digest
        assert checksums.keys() == set(names) - {'SHA256SUMS'}
        for member in members:
            executable = member.name.startswith('bin/') or member.name in ('linux/build_native.sh', 'linux/process-cfg/cjc')
            expected_mode = 0o755 if executable else 0o644
            assert member.mode == expected_mode
            assert (member.type, member.mtime, member.uid, member.gid, member.uname, member.gname) == (
                tarfile.REGTYPE, 0, 0, 0, '', '')
            assert not member.pax_headers
            if member.name in checksums:
                with archive.extractfile(member) as entry:
                    assert hashlib.sha256(entry.read()).hexdigest() == checksums[member.name]


def expect_rejection(run, anchor, output, reason):
    try:
        exporter.export(run / 'daily', run / 'packaging-a', run / 'packaging-b', anchor, output)
    except (OSError, ValueError) as error:
        if reason not in str(error):
            raise AssertionError(f'unexpected rejection: {error}') from error
    else:
        raise AssertionError('export accepted invalid evidence or unsafe payload')
    assert not output.exists() and not list(output.parent.glob('.oros-export-*'))


def main():
    base = Path.home() / '.cache/agent-tmp'
    base.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base, prefix='oros-export-selftest.') as scratch:
        tmp = Path(scratch)
        source = fixture.build_fixture(tmp)
        fixture.SDK = 'Cangjie Compiler: 1.3.0-alpha.15 (cjnative)\nTarget: x86_64-unknown-linux-gnu\n'
        fixture.write(source / 'docs/oros/api.md',
                      '[source](../../src/core/src/x.cj) [scope](../../SUPPORT.md) [guide](encoding-streams.md)\n')
        psl = (Path(__file__).resolve().parent.parent / exporter.PSL_LIST).read_bytes()
        (source / exporter.PSL_LIST).write_bytes(psl)
        for name in exporter.STATIC_EXAMPLES:
            fixture.write(source / f'examples/{name}/cjpm.toml', fixture.MANIFEST)
            fixture.write(source / f'examples/{name}/src/main.cj', '// illustrative external fixture\n')
        fixture.write(source / 'src/core/src/not_publish_test.cj', '// test must not be exported\n')
        run = tmp / 'run'
        anchor = fixture.build_evidence(source, run)
        fixture.write(run / 'packaging-a/unexpected.log', '/home/example-user/internal\n')
        destination = tmp / 'public.tar'
        relocated = tmp / 'second-public.tar'
        args = (run / 'daily', run / 'packaging-a', run / 'packaging-b', anchor)
        digest = exporter.export(*args, destination)
        assert digest == exporter.export(*args, relocated)
        assert digest == exporter.inputs.sha256_file(destination) == exporter.inputs.sha256_file(relocated)
        check_archive(destination)
        with tarfile.open(destination, 'r:') as archive:
            assert archive.extractfile(exporter.PSL_LIST).read() == psl
            assert archive.extractfile('README.txt').readline().endswith(b' Daily 1.3.0-alpha.15\n')
            manual = archive.extractfile('docs/oros/api.md').read().decode()
            assert '[source](../../core/src/x.cj)' in manual and '[guide](encoding-streams.md)' in manual
            assert 'scope' in manual and 'SUPPORT.md' in manual and '](../../SUPPORT.md)' not in manual
        for bad in ('1.2.1', '1.3.0-alpha.15 extra', '1.3.0-'):
            try:
                exporter.delivery_guide(fixture.SDK.replace('1.3.0-alpha.15', bad).encode())
            except ValueError:
                continue
            raise AssertionError('accepted invalid delivery SDK')
        fixture.write(source / 'docs/oros/api.md', '[missing](../../core/src/absent.cj)\n')
        missing = tmp / 'missing-doc'
        missing_anchor = fixture.build_evidence(source, missing)
        expect_rejection(missing, missing_anchor, tmp / 'broken.tar', 'unresolved installation link')
        fixture.write(source / 'docs/oros/api.md', 'API\n')
        try:
            exporter.export(*args, destination)
        except ValueError as error:
            assert 'already exists' in str(error)
        else:
            raise AssertionError('export overwrote an existing release')
        assert exporter.inputs.sha256_file(destination) == digest
        expect_rejection(run, tmp / 'no-anchor', tmp / 'unauthorized.tar', 'trusted anchor missing')
        licence = run / 'packaging-a/native/LICENSE'
        licence.unlink()
        licence.symlink_to(run / 'packaging-a/inputs/LICENSE')
        expect_rejection(run, anchor, tmp / 'nonregular.tar', 'native/LICENSE')
        fixture.write(source / 'src/core/src/x.cj', 'x' * (exporter.READ_BLOCK - 3) + '/home/example-user/release\n')
        private_run = tmp / 'path-leak'
        private_anchor = fixture.build_evidence(source, private_run)
        expect_rejection(private_run, private_anchor, tmp / 'private.tar', 'private directory in exported payload')
        fixture.write(source / 'src/core/src/x.cj', 'x\n')
        (source / exporter.PSL_LIST).write_bytes(psl + b'\n// /root/example-user/release\n')
        changed_psl = tmp / 'changed-psl'
        changed_anchor = fixture.build_evidence(source, changed_psl)
        expect_rejection(changed_psl, changed_anchor, tmp / 'private-psl.tar', 'private directory in exported payload')
    print('PASS release-export-selftest (synthetic verifier/packaging evidence only)')


if __name__ == '__main__':
    main()
