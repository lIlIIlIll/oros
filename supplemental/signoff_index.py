#!/usr/bin/env python3
"""Bind the actual supplemental witness files referenced by reviewed marker sheets.

Run only on the retained measurement root. The anchor and archive digests come
from the independently verified gates/export, not from this index. Private raw
files, especially loader output and debugger captures, are not public artifacts.
"""
import argparse
import csv
import json
from pathlib import Path
from signoff_check import pin, regular, sha


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for key in ('root', 'archive', 'anchor', 'out'):
        ap.add_argument('--' + key, type=Path, required=True)
    for key in ('archive-sha256', 'anchor-sha256'):
        ap.add_argument('--' + key, required=True)
    ap.add_argument('--sheet', type=Path, action='append', required=True)
    args = ap.parse_args()
    root = args.root.resolve(strict=True)
    for path, trust in ((args.archive, args.archive_sha256), (args.anchor, args.anchor_sha256)):
        if sha(path) != pin(trust):
            raise ValueError(f'{path.name}: wrong release identity')
    names = set()
    for sheet in args.sheet:
        with sheet.open() as stream:
            rows = csv.DictReader(stream, delimiter='\t', quoting=csv.QUOTE_NONE)
            if 'evidence' not in (rows.fieldnames or ()):
                raise ValueError(f'{sheet.name}: no evidence column')
            for row in rows:
                for ref in row['evidence'].split(';'):
                    path, _, selector = ref.partition(':')
                    if path.startswith('supplemental/'):
                        names.add(path)
                        if selector.startswith('load='):
                            names.add(selector[5:])
    files = {}
    missing = []
    for name in sorted(names):
        try:
            path = regular(root, name)
        except ValueError as error:
            if not str(error).startswith('missing relative file:'):
                raise
            missing.append(name)
            continue
        if not path.stat().st_size:
            raise ValueError(f'{name}: empty evidence')
        files[name] = sha(path)
    if not files:
        raise ValueError('no measured supplemental inputs')
    with args.out.open('x') as out:
        json.dump(dict(anchor_sha256=args.anchor_sha256, archive_sha256=args.archive_sha256, files=files),
                  out, indent=2, sort_keys=True)
        out.write('\n')
    for name in missing:
        print(f'MISSING {name}')
    print(f'bound={len(files)} missing={len(missing)} index_sha256={sha(args.out)}')
    return 3 if missing else 0


if __name__ == '__main__':
    raise SystemExit(main())
