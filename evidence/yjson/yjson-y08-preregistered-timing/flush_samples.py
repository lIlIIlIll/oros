"""Keep the frozen measurer's original schedule while spooling sample evidence."""
from pathlib import Path
import subprocess
import sys


def capture(command, env, out, pair, name, mode, position, variant):
    stem = out / f'{pair+1:02}-{name}-{mode}-{position}-{variant}'
    raw = stem.with_suffix('.stdout')
    with raw.open('xb') as stdout, stem.with_suffix('.stderr').open('xb') as stderr:
        subprocess.run(command, env=env, check=True, timeout=20, stdout=stdout, stderr=stderr)
    return raw.read_text()


def substitute(text, original, replacement):
    if text.count(original) != 1:
        raise ValueError('frozen measurer no longer has exactly one evidence capture point')
    return text.replace(original, replacement)


def run(source):
    text = substitute(source.read_bytes(), b"(out / 'samples.tsv').open('x', newline='')",
                      b"(out / 'samples.tsv').open('x', newline='', buffering=1)")
    text = substitute(text, b"subprocess.check_output(\n"
                      b"                        command, env=env, text=True, timeout=20)",
                      b"capture_raw(command, env, out, pair, name, mode, position, variant)")
    sys.argv[0] = str(source)
    exec(compile(text, str(source), 'exec'),
         {'__name__': '__main__', '__file__': str(source), 'capture_raw': capture})


if __name__ == '__main__':
    run(Path('/bench/bundle/measure_value.py'))
