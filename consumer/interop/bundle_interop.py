"""Exercise examples/bundle against Python's independent file-format implementations."""
import gzip
import io
import random
import subprocess
import sys
import tarfile
import tempfile
import uuid
import zipfile
import zlib
from pathlib import Path


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def check_streams(run, root):
    for payload in (b'', b'abc' * 22000, random.Random(714).randbytes(74001)):
        (root / 'plain').write_bytes(payload)
        for name, bits in [('gzip', 31), ('zlib', 15), ('raw', -15)]:
            run('encode', name, 'plain', 'encoded')
            coded = (root / 'encoded').read_bytes()
            require(zlib.decompress(coded, bits) == payload, f'{name} encoder')
            enc = zlib.compressobj(wbits=bits)
            other = enc.compress(payload) + enc.flush()
            (root / 'peer').write_bytes(other)
            run('decode', name, 'peer', 'decoded')
            require((root / 'decoded').read_bytes() == payload, f'{name} decoder')
            for invalid in (other[:-1], other + b'!'):
                (root / 'peer').write_bytes(invalid)
                run('decode', name, 'peer', 'bad', expected=3)
                require(not (root / 'bad').exists(), 'invalid output published')
    (root / 'peer').write_bytes(gzip.compress(b'a') + gzip.compress(b'b'))
    run('decode', 'gzip', 'peer', 'bad', expected=3)


def make_tar(path, files):
    with tarfile.open(path, 'w', format=tarfile.USTAR_FORMAT) as archive:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))


def make_zip(path, files, method):
    with zipfile.ZipFile(path, 'w', compression=method) as archive:
        for name, data in files.items():
            archive.writestr(name, data)


def check_container(path, fmt, files):
    if fmt == 'tar':
        with tarfile.open(path, 'r:') as archive:
            require(archive.getnames() == list(files), 'TAR names')
            for member in archive:
                require(member.isfile() and archive.extractfile(member).read() == files[member.name], 'TAR file')
    else:
        method = zipfile.ZIP_DEFLATED if fmt == 'zip' else zipfile.ZIP_STORED
        with zipfile.ZipFile(path) as archive:
            require(archive.namelist() == list(files), 'ZIP names')
            for info in archive.infolist():
                require(info.compress_type == method and archive.read(info) == files[info.filename], 'ZIP file')


def check_archives(run, root):
    files = {'a.txt': b'123456789', 'src/空.txt': b'', 'src/group/c.txt': b'payload' * 9000}
    for name, data in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_bytes(data)
    for fmt in ('tar', 'store', 'zip'):
        receipt = run('pack', fmt, 'out', '1.0.0+test', '1.0.0', '2.0.0', '**/*.txt', *files, 'missing.bin')
        batch, version, count = receipt.split()
        require(uuid.UUID(batch).version == 4 and (version, count) == ('1.0.0+test', '3'), 'batch selection')
        check_container(root / 'out', fmt, files)
        if fmt == 'tar':
            make_tar(root / 'in', files)
        else:
            make_zip(root / 'in', files, zipfile.ZIP_STORED if fmt == 'store' else zipfile.ZIP_DEFLATED)
        if fmt == 'zip':
            run('inspect', 'store', 'in', '7', expected=5)
        target = 'store' if fmt == 'tar' else 'tar'
        run('convert', fmt, target, 'in', 'converted')
        check_container(root / 'converted', target, files)
        sample = run('inspect', fmt, 'in', '7')
        require(sample == run('inspect', target, 'converted', '7'), 'sampling depends on container')
        rows = {bytes.fromhex(n).decode(): (int(size), int(c), int(h))
                for n, size, c, h in (row.split() for row in sample.splitlines())}
        require(rows.keys() == files.keys(), 'sampled entries')
        require(rows['a.txt'] == (9, 0xe3069283, 0x8cb841db40e6ae83), 'published checksum vectors')
    run('pack', 'tar', 'bad', '2.0.0', '1.0.0', '2.0.0', '*', 'missing', expected=4)
    require(not (root / 'bad').exists(), 'out-of-range version published')


def check_headers(run, root):
    path = root / 'headers'
    make_tar(path, {'a': b'payload'})
    tar = path.read_bytes()
    for offset in (100, 108, 116, 136, 500, 511):
        data = bytearray(tar)
        data[offset] = ord('x')
        data[148:156] = b' ' * 8
        data[148:156] = b'%06o\0 ' % sum(data[:512])
        path.write_bytes(data)
        run('inspect', 'tar', path, '7', expected=3)

    for method in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        make_zip(path, {'空': b'payload'}, method)
        data = bytearray(path.read_bytes())
        central = data.index(b'PK\x01\x02')
        for options in (2, 4, 6):
            data[6] = data[central + 8] = options
            path.write_bytes(data)
            run('inspect', 'zip', path, '7', expected=0 if method == zipfile.ZIP_DEFLATED else 3)
        data[7] = data[central + 9] = 0
        path.write_bytes(data)
        run('inspect', 'zip', path, '7', expected=3)


def check_rejections(run, root):
    path = root / 'invalid'
    make_tar(path, {'../escape': b'x'})
    run('inspect', 'tar', path, '7', expected=3)
    make_zip(path, {'/absolute': b'x'}, zipfile.ZIP_DEFLATED)
    run('inspect', 'zip', path, '7', expected=3)
    with zipfile.ZipFile(path, 'w') as archive:
        link = zipfile.ZipInfo('link')
        link.external_attr = 0o120777 << 16
        archive.writestr(link, 'target')
    run('inspect', 'zip', path, '7', expected=3)
    make_zip(path, {'a': b'abcdef'}, zipfile.ZIP_DEFLATED)
    data = bytearray(path.read_bytes())
    # Keep local and directory declarations consistent but one byte below actual output.
    data[22] = 5
    data[data.index(b'PK\x01\x02') + 24] = 5
    path.write_bytes(data)
    run('inspect', 'zip', path, '7', expected=3)


def main(executable):
    with tempfile.TemporaryDirectory(prefix='oros-bundle-') as tmp:
        root = Path(tmp)

        def run(*args, expected=0):
            result = subprocess.run([executable, *args], cwd=root, capture_output=True, text=True, timeout=15)
            require(result.returncode == expected, f'{args[:2]}: {result.returncode}: {result.stdout} {result.stderr}')
            return result.stdout

        check_streams(run, root)
        check_archives(run, root)
        check_headers(run, root)
        check_rejections(run, root)
    print('PASS bundle gzip zlib raw tar store zip')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(strict=True))
