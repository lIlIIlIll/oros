"""Check a protocol snapshot against the installed base before linking its native archive."""
import hashlib
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import release_export as export


SOURCE_GROUPS = (('core/src/', '.cj'), ('linux/src/', '.cj'), ('linux/native/', '.c'), ('linux/native/', '.h'))
FIXED = {'linux/src/cfg.toml', 'linux/build_native.sh', 'core/cjpm.toml', 'linux/cjpm.toml'}


def production(name):
    return name in FIXED or any(name.startswith(root) and name.endswith(ext) for root, ext in SOURCE_GROUPS)


def verify(run, base):
    source = run / 'src'
    protocol = export.inputs.verify_manifest(source, run / 'inputs.sha256')
    installed = export.inputs.verify_manifest(base, base / 'SHA256SUMS')
    expected = {}
    for name, digest in protocol.items():
        if not name.startswith(('src/core/', 'src/platforms/linux/')) or name.endswith('_test.cj'):
            continue
        target = export.export_source_name(name)
        if not production(target):
            continue
        if target in FIXED:
            raw = export.read_regular_bytes(name, source / name)
            if hashlib.sha256(raw).hexdigest() != digest:
                raise ValueError(f'protocol input changed: {name}')
            digest = hashlib.sha256(export.export_build_input(name, raw)).hexdigest()
        expected[target] = digest
    if not FIXED <= expected.keys():
        raise ValueError('missing protocol configuration or build inputs')
    for root, ext in SOURCE_GROUPS:
        if not any(name.startswith(root) and name.endswith(ext) for name in expected):
            raise ValueError(f'empty protocol source group: {root}*{ext}')
    actual = {name: digest for name, digest in installed.items() if production(name)}
    export.inputs.require_equal(expected, actual, 'protocol vs installed production sources')
    guide = export.delivery_guide((run / 'sdk.txt').read_bytes())
    if installed.get('README.txt') != hashlib.sha256(guide).hexdigest():
        raise ValueError('installed base guide differs from protocol SDK or exporter')
    return len(expected)


if __name__ == '__main__':
    print('Verified protocol sources:', verify(Path(sys.argv[1]), Path(sys.argv[2])))
