#!/usr/bin/env python3
"""Provenance rules for the retained inputs of the two release gates.

`release_runner.py` freezes a source inventory, runs `validate.sh` once and
`validate_packaging.sh` twice into fresh directories, and anchors the resulting
receipts.  This module owns the decisions those receipts do not encode:

* the post-build tree is the retained snapshot plus the single allowed
  `--trimpath` manifest rewrite and the generated trees the gate declares;
* no compilable `.cj`/`.c`/`.h`/`.toml` file sits under a copied package root
  without being named by `sources.sha256`, both in the retained `inputs/` copy
  and in the tree actually built;
* the combined provider was built from exactly the selected pure `src/core/src`
  tree, with `src/core/src/testing` excluded;
* every combined-delivery example holds exactly its declared inputs and the
  generated manifest from the declared template;
* the Daily qualification tree is exactly the snapshot plus explicitly named
  substitutions, each bound to a retained input, with no unlisted file; a
  declared target may be a qualification-only unit, since the runner names the
  exact retained source it comes from (never a production stub);
* every log the gate must retain exists, is non-empty, and matches
  `events.sha256` when the orchestrator wrote one.

Trust boundary
--------------
These checks prove internal consistency of retained evidence.  They do not
resist an operator who can rewrite the snapshot, the receipts, the logs and the
runner together; the runner remains the trusted issuer.  This module exists so
the issuer and the verifier apply one copy of the rules instead of two.

The declared lists below are the single source for both scripts.  A physically
missing required input fails the manifest check, and a new consumer omitted
from the declarations fails the delivery/log checks rather than disappearing.

All diagnostics name evidence relatively; none prints a machine path.
"""
import argparse
import csv
import hashlib
import os
import re
import shlex
import sys
import tarfile
import tempfile
import tomllib
from pathlib import Path

SOURCE_SUFFIXES = ('.cj', '.c', '.h')
CONFIG_NAME = 'cjpm.toml'
COMPILED_SUFFIXES = SOURCE_SUFFIXES + ('.toml',)
LOCK = 'cjpm.lock'
TRIMPATH_LOG = 'trimpath.log'
LOG_MANIFEST = 'events.sha256'
HEX = re.compile(r'[0-9a-f]{64}\Z')

DAILY_ROOTS = ('src/core', 'src/platforms/linux', 'tests/consumer', 'examples')
QUALIFICATION_ROOTS = ('src/core', 'src/platforms/linux', 'tests/consumer')
JSON_MODULES = ('src/json/json_macros', 'src/json/json_algorithms', 'src/json/json_backends',
                'src/json/json_native_primitives', 'src/json/json_native_accel', 'src/json/json_native',
                'src/json/json_yyjson', 'src/json/json_schema_formats')
JSON_LICENSES = ('third_party/yjson/LICENSE', 'third_party/yjson/THIRD_PARTY_NOTICES.md',
                 'third_party/yjson_macros/LICENSE', 'third_party/yyjson/LICENSE')
JSON_PACKAGE_ROOTS = (*JSON_MODULES, 'src/json/json_qualification', 'third_party/yyjson')
EMPTY_COMPILE_OPTION = re.compile(r'^(\s*compile-option\s*=\s*)""(\s*)$', re.M)
COMPILE_OPTION = re.compile(r'^(\s*compile-option\s*=\s*"[^"\n]+)(")', re.M)

JSON_GATE = 'src/json/json_qualification/verify_packages.sh'
JSON_HEADERS = ('src/json/json_native_primitives/native/ol_json_compact.h',
                'src/json/json_native_primitives/native/ol_json_scanner.h',
                'src/json/json_yyjson/native/ol_json_yyjson.h',
                'src/json/json_schema_formats/native/ol_schema_formats.h')
JSON_STANDALONE = ('algorithms', 'yyjson', 'custom', 'accel', 'formats')
JSON_CONSUMERS = {
    'smoke': 'oros_json_installed_native',
    'macro': 'oros_json_codec_consumer',
    'deriving': 'oros_value_deriving_consumer',
}
JSON_REJECTIONS = ('json_ctor_mismatch', 'json_double_using', 'json_duplicate_alias', 'json_duplicate_name',
                   'json_enum_duplicate_name', 'json_enum_multiple_name', 'json_field_missing_type',
                   'json_immutable_no_ctor', 'json_polymorphic_discriminator_conflict',
                   'json_polymorphic_duplicate_discriminator', 'json_polymorphic_empty',
                   'json_subtype_invalid', 'json_unsupported_decl', 'missing_protocol', 'removed_json_value')
PRODUCTION_ROOTS = ('src/core', 'src/platforms/linux', 'examples', 'tests/consumer', *JSON_PACKAGE_ROOTS)

# Declared selections, mirrored from validate_packaging.sh.  A new consumer
# must be added here; otherwise its logs and artifacts drop out silently.
EXAMPLES = ('bytes', 'time', 'path', 'concurrent', 'text', 'sync', 'testing',
            'pure_io', 'pipe', 'tools', 'fs', 'url', 'process_policy', 'http_core',
            'encoding_stream', 'json_stream', 'collection')
COMBINED_EXAMPLES = ('bytes', 'pure_io', 'url', 'http_core', 'collection', 'json_stream')
STATIC_EXAMPLES = (*EXAMPLES, 'linux_file', 'process', 'process_tool', 'http_loopback', 'config_http', 'resolver')

PROPOSALS = ('design', 'packages', 'platform', 'foundations', 'native-io', 'provider')
COMPANIONS = ('fs', 'process', 'provider-resource-kinds', 'wirestack-migration',
              'wirestack-interfaces', 'wirestack-intake', 'wirestack-matrix', 'wirestack-network',
              'wirestack-http1', 'wirestack-http2', 'wirestack-tls', 'wirestack-tls-native',
              'wirestack-content')
SPECIFICATION_MEMBERS = (
    *(f'docs/oros/{page}.md' for page in PROPOSALS),
    *(f'docs/oros-io/{prefix}{page}.md' for prefix in ('', 'async/')
      for page in ('design', 'interfaces', 'behavior', 'rationale')),
    *(f'docs/oros/{page}.md' for page in COMPANIONS),
    'docs/oros/wirestack-sources.tsv', 'docs/oros/wirestack-gates.tsv', 'docs/oros/wirestack-assertions.tsv',
    'LICENSE', 'THIRD_PARTY_NOTICES.md', 'third_party/rfc7541/LICENSE',
)
PSL_INPUTS = tuple('third_party/public_suffix/' + name for name in (
    'LICENSE.MPL-2.0', 'source.json', 'generate.py', 'public_suffix_list.dat'
))
PSL_SOURCE = (*PSL_INPUTS, 'src/core/src/http/public_suffix_data.cj')

# The complete set of substitutions validate.sh may make on the qualification
# copy. No undeclared substitution can change the compiled tree.
DAILY_OVERLAYS = (
    ('tests/consumer/qualification/m23_completion_storage.cj',
     'src/core/src/io/completion_storage.cj'),
    ('tests/consumer/qualification/linux_exit.cj',
     'src/platforms/linux/src/exit_qualification.cj'),
    ('tests/consumer/qualification/process_qualification.cj',
     'src/platforms/linux/src/process_qualification.cj'),
    ('tests/consumer/qualification/network_qualification.cj',
     'src/platforms/linux/src/net/network_qualification.cj'),
    ('tests/consumer/qualification/resolver_qualification.cj',
     'src/platforms/linux/src/net/resolver/resolver_qualification.cj'),
    ('tests/consumer/qualification/probe_qualification.cj',
     'src/platforms/linux/src/probe_qualification.cj'),
)

PROCESS_SCAN_WRAPPER = 'src/platforms/linux/process-cfg/cjc'

PACKAGING_EXTRAS = (
    *SPECIFICATION_MEMBERS,
    *PSL_INPUTS,
    'docs/oros/api.md', 'docs/oros/encoding-streams.md',
    'scripts/validate_packaging.sh', 'scripts/release_gate.sh', 'scripts/verify_delivery.py', 'scripts/release_inputs.py',
    'src/platforms/linux/build_native.sh', PROCESS_SCAN_WRAPPER, 'tests/consumer/interop/http_interop.py',
    'tests/consumer/interop/process_tool_interop.py', 'tests/consumer/native/process_tool_child.c',
    'tests/consumer/native/process_tool_reap.c',
    'tests/consumer/interop/config_http_interop.py', 'tests/consumer/native/config_http_connect.c',
    'tests/consumer/negative/qualification_surface.cj', 'tests/consumer/negative/io_error_kind.cj',
    'tests/consumer/negative/collection_surface.cj', 'tests/consumer/negative/collection_unselected.cj',
    'tests/consumer/negative/collection_d063.cj',
    'tests/consumer/negative/process_qualification_surface.cj',
    'tests/consumer/negative/process_module_surface.cj',
    'tests/consumer/negative/process_not_selected.cj',
    'tests/consumer/negative/network_qualification_surface.cj',
    'tests/consumer/negative/network_registry_surface.cj',
    'tests/consumer/negative/resolver_qualification_surface.cj',
    'tests/consumer/qualification/network_qualification.cj',
    'tests/consumer/qualification/resolver_qualification.cj',
    'tests/consumer/negative/linux_probe_surface.cj',
    'src/platforms/linux/src/cfg.toml', 'tests/consumer/native/process_inheritance.c',
    *JSON_LICENSES, 'scripts/build_json_native.sh', 'scripts/verify_yjson_intake.py',
    'docs/oros/yjson-intake.md', 'docs/oros/yjson-api.tsv', 'docs/oros/yjson-sources.tsv',
    'docs/oros/yjson-assertions.tsv', 'docs/oros/yjson-oros-obligations.tsv',
    'src/json/json_qualification/run_standards.py', 'src/json/json_qualification/verify_native.sh',
    'src/json/json_qualification/verify_installed_colink.sh',
    JSON_GATE, 'src/json/json_qualification/measure_value.py',
    'src/json/json_qualification/make_value_vectors.py', 'src/json/json_qualification/run_macro_docs.py',
    'src/json/json_qualification/replay_consumers.py',
    'src/json/json_qualification/installed_probe.py', 'src/json/json_qualification/replay_programs.py',
    'src/json/json_qualification/replay_doc_profiles.py', 'src/json/json_qualification/replay_benchmark_inputs.py',
    'src/json/json_qualification/compare_java_fixtures.py', 'src/json/json_qualification/replay_seven_preflight.py',
)
DAILY_SCENARIO_PLAN = 'scripts/daily_scenarios.tsv'
DAILY_EXTRAS = ('scripts/validate.sh', 'scripts/release_gate.sh', DAILY_SCENARIO_PLAN, PROCESS_SCAN_WRAPPER,
                'scripts/matrix.py', 'scripts/release_inputs.py', 'scripts/verify_delivery.py')

PRODUCTION_FIXED_LOGS = (
    'source-check.log',
    'specification-check.log',
    TRIMPATH_LOG,
    'qualification-surface.log', 'io-error-kind-negative.log',
    'collection-surface-negative.log', 'collection-unselected-negative.log',
    'combined-collection-surface-negative.log', 'combined-collection-unselected-negative.log',
    'combined-build.log',
    'combined-input-paths.log',
    'native-build.log',
    'linux-build.log',
    'linux.log',
    'linux-probe-surface.log',
    'process-not-selected.log',
    'linux-process-build.log',
    'linux-process.log',
    'process-tool-build.log', 'process-tool-interop.log',
    'production-inheritance.log',
    'http-loopback-build.log',
    'http-loopback.log',
    'http-interop.log',
    'config-http-build.log', 'config-http-interop.log',
    'resolver-build.log',
    'resolver.log',
    'resolver-symbol-negative.log',
    'network-symbol-negative.log',
    'process-symbol-negative.log',
    'numeric-minimal-build.log',
    'numeric-minimal.log',
    'process-qualification-surface.log',
    'process-module-surface.log',
    'network-qualification-surface.log',
    'resolver-qualification-surface.log',
    'linux_file-missing-native.log',
    'process-missing-native.log',
    'bytes-large.log',
    'subscribe-control.log', 'subscribe-capped.log',
    'archive.members', 'archive.symbols', 'archive.undefined',
    *(f'{name}{suffix}' for name in (
        'linux', 'linux-process', 'process-tool', 'http-loopback', 'config-http',
        'resolver', 'combined-provider',
        *(example.replace('_', '-') for example in EXAMPLES),
        *(f'combined-{example}' for example in COMBINED_EXAMPLES),
    ) for suffix in ('.dynamic', '.symbols')),
    *(f'storage-{mode}-{container}.log' for mode in ('control', 'capped')
      for container in ('bytebuffer', 'memorystream')),
    *(f'collection-oom-{mode}-{step}.log' for mode in ('control', 'capped')
      for step in ('order', 'index', 'clear')),
)
PRODUCTION_JSON_LOGS = (
    'json-packaging.log',
    *(f'json-packaging/{Path(package).name}.log' for package in JSON_MODULES),
    *(f'json-packaging/{name}.log' for name in JSON_REJECTIONS),
    *(f'json-packaging/macro-docs/{name}{suffix}.log'
      for name in ('JsonCodec', 'JsonUsing', 'JsonSubtype', 'Json') for suffix in ('-build', '')),
    *(f'json-packaging/standalone-{name}{suffix}'
      for name in JSON_STANDALONE for suffix in ('-build.log', '.log', '.dynamic')),
    *(f'json-packaging/installed-{name}.symbols' for name in JSON_CONSUMERS),
    'json-packaging/installed-c.log', 'json-packaging/relocated.sha256', 'json-packaging/toolchain.log',
    *(f'json-packaging/{name}' for name in ('native-build.log', 'installed-smoke.log',
      'installed-smoke-build.log', 'installed-smoke.dynamic', 'installed-macro.log',
      'installed-macro-build.log', 'installed-macro.dynamic', 'installed-deriving.log',
      'installed-deriving-build.log', 'installed-deriving.dynamic')),
)
# Build evidence every Daily run must retain.  It is part of events.sha256 so
# the receipt covers deletion of a build or test log, not only the scenario logs
# that scenarios.tsv happens to name.
DAILY_FIXED_LOGS = ('source-check.log', 'core-tests.log', 'build.log', 'network-qualification-positive.log',
                    'resolver-qualification-positive.log')
PRODUCTION_EXAMPLE_LOGS = frozenset(
    f'{example.replace("_", "-")}{suffix}'
    for example in EXAMPLES for suffix in ('-build.log', '.log')
)
PRODUCTION_COMBINED_LOGS = frozenset(
    f'combined-{example}{suffix}'
    for example in COMBINED_EXAMPLES for suffix in ('-build.log', '.log')
)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def require_relative(name, label):
    """Normalize one relative evidence name, rejecting escapes and symlink bait."""
    text = str(name)
    path = Path(text)
    if not text or text.endswith('/') or path.is_absolute() or '..' in path.parts:
        raise ValueError(f'{label}: invalid path: {text[:80]}')
    if path.as_posix() != text:
        raise ValueError(f'{label}: path is not normalized: {text[:80]}')
    return path


def verify_manifest(root, manifest, label=None):
    """Return {relative name: digest} after checking every listed file."""
    label = label or Path(manifest).name
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f'{label}: evidence root is missing')
    root = root.resolve(strict=True)
    manifest = Path(manifest)
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError(f'{label}: manifest is missing or a symlink')
    entries = {}
    for line in manifest.read_text().splitlines():
        digest, separator, name = line.partition('  ')
        if not separator or not HEX.match(digest):
            raise ValueError(f'{label}: malformed line: {line[:80]}')
        path = require_relative(name, label)
        key = path.as_posix()
        if key in entries:
            raise ValueError(f'{label}: duplicate path: {key}')
        target = root / path
        if target.is_symlink() or not target.is_file():
            raise ValueError(f'{label}: missing file: {key}')
        if os.path.commonpath([str(root), str(target.resolve())]) != str(root):
            raise ValueError(f'{label}: path escapes its root: {key}')
        if sha256_file(target) != digest:
            raise ValueError(f'{label}: content changed: {key}')
        entries[key] = digest
    if not entries:
        raise ValueError(f'{label}: empty inventory')
    return entries


def require_equal(first, second, label):
    if first == second:
        return
    names = sorted(set(first) | set(second))
    different = [name for name in names if first.get(name) != second.get(name)]
    shown = ', '.join(different[:8])
    if len(different) > 8:
        shown += f', ... ({len(different)} total)'
    raise ValueError(f'{label}: {shown}')


def trimpath_rewrite(text, option, *, combine=False):
    """Return the manifest bytes after the one allowed trimpath rewrite.

    An empty `compile-option` key is filled; if the key is absent (ignoring
    `override-compile-option`), it is inserted under `[package]`; when
    `-O2` is present or `combine` is true, append `option` to the existing flags.
    Any other difference stays unchanged and is rejected by the caller.
    """
    rewritten, count = EMPTY_COMPILE_OPTION.subn(
        lambda m: f'{m.group(1)}"{option}"{m.group(2)}', text, count=1)
    if count:
        return rewritten, True
    if not re.search(r'^\s*compile-option\s*=', text, re.M):
        return text.replace('[package]', '[package]\n  compile-option = "' + option + '"', 1), True
    if combine or re.search(r'^\s*compile-option\s*=\s*"-O2"\s*$', text, re.M):
        rewritten, count = COMPILE_OPTION.subn(
            lambda m: f'{m.group(1)} {option}{m.group(2)}', text, count=1)
        return rewritten, bool(count)
    return text, False


def trimpath_record(count, option):
    # Bind the original option without publishing the build machine's path.
    return f'patched {count} manifests; option-sha256={hashlib.sha256(os.fsencode(option)).hexdigest()}'


def apply_trimpath(root):
    """Rewrite every cjpm.toml under `root` exactly as the packaging gate does."""
    option = '--trimpath=' + os.path.abspath(root)
    patched = 0
    for toml in sorted(Path(root).rglob(CONFIG_NAME)):
        if 'target' in toml.relative_to(root).parts:
            continue
        text = toml.read_text()
        rewritten, changed = trimpath_rewrite(text, option,
                                              combine=toml.relative_to(root).parent.as_posix() in JSON_MODULES)
        if changed:
            toml.write_text(rewritten)
            patched += 1
    print(trimpath_record(patched, option))
    return patched


def trimpath_option(run):
    """Recover the private build option from the compiled tree, even after relocation."""
    run = Path(run)
    log = run / TRIMPATH_LOG
    if log.is_symlink() or not log.is_file():
        raise ValueError(f'{TRIMPATH_LOG}: missing')
    match = re.fullmatch(r'patched (\d+) manifests; option-sha256=([a-f0-9]{64})\n', log.read_text())
    if not match:
        raise ValueError(f'{TRIMPATH_LOG}: invalid rewrite record')
    manifest = run / 'source/src/core' / CONFIG_NAME
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError('missing compiled core manifest')
    option = re.search(r'^\s*compile-option\s*=\s*"(?:-O2\s+)?(--trimpath=[^"\n]+)"\s*$', manifest.read_text(), re.M)
    if not option:
        raise ValueError(f'{TRIMPATH_LOG}: compiled core manifest lacks trimpath')
    value = option.group(1)
    prefix = Path(value[len('--trimpath='):])
    count = int(match.group(1))
    if not prefix.is_absolute() or prefix.name != 'source' or trimpath_record(count, value) + '\n' != match.group():
        raise ValueError(f'{TRIMPATH_LOG}: rewrite does not match built source snapshot')
    return count, value


def verify_compiled_tree(run, inputs):
    """Bind the retained input manifest to the tree that was built.

    Only `cjpm.toml` may differ, and only by the exact recorded rewrite; the
    number of rewritten manifests must equal the `trimpath.log` count.
    """
    run = Path(run)
    source = run / 'source'
    if source.is_symlink() or not source.is_dir():
        raise ValueError('compiled tree is missing')
    patched, option = trimpath_option(run)
    rewritten = 0
    for name in inputs:
        original_path = run / 'inputs' / name
        compiled_path = source / name
        if compiled_path.is_symlink() or not compiled_path.is_file():
            raise ValueError(f'compiled tree is missing an input: {name}')
        original = original_path.read_bytes()
        compiled = compiled_path.read_bytes()
        if name.endswith(CONFIG_NAME):
            expected, changed = trimpath_rewrite(original.decode(), option,
                                                 combine=Path(name).parent.as_posix() in JSON_MODULES)
            rewritten += changed
            if compiled != expected.encode():
                raise ValueError(f'compiled manifest differs from the snapshot: {name}')
        elif compiled != original:
            raise ValueError(f'compiled tree differs from the snapshot: {name}')
    if rewritten != patched:
        raise ValueError(f'{TRIMPATH_LOG}: rewrite count does not match the snapshot')
    return rewritten


def _walk_files(root, top, missing_ok=False):
    base = Path(root) / top
    if base.is_symlink():
        yield base
        return
    if not base.is_dir():
        if missing_ok:
            return
        raise ValueError(f'missing input tree: {top}')
    for path in sorted(base.rglob('*')):
        if path.is_symlink() or path.is_file():
            if 'target' not in path.relative_to(base).parts:
                yield path


def verify_no_extra_inputs(root, entries, roots=PRODUCTION_ROOTS):
    """Reject compilable files under copied package roots that were not declared.

    `entries` is the verified `sources.sha256` map, so a file the gate compiled
    but its snapshot omitted is reported instead of silently trusted.
    """
    root = Path(root)
    extra = []
    checked = 0
    for top in roots:
        for path in _walk_files(root, top):
            name = path.relative_to(root).as_posix()
            if path.is_symlink():
                extra.append(f'{name} (symlink)')
                continue
            if path.suffix not in COMPILED_SUFFIXES:
                continue
            checked += 1
            if name not in entries:
                extra.append(name)
    if extra:
        shown = ', '.join(extra[:8])
        if len(extra) > 8:
            shown += f', ... ({len(extra)} total)'
        raise ValueError('undeclared input under a copied package root: ' + shown)
    return checked


def combined_sources(inputs):
    """Declared combined provider input: pure `src/core/src` without `testing`."""
    selected = {}
    source = Path(inputs) / 'src' / 'core' / 'src'
    if not source.is_dir():
        raise ValueError('src/core/src: missing combined source selection')
    for path in sorted(source.rglob('*.cj')):
        if path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(source)
        if rel.parts and rel.parts[0] == 'testing':
            continue
        selected[rel.as_posix()] = path
    if not selected:
        raise ValueError('src/core/src: empty combined source selection')
    return selected


def verify_combined_build(run):
    """The combined provider tree is exactly the declared pure source tree."""
    run = Path(run)
    inputs = run / 'inputs'
    build = run / 'source' / 'combined-build'
    if build.is_symlink() or not build.is_dir():
        raise ValueError('combined-build: missing compiled tree')
    selected = combined_sources(inputs)
    tree = build / 'src' / 'core' / 'src'
    if tree.is_symlink() or not tree.is_dir():
        raise ValueError('combined-build/src/core/src: missing compiled sources')
    actual = {}
    for path in sorted(tree.rglob('*')):
        if path.is_symlink():
            raise ValueError('combined-build: symlink in compiled tree')
        if path.is_file():
            actual[path.relative_to(tree).as_posix()] = path
    require_equal({name: sha256_file(path) for name, path in selected.items()},
                  {name: sha256_file(path) for name, path in actual.items()},
                  'combined-build source tree')
    if any(name.split('/', 1)[0] == 'testing' for name in actual):
        raise ValueError('combined-build includes the testing package')
    allowed = {'src/core/' + CONFIG_NAME, 'src/core/' + LOCK}
    allowed.update('src/core/src/' + name for name in selected)
    extras = []
    for path in sorted(build.rglob('*')):
        if path.is_symlink():
            raise ValueError('combined-build: symlink in compiled tree')
        if path.is_file():
            name = path.relative_to(build).as_posix()
            if name not in allowed:
                extras.append(name)
    if extras:
        raise ValueError('combined-build has undeclared files: ' + ', '.join(extras[:8]))
    _, option = trimpath_option(run)
    original = (inputs / 'src' / 'core' / CONFIG_NAME).read_text()
    rewritten, _ = trimpath_rewrite(original, option)
    expected = rewritten + '\n[profile.build.combined]\n  oros = "dynamic"\n'
    manifest = build / 'src' / 'core' / CONFIG_NAME
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError('combined-build: missing generated manifest')
    if manifest.read_text() != expected:
        raise ValueError('combined-build: manifest is not the declared transformation')
    lock = build / 'src' / 'core' / LOCK
    if lock.is_symlink() or not lock.is_file():
        raise ValueError('combined-build: missing generated lock')
    return len(selected)


def combined_manifest(example, option=None):
    compile_option = f'-O2 {option}' if option is not None else '-O2'
    return (
        '[package]\n'
        f'  name = "oros_{example}_example"\n'
        '  version = "0.1.0"\n'
        '  cjc-version = "1.3.0"\n'
        '  output-type = "executable"\n'
        f'  compile-option = "{compile_option}"\n'
        '\n'
        '[target.x86_64-unknown-linux-gnu.bin-dependencies]\n'
        '  path-option = ["../oros"]\n'
    )


def selected_example_sources(run, example):
    """Direct `src/*.cj` files the delivery step copies for one example."""
    src = Path(run) / 'inputs' / 'examples' / example / 'src'
    if src.is_symlink() or not src.is_dir():
        raise ValueError(f'examples/{example}/src: missing declared input')
    selected = {}
    for path in sorted(src.iterdir()):
        if path.is_symlink():
            raise ValueError(f'examples/{example}/src: symlink input: {path.name}')
        if path.is_file() and path.suffix == '.cj':
            selected[path.name] = path
    if not selected:
        raise ValueError(f'examples/{example}/src: empty declared input')
    return selected


def verify_combined_delivery(run):
    """Generated delivery trees contain only the declared examples and files."""
    run = Path(run)
    delivery = run / 'source' / 'combined-delivery'
    inputs = run / 'inputs'
    json_enabled = (inputs / JSON_GATE).is_file()
    examples = COMBINED_EXAMPLES if json_enabled else tuple(e for e in COMBINED_EXAMPLES if e != 'json_stream')
    extra_licenses = JSON_LICENSES[:2] if json_enabled else ()
    if delivery.is_symlink() or not delivery.is_dir():
        raise ValueError('combined-delivery: missing delivery tree')
    _, option = trimpath_option(run)
    for name in ('LICENSE', 'THIRD_PARTY_NOTICES.md', 'third_party/rfc7541/LICENSE', *extra_licenses):
        delivered = delivery / name
        retained = inputs / name
        if delivered.is_symlink() or not delivered.is_file():
            raise ValueError(f'combined-delivery: missing {name}')
        if retained.is_symlink() or not retained.is_file():
            raise ValueError(f'combined-delivery: {name} is not a retained input')
        if delivered.read_bytes() != retained.read_bytes():
            raise ValueError(f'combined-delivery: {name} differs from its input')
    corresponding = delivery / 'mpl-source'
    if corresponding.is_symlink() or not corresponding.is_dir():
        raise ValueError('combined-delivery: missing MPL corresponding source')
    actual = {}
    for path in corresponding.rglob('*'):
        name = path.relative_to(corresponding).as_posix()
        if path.is_symlink():
            raise ValueError(f'combined-delivery: symlink in MPL source: {name}')
        if path.is_file():
            actual[name] = sha256_file(path)
        elif not path.is_dir() or not any(member.startswith(name + '/') for member in PSL_SOURCE):
            raise ValueError(f'combined-delivery: undeclared MPL source entry: {name}')
    require_equal({name: sha256_file(inputs / name) for name in PSL_SOURCE}, actual, 'combined MPL source')
    provider = delivery / 'oros'
    target = run / 'combined-target' / 'release' / 'oros'
    if provider.is_symlink() or not provider.is_dir():
        raise ValueError('combined-delivery/oros: missing provider directory')
    if target.is_symlink() or not target.is_dir():
        raise ValueError('combined-target/release/oros: missing build output')
    expected = {'liboros.so'}
    expected.update(path.name for path in target.iterdir()
                    if path.is_file() and path.suffix == '.cjo')
    if 'oros.testing.cjo' in expected:
        raise ValueError('combined provider includes the testing package')
    actual = {path.name for path in provider.iterdir() if path.is_file()}
    require_equal({name: None for name in expected}, {name: None for name in actual},
                  'combined-delivery provider files')
    for name in expected:
        delivered = provider / name
        built = target / name
        if delivered.is_symlink() or built.is_symlink():
            raise ValueError(f'combined-delivery/oros: symlink: {name}')
        if delivered.read_bytes() != built.read_bytes():
            raise ValueError(f'combined-delivery/oros: not the built file: {name}')
    allowed = {'oros', 'mpl-source', 'third_party', 'LICENSE', 'THIRD_PARTY_NOTICES.md', *examples}
    license_tree = delivery / 'third_party'
    license_entries = {'rfc7541', 'rfc7541/LICENSE'}
    if json_enabled:
        license_entries.update(('yjson', 'yjson/LICENSE', 'yjson/THIRD_PARTY_NOTICES.md'))
    if license_tree.is_symlink() or any(p.is_symlink() or p.relative_to(license_tree).as_posix()
                                      not in license_entries for p in license_tree.rglob('*')):
        raise ValueError('undeclared third-party entry in combined delivery')
    extras = sorted(path.name for path in delivery.iterdir() if path.name not in allowed)
    if extras:
        raise ValueError('combined-delivery has undeclared entries: ' + ', '.join(extras[:8]))
    for example in examples:
        consumer = delivery / example
        if consumer.is_symlink() or not consumer.is_dir():
            raise ValueError(f'combined-delivery/{example}: missing declared example')
        selected = selected_example_sources(run, example)
        src = consumer / 'src'
        if src.is_symlink() or not src.is_dir():
            raise ValueError(f'combined-delivery/{example}/src: missing input copy')
        copied = {}
        for path in sorted(src.rglob('*')):
            if path.is_symlink():
                raise ValueError(f'combined-delivery/{example}/src: symlink')
            if path.is_file():
                copied[path.relative_to(src).as_posix()] = path
        require_equal({name: sha256_file(path) for name, path in selected.items()},
                      {name: sha256_file(path) for name, path in copied.items()},
                      f'combined-delivery/{example} inputs')
        manifest = consumer / CONFIG_NAME
        if manifest.is_symlink() or not manifest.is_file():
            raise ValueError(f'combined-delivery/{example}: missing generated manifest')
        if manifest.read_text() != combined_manifest(example):
            raise ValueError(f'combined-delivery/{example}: manifest is not the portable template')
        compiled = run / 'combined-compile-manifests' / f'{example}.toml'
        if compiled.is_symlink() or not compiled.is_file() or compiled.read_text() != combined_manifest(example, option):
            raise ValueError(f'combined-delivery/{example}: missing or altered compiled manifest')
        lock = consumer / LOCK
        if lock.is_symlink() or not lock.is_file():
            raise ValueError(f'combined-delivery/{example}: missing generated lock')
        allowed_files = {'src/' + name for name in selected} | {CONFIG_NAME, LOCK}
        extras = []
        for path in sorted(consumer.rglob('*')):
            if path.is_symlink():
                raise ValueError(f'combined-delivery/{example}: symlink')
            if path.is_file():
                name = path.relative_to(consumer).as_posix()
                if name not in allowed_files:
                    extras.append(name)
        if extras:
            raise ValueError(f'combined-delivery/{example} has undeclared files: '
                             + ', '.join(extras[:8]))
    return len(examples)


def parse_overlay(text):
    source, separator, target = str(text).partition(':')
    if not separator or not source or not target or ':' in target:
        raise ValueError(f'overlay must be SOURCE:TARGET: {str(text)[:80]}')
    return require_relative(source, 'overlay source').as_posix(), \
        require_relative(target, 'overlay target').as_posix()


def declared_overlays(extra=(), defaults=True):
    """Map qualification target -> retained source for each substitution."""
    pairs = list(DAILY_OVERLAYS) if defaults else []
    pairs.extend(parse_overlay(item) for item in extra)
    targets = {}
    for source, target in pairs:
        if target in targets:
            raise ValueError(f'duplicate overlay target: {target}')
        if not any(target.startswith(root + '/') for root in QUALIFICATION_ROOTS):
            raise ValueError(f'overlay target is outside the qualification roots: {target}')
        if target.endswith('/' + LOCK) or target == LOCK:
            raise ValueError(f'overlay target cannot be a generated lock: {target}')
        targets[target] = source
    return targets


def verify_overlay(run, extra=(), defaults=True, entries=None):
    """Qualification is exactly the snapshot plus the declared substitutions.

    `run` is a Daily evidence directory holding `source/` and `qualification/`.
    A declared substitution must be a retained input (and, when `entries` is
    given, must be named by `sources.sha256`); every other file must match its
    original byte for byte, and no unlisted file may exist.
    """
    run = Path(run)
    source = run / 'source'
    qualification = run / 'qualification'
    if qualification.is_symlink() or not qualification.is_dir():
        raise ValueError('qualification: missing overlay tree')
    # Check every intermediate directory, not just the shared src/ and tests/ prefixes.
    children = {}
    for root in QUALIFICATION_ROOTS:
        parent = qualification
        for part in Path(root).parts:
            children.setdefault(parent, set()).add(part)
            parent /= part
    for parent, expected in children.items():
        if parent.is_symlink() or not parent.is_dir() or {p.name for p in parent.iterdir()} != expected:
            raise ValueError(f'qualification top-level entries: {parent.relative_to(qualification)}')
    generated_locks = {f'{top_name}/{LOCK}' for top_name in QUALIFICATION_ROOTS}
    overlays = declared_overlays(extra, defaults=defaults)
    replacements = {}
    for target, retained in overlays.items():
        path = source / retained
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'overlay source is not a retained input: {retained}')
        if entries is not None and retained not in entries:
            raise ValueError(f'overlay source is not bound by sources.sha256: {retained}')
        replacements[target] = path
    compared = 0
    for top_name in QUALIFICATION_ROOTS:
        for path in _walk_files(qualification, top_name, missing_ok=True):
            rel = path.relative_to(qualification).as_posix()
            if path.is_symlink():
                raise ValueError(f'qualification: symlink: {rel}')
            if rel in generated_locks:
                continue
            if rel in replacements:
                if path.read_bytes() != replacements[rel].read_bytes():
                    raise ValueError(f'qualification: substitution differs from its source: {rel}')
            else:
                original = source / rel
                if original.is_symlink() or not original.is_file():
                    raise ValueError(f'qualification: undeclared file: {rel}')
                if path.read_bytes() != original.read_bytes():
                    raise ValueError(f'qualification: undeclared change: {rel}')
            compared += 1
    for top_name in QUALIFICATION_ROOTS:
        for path in _walk_files(source, top_name, missing_ok=True):
            rel = path.relative_to(source).as_posix()
            if rel in generated_locks:
                continue
            copied = qualification / rel
            if copied.is_symlink() or not copied.is_file():
                raise ValueError(f'qualification: missing copied input: {rel}')
    for target, replacement in replacements.items():
        compiled = qualification / target
        if compiled.is_symlink() or not compiled.is_file():
            raise ValueError(f'qualification: missing declared overlay target: {target}')
        original = source / target
        if original.is_file() and not original.is_symlink() and \
                original.read_bytes() == replacement.read_bytes():
            raise ValueError(f'qualification: declared substitution did not replace: {target}')
    return compared


def _validate_log_names(names, label):
    checked = []
    seen = set()
    for name in names:
        key = require_relative(name, label).as_posix()
        if key in seen:
            raise ValueError(f'{label}: duplicate required log: {key}')
        seen.add(key)
        checked.append(key)
    return checked


def required_logs(kind, run=None, extra=()):
    """Names the gate must retain, including the complete declared Daily scenario plan."""
    if kind == 'production':
        names = list(PRODUCTION_FIXED_LOGS)
        names.extend(sorted(PRODUCTION_EXAMPLE_LOGS))
        names.extend(sorted(PRODUCTION_COMBINED_LOGS))
        if run is None or (Path(run) / 'inputs' / JSON_GATE).is_file():
            names.extend(PRODUCTION_JSON_LOGS)
        else:
            names = [name for name in names if not name.startswith('combined-json_stream')]
        names.extend(extra)
        return tuple(_validate_log_names(names, 'production logs'))
    if kind == 'daily':
        if run is None:
            raise ValueError('daily logs require a run and its source-bound scenario plan')
        names = list(DAILY_FIXED_LOGS)
        # A fixed log can also witness a matrix scenario (core-lifecycle-tests).
        # Bind that file once without making its presence depend on the scenario.
        names.extend(name for name in scenario_logs(run) if name not in DAILY_FIXED_LOGS)
        names.extend(extra)
        return tuple(_validate_log_names(names, 'daily logs'))
    raise ValueError(f'unknown log kind: {kind}')


def scenario_plan(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'{DAILY_SCENARIO_PLAN}: missing')
    result = {}
    with path.open(newline='') as handle:
        rows = csv.reader(handle, delimiter='\t')
        if next(rows, None) != ['mode', 'scenario', 'log']:
            raise ValueError(f'{DAILY_SCENARIO_PLAN}: invalid header')
        for row in rows:
            if len(row) != 3:
                raise ValueError(f'{DAILY_SCENARIO_PLAN}: invalid row')
            mode, name, log = row
            if mode not in ('consumer', 'gate') or not re.fullmatch(r'[a-z][a-z0-9-]*', name):
                raise ValueError(f'{DAILY_SCENARIO_PLAN}: invalid mode or scenario: {name}')
            if name in result:
                raise ValueError(f'{DAILY_SCENARIO_PLAN}: duplicate scenario: {name}')
            if mode == 'consumer' and log != f'{name}.log':
                raise ValueError(f'{DAILY_SCENARIO_PLAN}: wrong consumer log: {name}')
            result[name] = (mode, require_relative(log, DAILY_SCENARIO_PLAN).as_posix())
    if not any(mode == 'consumer' for mode, _ in result.values()):
        raise ValueError(f'{DAILY_SCENARIO_PLAN}: no consumer scenarios')
    return result


def scenario_logs(run):
    run = Path(run)
    plan = scenario_plan(run / 'source' / DAILY_SCENARIO_PLAN)
    expected = {name: log for name, (_, log) in plan.items()}
    path = run / 'scenarios.tsv'
    if path.is_symlink() or not path.is_file():
        raise ValueError('scenarios.tsv: missing')
    actual = {}
    with path.open(newline='') as handle:
        rows = csv.reader(handle, delimiter='\t')
        if next(rows, None) != ['scenario', 'status', 'log']:
            raise ValueError('scenarios.tsv: invalid header')
        for row in rows:
            if len(row) != 3:
                raise ValueError('scenarios.tsv: invalid row')
            name, _, log = row
            if name in actual:
                raise ValueError(f'scenarios.tsv: duplicate scenario: {name}')
            actual[name] = log
    require_equal(expected, actual, 'scenario log inventory')
    return tuple(dict.fromkeys(expected.values()))


def verify_logs(run, names, manifest=None):
    """Every required log exists, is non-empty, and matches the manifest."""
    run = Path(run)
    names = _validate_log_names(names, 'required logs')
    missing = []
    empty = []
    for name in names:
        path = run / name
        if path.is_symlink() or not path.is_file():
            missing.append(name)
        elif path.stat().st_size == 0:
            empty.append(name)
    if missing:
        raise ValueError('required log missing: ' + ', '.join(missing[:8]))
    if empty:
        raise ValueError('required log is empty: ' + ', '.join(empty[:8]))
    if manifest is not None:
        bound = verify_manifest(run, manifest, Path(manifest).name)
        if set(bound) != set(names):
            detail = sorted(set(bound) ^ set(names))
            raise ValueError(f'{Path(manifest).name}: does not name the required logs: '
                             + ', '.join(detail[:8]))
        require_equal({name: bound[name] for name in names},
                      {name: sha256_file(run / name) for name in names},
                      f'{Path(manifest).name} log digests')
    return len(names)


def _log_manifest_path(run, log_manifest, required):
    if log_manifest is None:
        return default_log_manifest(run, required)
    path = Path(log_manifest)
    return path if path.is_absolute() else Path(run) / path


def default_log_manifest(run, required=False):
    path = Path(run) / LOG_MANIFEST
    if path.exists() or path.is_symlink():
        return path
    if required:
        raise ValueError(f'{LOG_MANIFEST}: required log binding is missing')
    return None


def write_log_manifest(run, kind, extra=(), output=LOG_MANIFEST):
    """Write the digest manifest the gate receipt will cover."""
    run = Path(run)
    names = sorted(required_logs(kind, run, extra))
    verify_logs(run, names)
    destination = run / require_relative(output, 'log manifest').as_posix()
    lines = ''.join(f'{sha256_file(run / name)}  {name}\n' for name in names)
    handle, temporary = tempfile.mkstemp(prefix=destination.name + '.', dir=run)
    try:
        with os.fdopen(handle, 'w') as stream:
            stream.write(lines)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, destination)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise
    return destination, len(names)


def _tree(root, top):
    entries = {}
    for path in _walk_files(root, top):
        rel = path.relative_to(root).as_posix()
        if path.is_symlink():
            raise ValueError(f'input tree has a symlink: {rel}')
        if path.suffix in SOURCE_SUFFIXES or path.name == CONFIG_NAME:
            entries[rel] = sha256_file(path)
    return entries


def _required_digest(root, name):
    path = Path(root) / name
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'missing input: {name}')
    return sha256_file(path)


def frozen_inventories(root):
    """Authoritative required inputs for both gates, frozen from the checkout.

    `common` is what both scripts snapshot whole; `daily` and `packaging` hold
    the additional files each gate requires.  The runner passes this mapping to
    the anchor; the verifier refuses a run whose manifest omits any entry.
    """
    root = Path(root).resolve(strict=True)
    common = {}
    for top in ('src/core', 'src/platforms/linux', 'examples/pipe'):
        common.update(_tree(root, top))
    common['src/platforms/linux/src/cfg.toml'] = _required_digest(root, 'src/platforms/linux/src/cfg.toml')
    daily = {name: _required_digest(root, name) for name in DAILY_EXTRAS}
    daily.update(_tree(root, 'tests/consumer'))
    packaging = {name: _required_digest(root, name) for name in PACKAGING_EXTRAS}
    packaging.update(_tree(root, 'examples'))
    for top in (*JSON_PACKAGE_ROOTS, 'tests/consumer/json_native'):
        packaging.update(_tree(root, top))
    if not common or not daily or not packaging:
        raise ValueError('frozen inventories must not be empty')
    return {'common': common, 'daily': daily, 'packaging': packaging}


def declared_snapshot(root=Path(__file__).resolve().parent.parent):
    """Names each gate must snapshot, derived from the frozen inventories.

    Both scripts can build their file list from this instead of hand-maintaining
    a literal list; a declared input that the checkout lacks raises rather than
    shrinking the snapshot.
    """
    root = Path(root).resolve(strict=True)
    inventories = frozen_inventories(root)
    daily = set(inventories['common'])
    daily.update(inventories['daily'])
    daily.add('src/platforms/linux/src/cfg.toml')
    packaging = set(inventories['common'])
    packaging.update(inventories['packaging'])
    packaging.add('src/platforms/linux/src/cfg.toml')
    for group in (daily, packaging):
        missing = sorted(name for name in group if not (root / name).is_file())
        if missing:
            raise ValueError('declared input missing from the checkout: '
                             + ', '.join(missing[:8]))
    return {'daily': sorted(daily), 'packaging': sorted(packaging)}


def verify_specification(run, entries):
    archive = run / 'oros-specification.tar'
    if archive.is_symlink() or not archive.is_file():
        raise ValueError('specification archive: missing')
    block_size = tarfile.BLOCKSIZE
    zero = bytes(block_size)
    try:
        with archive.open('rb') as stream:
            for name in SPECIFICATION_MEMBERS:
                header = stream.read(block_size)
                member = tarfile.TarInfo.frombuf(header, 'utf-8', 'strict')
                if member.name != name:
                    raise ValueError('specification archive: wrong member inventory or order')
                # TarInfo alone hides extension records and unused bytes in text fields.
                if (header[257:265] != tarfile.POSIX_MAGIC or member.type != tarfile.REGTYPE
                        or header[:100] != name.encode().ljust(100, b'\0')
                        or any(header[157:257]) or any(header[265:329]) or any(header[345:])
                        or member.mode != 0o644 or member.mtime != 0 or member.size < 0
                        or member.uid != 0 or member.gid != 0
                        or member.devmajor != 0 or member.devminor != 0):
                    raise ValueError(f'specification archive: wrong member metadata: {name}')
                digest = hashlib.sha256()
                remaining = member.size
                while remaining:
                    block = stream.read(min(remaining, 1024 * 1024))
                    if not block:
                        raise ValueError(f'specification archive: truncated payload: {name}')
                    digest.update(block)
                    remaining -= len(block)
                if digest.hexdigest() != entries.get(name):
                    raise ValueError(f'specification archive: payload differs from input: {name}')
                padding = (-member.size) % block_size
                if stream.read(padding) != zero[:padding]:
                    raise ValueError(f'specification archive: invalid member padding: {name}')
            if stream.read(block_size) != zero or stream.read(block_size) != zero:
                raise ValueError('specification archive: missing two-block end marker')
            for block in iter(lambda: stream.read(64 * 1024), b''):
                if len(block) % block_size or block.count(0) != len(block):
                    raise ValueError('specification archive: invalid post-archive padding')
    except tarfile.TarError as error:
        raise ValueError('specification archive: invalid tar') from error


def json_delivery_members():
    files = {'LICENSE', *JSON_LICENSES, *(f'include/{Path(name).name}' for name in JSON_HEADERS)}
    for module in JSON_MODULES:
        name = 'oros_' + Path(module).name
        files.add(f'lib/{name}/{name}.cjo')
        if module == 'src/json/json_macros':
            files.add(f'lib/{name}/lib-macro_{name}.so')
        else:
            suffix = 'so' if module in ('src/json/json_native', 'src/json/json_yyjson',
                                        'src/json/json_schema_formats') else 'a'
            files.add(f'lib/{name}/lib{name}.{suffix}')
    for native in ('primitives', 'custom', 'yyjson', 'schema_formats'):
        files.add(f'lib/native/libol_json_{native}.a')
    return sorted(files)


def verify_json_delivery(run, inputs):
    root = run / 'source' / 'json-delivery'
    if root.is_symlink() or not root.is_dir():
        raise ValueError('json-delivery: missing install')
    expected = set(json_delivery_members())
    actual = set()
    for path in root.rglob('*'):
        if path.is_symlink():
            raise ValueError('json-delivery: unexpected symlink')
        if path.is_file():
            actual.add(path.relative_to(root).as_posix())
    require_equal(dict.fromkeys(expected), dict.fromkeys(actual), 'json-delivery inventory')
    for name in ('LICENSE', *JSON_LICENSES):
        if sha256_file(root / name) != inputs.get(name):
            raise ValueError(f'json-delivery: changed license {name}')
    for name in JSON_HEADERS:
        if sha256_file(root / 'include' / Path(name).name) != inputs.get(name):
            raise ValueError(f'json-delivery: changed C header {name}')
    built = run / 'json-packaging'
    for relative in sorted(expected):
        if not relative.startswith('lib/'):
            continue
        name = Path(relative).name
        if name.startswith('libol_json_'):
            original = built / 'native' / name
        else:
            package = Path(relative).parent.name
            original = built / 'producer' / package / name
        if original.is_symlink() or not original.is_file() or sha256_file(original) != sha256_file(root / relative):
            raise ValueError(f'json-delivery: {relative} does not match the producer output')
    artifacts = verify_manifest(run, run / 'artifacts.sha256')
    if not all(f'source/json-delivery/{name}' in artifacts for name in expected):
        raise ValueError('json-delivery: an installed artifact is not bound to the release')
    relocated = verify_manifest(built / 'relocated', built / 'relocated.sha256')
    checkout = {'installed-c', *(f'{name}/target/release/bin/main' for name in JSON_CONSUMERS),
                *(f'standalone-{name}/consumer/target/release/bin/main' for name in JSON_STANDALONE)}
    if not checkout <= relocated.keys():
        raise ValueError('json-delivery: a relocated executable is not bound to the receipt')
    for name in sorted(expected):
        relative = f'choices/{name.removeprefix("lib/")}' if name.startswith('lib/') else name
        if name.startswith(('lib/', 'include/')) and relocated.get(relative) != sha256_file(root / name):
            raise ValueError(f'json-delivery: relocated install differs for {name}')
    return len(expected)


def release_modules():
    return ('src/core', 'src/platforms/linux', *JSON_MODULES, *(f'examples/{name}' for name in STATIC_EXAMPLES))


def check_release_manifests(root):
    for module in release_modules():
        manifest = root / module / CONFIG_NAME
        package = tomllib.loads(manifest.read_text())['package']
        if package.get('compile-option') != '-O2':
            raise ValueError(f'{module}: release requires -O2')


def check_optimized_commands(log, required=()):
    """Require actual compiler invocations, rejecting missing and conflicting flags."""
    compiled = set()
    for line in log.read_text(errors='replace').splitlines():
        if not line.startswith('Compiling package `') or ' cjc ' not in line:
            continue
        name = line.split('`', 2)[1]
        args = shlex.split(line.split(' cjc ', 1)[1])
        if [arg for arg in args if arg.startswith('-O')] != ['-O2']:
            raise ValueError(f'{log.name}: expected only -O2 for {name}')
        compiled.add(name)
    missing = set(required) - compiled
    if not compiled or missing:
        raise ValueError(f'{log.name}: missing compiler commands {sorted(missing)}')


def check_release_commands(run):
    for example in STATIC_EXAMPLES:
        label = {'linux_file': 'linux', 'process': 'linux-process'}.get(example, example.replace('_', '-'))
        package = tomllib.loads((run / 'inputs/examples' / example / CONFIG_NAME).read_text())['package']
        required = {'oros', package['name']}
        if example not in EXAMPLES:
            required.add('oros_linux')
        check_optimized_commands(run / f'{label}-build.log', required)
    check_optimized_commands(run / 'combined-build.log', ('oros', 'oros.bytes'))
    for name in COMBINED_EXAMPLES:
        check_optimized_commands(run / f'combined-{name}-build.log', (f'oros_{name}_example',))
    check_optimized_commands(run / 'numeric-minimal-build.log', ('oros', 'oros_linux'))
    for module in JSON_MODULES:
        name = Path(module).name
        check_optimized_commands(run / 'json-packaging' / f'{name}.log', (f'oros_{name}',))
    for name, package in JSON_CONSUMERS.items():
        check_optimized_commands(run / 'json-packaging' / f'installed-{name}-build.log', (package,))
    for name in JSON_STANDALONE:
        check_optimized_commands(run / 'json-packaging' / f'standalone-{name}-build.log', (f'oros_installed_{name}',))


def verify_production(run, extra_logs=(), require_log_manifest=False,
                      log_manifest=None):
    """Verify one packaging run's retained inputs, generated trees and logs."""
    run = Path(run)
    inputs = verify_manifest(run / 'inputs', run / 'sources.sha256')
    verify_specification(run, inputs)
    licence = run / 'native/LICENSE'
    if licence.is_symlink() or not licence.is_file() or sha256_file(licence) != inputs.get('LICENSE'):
        raise ValueError('native/LICENSE differs from the retained license')
    verify_no_extra_inputs(run / 'inputs', inputs, PRODUCTION_ROOTS)
    verify_no_extra_inputs(run / 'source', inputs, PRODUCTION_ROOTS)
    rewritten = verify_compiled_tree(run, inputs)
    combined = verify_combined_build(run)
    delivery = verify_combined_delivery(run)
    json_delivery = verify_json_delivery(run, inputs) if JSON_GATE in inputs else 0
    manifest = _log_manifest_path(run, log_manifest, require_log_manifest)
    logs = verify_logs(run, required_logs('production', run, extra=extra_logs), manifest)
    check_release_manifests(run / 'inputs')
    check_release_commands(run)
    return {'inputs': len(inputs), 'rewritten': rewritten,
            'combined': combined, 'delivery': delivery, 'json_delivery': json_delivery, 'logs': logs}


def verify_daily(run, extra_overlays=(), defaults=True, extra_logs=(),
                 require_log_manifest=False, log_manifest=None):
    """Verify the Daily snapshot, its qualification overlay and retained logs."""
    run = Path(run)
    source = run / 'source'
    entries = verify_manifest(source, run / 'sources.sha256')
    if DAILY_SCENARIO_PLAN not in entries:
        raise ValueError('sources.sha256 does not bind the Daily scenario plan')
    verify_no_extra_inputs(source, entries, DAILY_ROOTS)
    files = verify_overlay(run, extra_overlays, defaults=defaults, entries=entries)
    manifest = _log_manifest_path(run, log_manifest, require_log_manifest)
    logs = verify_logs(run, required_logs('daily', run, extra_logs), manifest)
    return {'inputs': len(entries), 'overlays': len(declared_overlays(extra_overlays,
                                                                     defaults=defaults)),
            'qualification': files, 'logs': logs}

def replay_inputs(gate):
    """Non-shipping executables and static modules used by independent observers."""
    pure = ('oros.bytes', 'oros.time', 'oros.path', 'oros.concurrent', 'oros.io',
            'oros.fs', 'oros.testing')
    if gate == 'daily':
        members = {'target/release/bin/main', 'native/liboros_linux_native.a',
                   'process-child', 'qualification-overlays.tsv'}
        groups = [('target/release', (*pure, 'oros.net', 'oros.process', 'oros.env', 'oros.iter',
                                      'oros_linux', 'oros_linux.net', 'oros_linux.net.resolver'))]
    elif gate == 'packaging':
        members = set()
        groups = [(f'{name}-target/release', pure) for name in ('fs', 'sync')]
    else:
        raise ValueError('unknown replay gate')
    for base, packages in groups:
        for name in packages:
            directory = name.split('.')[0]
            for file in (f'lib{name}.a', f'{name}.cjo'):
                members.add(f'{base}/{directory}/{file}')
    return sorted(members)



def _summary(label, counts):
    detail = ' '.join(f'{key}={value}' for key, value in counts.items())
    return f'PASS release-inputs {label} {detail}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest='command', required=True)
    replay = commands.add_parser('replay-inputs', help='list qualification-only binaries required in the receipt')
    replay.add_argument('gate', choices=('daily', 'packaging'))

    production = commands.add_parser('production', help='verify one packaging run')
    production.add_argument('run', type=Path)
    production.add_argument('--required-log', action='append', default=[])
    production.add_argument('--log-manifest', type=Path)
    production.add_argument('--require-log-manifest', action='store_true')

    daily = commands.add_parser('daily', help='verify the Daily run')
    daily.add_argument('run', type=Path)
    daily.add_argument('--overlay', action='append', default=[],
                       help='additional SOURCE:TARGET substitution')
    daily.add_argument('--no-default-overlays', action='store_true')
    daily.add_argument('--required-log', action='append', default=[])
    daily.add_argument('--log-manifest', type=Path)
    daily.add_argument('--require-log-manifest', action='store_true')

    logs = commands.add_parser('logs', help='print the declared required log names')
    logs.add_argument('kind', choices=('production', 'daily'))
    logs.add_argument('run', nargs='?', type=Path)

    write = commands.add_parser('log-manifest',
                                help='write the digest manifest for declared logs')
    write.add_argument('kind', choices=('production', 'daily'))
    write.add_argument('run', type=Path)
    write.add_argument('--required-log', action='append', default=[])
    write.add_argument('--output', default=LOG_MANIFEST)

    inputs = commands.add_parser('inputs', help='print the frozen input names')
    inputs.add_argument('group', choices=('common', 'daily', 'packaging'))

    overlays = commands.add_parser('overlays', help='print SOURCE:TARGET substitutions')
    overlays.add_argument('--overlay', action='append', default=[],
                          help='additional SOURCE:TARGET substitution')
    overlays.add_argument('--no-defaults', action='store_true')

    snapshot = commands.add_parser('snapshot',
                                   help='print the inputs a gate must snapshot')
    snapshot.add_argument('gate', choices=('daily', 'packaging'))
    scenarios = commands.add_parser('consumer-scenarios', help='list declared Daily consumer scenarios')
    commands.add_parser('json-artifacts', help='list the installed optional JSON artifacts')
    commands.add_parser('json-headers', help='list the original files of the installed JSON C ABI headers')
    scenarios.add_argument('plan', type=Path)

    trimpath = commands.add_parser('trimpath', help='apply the allowed manifest rewrite')
    trimpath.add_argument('root', type=Path)


    args = parser.parse_args(argv)
    try:
        if args.command == 'replay-inputs':
            print(*replay_inputs(args.gate), sep='\n')
            return 0
        if args.command == 'json-artifacts':
            print(*(f'source/json-delivery/{name}' for name in json_delivery_members()), sep='\n')
            return 0
        if args.command == 'json-headers':
            print(*JSON_HEADERS, sep='\n')
            return 0
        if args.command == 'inputs':
            for name in sorted(frozen_inventories(Path(__file__).resolve().parent.parent)[args.group]):
                print(name)
            return 0
        if args.command == 'snapshot':
            for name in declared_snapshot()[args.gate]:
                print(name)
            return 0
        if args.command == 'consumer-scenarios':
            for name, (mode, _) in scenario_plan(args.plan).items():
                if mode == 'consumer':
                    print(name)
            return 0
        if args.command == 'overlays':
            pairs = [] if args.no_defaults else list(DAILY_OVERLAYS)
            pairs.extend(parse_overlay(item) for item in args.overlay)
            seen = set()
            for source, target in pairs:
                if target in seen:
                    raise ValueError(f'duplicate overlay target: {target}')
                seen.add(target)
                print(f'{source}:{target}')
            return 0
        if args.command == 'trimpath':
            check_release_manifests(args.root)
            apply_trimpath(args.root)
            return 0
        if args.command == 'logs':
            if args.kind == 'daily' and args.run is None:
                parser.error('daily logs require a run and its source-bound scenario plan')
            for name in required_logs(args.kind, args.run):
                print(name)
            return 0
        if args.command == 'log-manifest':
            destination, count = write_log_manifest(args.run, args.kind,
                                                    args.required_log, args.output)
            print(f'WROTE {destination.name} logs={count}')
            return 0
        if args.command == 'production':
            counts = verify_production(args.run, args.required_log,
                                       args.require_log_manifest, args.log_manifest)
            print(_summary('production', counts))
            return 0
        counts = verify_daily(args.run, args.overlay, not args.no_default_overlays,
                              args.required_log, args.require_log_manifest,
                              args.log_manifest)
        print(_summary('daily', counts))
        return 0
    except BrokenPipeError:
        return 0
    except (OSError, ValueError) as error:
        message = str(error)
        root = str(Path(__file__).resolve().parent.parent)
        if root in message:
            message = message.replace(root + os.sep, '').replace(root, '<checkout>')
        parser.exit(1, f'Cannot verify release inputs: {message}\n')


if __name__ == '__main__':
    sys.exit(main())
