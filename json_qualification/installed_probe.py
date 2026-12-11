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


def migrate(text, package=None):
    """Rename upstream package imports without rewriting the runnable logic."""
    if package is not None:
        text, count = re.subn(r'^package [\w.]+', f'package {package}', text, count=1, flags=re.M)
        if count != 1:
            raise ValueError('expected one package declaration')
    return re.sub(r'(?m)^(import\s+)yjson(?=\.|\s|_)', r'\1oros.json', text).replace('import oros.json_', 'import oros_json_')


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
