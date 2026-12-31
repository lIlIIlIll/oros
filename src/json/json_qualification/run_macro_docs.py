"""Execute each runnable public macro snippet against the same installed API."""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess


EXAMPLES = {'json_codec.cj': ('JsonCodec', 'JsonUsing', 'JsonSubtype'), 'json_literal.cj': ('Json',)}
BLOCK = re.compile(r'```cangjie\n(.*?)\n```\n```output\n(.*?)\n```', re.S)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('new_directory', type=Path)
    parser.add_argument('oros', type=Path)
    parser.add_argument('macros', type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    work = args.new_directory.resolve()
    work.mkdir(mode=0o700)
    prelude = (root / 'macro_docs' / 'prelude.cj').read_text()
    for source_name, identifiers in EXAMPLES.items():
        source = (root.parent / 'json_macros' / 'src' / source_name).read_text()
        docs = '\n'.join(re.sub(r'^\s*\* ?', '', line) for line in source.splitlines())
        blocks = {}
        for snippet in BLOCK.finditer(docs):
            following = re.search(r'public macro (\w+)\(', docs[snippet.end():])
            if following is None or following[1] in blocks:
                raise ValueError(f'{source_name}: unbound or duplicate example')
            blocks[following[1]] = snippet.groups()
        if set(blocks) != set(identifiers):
            raise ValueError(f'{source_name}: runnable snippet set changed: {sorted(blocks)}')
        for macro in identifiers:
            example, expected = blocks[macro]
            # Only the last block runs in main; preceding model declarations are package-level.
            declarations, _, snippet = example.rpartition('\n```\n```cangjie\n')
            code = prelude + '\n' + declarations + '\nmain(): Unit {\n'
            code += '\n'.join('    ' + line for line in snippet.splitlines()) + '\n}\n'
            name = macro + '.cj'
            (work / name).write_text(code)
            compile_log = work / (macro + '-build.log')
            with compile_log.open('xb') as log:
                status = subprocess.run(['cjc', f'--import-path={args.oros.resolve()}',
                                         f'--import-path={args.macros.resolve()}', f'-L{args.oros.resolve()}',
                                         name, '-loros', '-o', macro], cwd=work,
                                        stdout=log, stderr=subprocess.STDOUT, timeout=45, check=False)
                # A successful compile can emit no diagnostics. Bind the actual result to the generated source.
                digest = hashlib.sha256((work / name).read_bytes()).hexdigest()
                log.write(f'cjc source={name} sha256={digest} exit={status.returncode}\n'.encode())
            if status.returncode != 0:
                raise ValueError(f'{macro}: compilation failed; see {compile_log.name}')
            result = subprocess.run(['./' + macro], cwd=work, capture_output=True, timeout=10, check=False)
            (work / (macro + '.log')).write_bytes(result.stdout + result.stderr)
            if result.returncode or result.stderr or result.stdout != (expected + '\n').encode():
                raise ValueError(f'{macro}: expected exact documented stdout and empty stderr')
            print(f'PASS macro-doc {macro}')


if __name__ == '__main__':
    main()
