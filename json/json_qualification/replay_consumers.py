"""Run the pinned, adapted external consumer assertions using installed binaries only."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tomllib


SELECTIONS = {
    'core': (),
    'macro': ('macros',),
    'algorithms': ('algorithms',),
    'schema_formats': ('algorithms', 'schema_formats'),
    'native': ('backends', 'native_primitives', 'native_accel', 'native'),
    'yyjson': ('backends', 'native_primitives', 'yyjson'),
}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('combined', type=Path)
    cli.add_argument('install', type=Path)
    cli.add_argument('new_work', type=Path)
    args = cli.parse_args()
    work = args.new_work.resolve()
    work.mkdir(mode=0o700)
    oros = work / 'oros'
    oros.mkdir()
    for file in ('liboros.so', *(p.name for p in args.combined.glob('*.cjo'))):
        shutil.copyfile(args.combined / file, oros / file)
    inputs = Path(__file__).resolve().parent / 'upstream_consumers'
    for case, selected in SELECTIONS.items():
        source = inputs / case / 'src/main.cj'
        target = work / case
        app = target / 'app'
        package = 'oros_release_' + case
        (app / 'src').mkdir(parents=True)
        raw = source.read_text()
        if f'package {package}\n' not in raw:
            raise ValueError(f'{case}: fixture package name changed')
        shutil.copyfile(source, app / 'src/main.cj')
        paths = ['"../../oros"']
        loader = [str(oros)]
        for module in selected:
            name = 'oros_json_' + module
            installed = target / name
            shutil.copytree(args.install / 'lib' / name, installed)
            paths.append(f'"../{name}"')
            loader.append(str(installed))
        manifest = (f'[package]\nname = "{package}"\nversion = "0.1.0"\n'
                    'cjc-version = "1.3.0"\noutput-type = "executable"\n'
                    '[target.x86_64-unknown-linux-gnu.bin-dependencies]\n'
                    f'path-option = [{", ".join(paths)}]\n')
        if 'native_primitives' in selected:
            archive = target / 'native'
            archive.mkdir()
            shutil.copyfile(args.install / 'lib/native/libol_json_primitives.a', archive / 'libol_json_primitives.a')
            manifest += '[ffi.c]\nol_json_primitives = { path = "../native" }\n'
        tomllib.loads(manifest)
        (app / 'cjpm.toml').write_text(manifest)
        env = {**os.environ, 'LD_BIND_NOW': '1'}
        env['LD_LIBRARY_PATH'] = ':'.join(loader + [env[key] for key in ['LD_LIBRARY_PATH'] if env.get(key)])
        with (target / 'build.log').open('wb') as log:
            subprocess.run(['cjpm', 'build', '-j1'], cwd=app, env=env,
                           stdout=log, stderr=subprocess.STDOUT, check=True, timeout=45)
        out = subprocess.run([app / 'target/release/bin/main'], cwd=app, env=env,
                             capture_output=True, check=False, timeout=15)
        (target / 'run.log').write_bytes(out.stdout + out.stderr)
        expected = case.replace('_', ' ') + ' consumer passed\n'
        if out.returncode or out.stdout != expected.encode() or out.stderr:
            raise ValueError(f'{case}: external consumer did not pass all assertions')
        print(f'PASS external-release-{case}')


if __name__ == '__main__':
    main()
