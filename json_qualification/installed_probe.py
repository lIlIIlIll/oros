"""Build and run source-external probes using only relocated Oros artifacts."""
import os
from pathlib import Path
import re
import shutil
import subprocess


class InstalledProbe:
    def __init__(self, combined, install, work):
        self.work = work.resolve()
        self.work.mkdir(mode=0o700)
        self.core = self.work / 'oros'
        self.core.mkdir()
        self.install = install.resolve()
        interfaces = list(combined.glob('*.cjo'))
        if not interfaces:
            raise ValueError('combined Oros interfaces are missing')
        for path in (*interfaces, combined / 'liboros.so'):
            shutil.copyfile(path, self.core / path.name)
        self.choices = self.work / 'choices'
        self.choices.mkdir()

    def project(self, name, sources, modules=(), *, compile_option='-O2'):
        root = self.work / name
        if not re.fullmatch(r'[a-z][a-z0-9_]*', name):
            raise ValueError(f'invalid probe package {name}')
        paths = [self.core]
        for module in modules:
            target = self.choices / ('oros_json_' + module)
            if not target.exists():
                shutil.copytree(self.install / 'lib' / target.name, target)
            paths.append(target)
        (root / 'src').mkdir(parents=True)
        for file, text in sources.items():
            if Path(file).name != file or not file.endswith('.cj'):
                raise ValueError(f'invalid probe source {file}')
            (root / 'src' / file).write_text(text)
        relative = ', '.join(f'"{os.path.relpath(path, root)}"' for path in paths)
        body = (f'[package]\nname = "{name}"\nversion = "0.1.0"\ncjc-version = "1.3.0"\n'
                f'output-type = "executable"\ncompile-option = "{compile_option}"\n'
                '[target.x86_64-unknown-linux-gnu.bin-dependencies]\n'
                f'path-option = [{relative}]\n')
        if 'native_primitives' in modules:
            native = root / 'native'
            native.mkdir()
            shutil.copyfile(self.install / 'lib/native/libol_json_primitives.a', native / 'libol_json_primitives.a')
            body += '[ffi.c]\nol_json_primitives = { path = "native" }\n'
        (root / 'cjpm.toml').write_text(body)
        env = {**os.environ, 'LD_BIND_NOW': '1'}
        loader = [str(path) for path in paths]
        if env.get('LD_LIBRARY_PATH'):
            loader.append(env['LD_LIBRARY_PATH'])
        env['LD_LIBRARY_PATH'] = ':'.join(loader)
        return root, env


_OLD_JSON_NAMES = re.compile(
    r'\b(?:YJson(?:ArrayList|HashMap|NativeAccel)?|initializeYJson(?:Acceleration|NativePrimitives)V1|'
    r'__yJson\w+|yJsonGeneratedProtocolVersion)\b')
_JSON_LITERAL = re.compile(r'@Json(?=\s*\()')
_MEMORY_INPUT = re.compile(
    r'\bYJsonByteArrayInputStream\(((?:[^()"\n]|"(?:\\.|[^"\\])*"|\([^()]*\)|\n)*?)\)')


def migrate_json_code(text):
    """Adapt pinned upstream calls to the current Oros names and memory endpoints."""
    text = _OLD_JSON_NAMES.sub(lambda m: m[0].replace('YJson', 'Json').replace('yJson', 'json'), text)
    text = _MEMORY_INPUT.sub(r'BytesReader(ByteView(\1))', text)
    text = re.sub(r'\bYJsonMemoryOutputStream\b', 'MemoryStream', text)
    text = re.sub(r'\b(\w+)\.toUtf8String\(\)', r'String.fromUtf8(\1.toArray())', text)
    text = re.sub(r'\b(\w+)\.readRemainingBytes\(\)', r'readToEnd(maxBytes: Int64.Max, from: \1)', text)
    return _JSON_LITERAL.sub('@JsonLiteral', text.replace('toByteArray()', 'toArray()'))


def migrate(text, package=None):
    """Translate source spellings, retaining the pinned input and assertions."""
    imports_to_add = []
    if 'YJsonByteArrayInputStream' in text:
        imports_to_add += ['oros.bytes.ByteView', 'oros.io.BytesReader']
    if 'YJsonMemoryOutputStream' in text:
        imports_to_add += ['oros.io.MemoryStream']
    if _JSON_LITERAL.search(text):
        imports_to_add += ['oros_json_macros.Json as JsonLiteral']
    if '.readRemainingBytes()' in text:
        imports_to_add += ['oros.io.readToEnd']
    if package is not None:
        text, count = re.subn(r'^package [\w.]+', f'package {package}', text, count=1, flags=re.M)
        if count != 1:
            raise ValueError('expected one package declaration')
    text = re.sub(r'(?m)^(import\s+)yjson(?=\.|\s|_)', r'\1oros.json', text)
    text = text.replace('import oros.json_', 'import oros_json_')
    if imports_to_add:
        imports = ''.join(f'import {name}\n' for name in imports_to_add)
        text, count = re.subn(r'(?m)^(package [^\n]+\n)', lambda m: m[0] + imports, text, count=1)
        if count != 1:
            raise ValueError('missing package declaration for Oros imports')
    return migrate_json_code(text)


def invoke(project, label, command, *, deadline=20):
    root, env = project
    result = subprocess.run(command, cwd=root, env=env, capture_output=True, timeout=deadline, check=False)
    (root / f'{label}.stdout').write_bytes(result.stdout)
    (root / f'{label}.stderr').write_bytes(result.stderr)
    return result


def build(project):
    result = invoke(project, 'build', ('cjpm', 'build', '-j1'), deadline=75)
    if result.returncode:
        raise ValueError(f'{project[0].name}: build exit={result.returncode}; see build logs')
    return project[0] / 'target/release/bin/main'
