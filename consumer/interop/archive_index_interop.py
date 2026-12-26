"""Independent USTAR, flock, SQLite and exact-number checks for examples/archive_index."""
import fcntl
from fractions import Fraction
import io
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def archive(path, entries):
    with tarfile.open(path, 'w', format=tarfile.USTAR_FORMAT) as target:
        for name, size in entries:
            member = tarfile.TarInfo(name)
            member.size = size
            target.addfile(member, io.BytesIO(bytes(size)))


def check_lock(run, db, source, report):
    lock = Path(str(db) + '.lock')
    with lock.open('r+b') as owner:
        fcntl.flock(owner, fcntl.LOCK_SH)
        require(run('report', db) == report, 'shared readers could not coexist')
        require(run('index', db, source, '.*', status=3) == 'index locked', 'writer bypassed shared lock')
        fcntl.flock(owner, fcntl.LOCK_EX)
        require(run('report', db, status=3) == 'index locked', 'reader bypassed exclusive lock')
        require(run('index', db, source, '.*', status=3) == 'index locked', 'writer bypassed exclusive lock')
    require(run('report', db) == report, 'unlock did not admit reader')
    require(lock.is_file(), 'lock release unlinked the name')
    other = db.parent / 'other.sqlite'
    Path(str(other) + '.lock').symlink_to(lock)
    require(run('report', other, status=6).startswith('os status='), 'lock followed symlink')


def check_sql(run, db, source, report, selected):
    reader = sqlite3.connect(db, timeout=0)
    try:
        rows = reader.execute('SELECT name, bytes FROM files ORDER BY rowid').fetchall()
        require(rows == selected, 'bound text or integer changed')
        reader.execute('BEGIN IMMEDIATE')
        try:
            require('Busy' in run('index', db, source, '.*', status=4), 'SQLite busy was not reported')
        finally:
            reader.rollback()
        reader.execute("CREATE TRIGGER stop_insert BEFORE INSERT ON files WHEN NEW.name='skip.md' "
                       "BEGIN SELECT RAISE(ABORT,'stop'); END")
        reader.commit()
        require('Constraint' in run('index', db, source, '.*', status=4), 'constraint status lost')
        require(run('report', db) == report, 'failed replacement was committed')
        require(reader.execute('SELECT name, bytes FROM files ORDER BY rowid').fetchall() == selected,
                'old index did not survive rollback')
    finally:
        reader.close()


def exercise(run, root):
    db = root / 'index.sqlite'
    source = root / 'files.tar'
    facts = dict(part.split('=') for part in run('space', root).split())
    stat = os.statvfs(root)
    require(int(facts['total']) == stat.f_blocks * stat.f_frsize, 'space units')
    require(0 <= int(facts['available']) <= int(facts['free']) <= int(facts['total']), 'space ordering')
    run('report', db, status=4)
    require(not db.exists(), 'read-only open created the index')
    files = [("src/quo'te.cj", 2), ('skip.md', 19), ('src/猫.cj', 5)]
    archive(source, files)
    report = run('index', db, source, r'src/(.+)\.cj')
    mean = Fraction(2 + 5, 2)
    require(report == f'matched=2 total=3 ratio=2/3 min=2 max=5 mean={mean} median={mean}', report)
    require(run('report', db) == report, 'new process read a different index')
    require('InvalidPattern' in run('index', db, source, '(', status=5), 'pattern error')
    check_lock(run, db, source, report)
    check_sql(run, db, source, report, [files[0], files[2]])
    require(run('index', db, source, 'none') == 'matched=0 total=3 ratio=0', 'no matches')
    archive(source, [])
    require(run('index', db, source, '.*') == 'matched=0 total=0 ratio=none', 'empty input')


def main(binary):
    with tempfile.TemporaryDirectory(prefix='archive-index-') as directory:
        root = Path(directory)

        def run(*args, status=0):
            result = subprocess.run([binary, *args], cwd=root, capture_output=True, text=True, timeout=15)
            require(result.returncode == status, f'{args[0]} exit={result.returncode}: {result.stdout} {result.stderr}')
            return result.stdout.strip()

        exercise(run, root)
    print('PASS archive-index statvfs flock sqlite rollback regex exact-statistics')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(strict=True))
