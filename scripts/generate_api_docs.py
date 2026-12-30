"""Build the external Oros source reference with an installed cjdoc Daily."""

import argparse
from collections import Counter, defaultdict
from hashlib import sha256
from html import escape
import json
from pathlib import Path
import re
import shutil
import subprocess
import tomllib
from urllib.parse import unquote, urlsplit

from release_inputs import JSON_MODULES

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = ROOT / 'scripts/api_docs_inventory.tsv'
LINUX = 'src/platforms/linux'
MODULES = ('src/core', *JSON_MODULES, 'src/providers/tls', LINUX,
           *(f'{LINUX}/oros_linux_{name}' for name in ('http_crypto', 'http_files', 'os', 'pcre2', 'sqlite', 'zlib')))
CONFIG = '''[analysis]
audience = "external"
lint-profile = "strict"
cfg = ["os=Linux", "arch=x86_64", "debug=false", "test=false", "orosProcess=enabled", "orosHttpFiles=enabled"]

[semantic]
mode = "source"

[i18n]
default-language = "zh-CN"

[docs]
index = "docs/index.md"
'''
GATES = '''
[coverage]
symbols = 100
parameters = 100
returns = 100

[lint]
unknown-param = "error"
unexpected-return = "error"
duplicate-param = "error"
duplicate-return = "error"
trivial-summary = "error"
trivial-param-description = "error"
trivial-return-description = "error"
'''
METRICS = ('symbols', 'parameters', 'returns')
PACKAGE = re.compile(r'^(?:(?:internal|protected|public|macro) )*package\s+([\w.]+)', re.MULTILINE)
BINDING = re.compile(r'<!-- cjdoc-bind target="([^"]+)" -->')


def module_inputs(root: Path):
    names = set()
    for module in MODULES:
        manifest = Path(module) / 'cjpm.toml'
        package = tomllib.loads((root / manifest).read_text(encoding='utf-8'))['package']
        name = package['name']
        if not name or name in names:
            raise ValueError(f'{manifest}: missing or duplicate module name: {name}')
        names.add(name)
        src = Path(package.get('src-dir', 'src'))
        if src != Path('src'):
            raise ValueError(f'{manifest}: unexpected source root: {src}')
        files = [p.relative_to(root) for p in (root / module / src).rglob('*.cj') if not p.name.endswith('_test.cj')]
        if not files:
            raise ValueError(f'{module}: no production sources')
        yield name, [manifest, *sorted(files)]


def prepare_workspace(work: Path) -> Path:
    if work.resolve().is_relative_to(ROOT):
        raise ValueError('work directory must be outside the repository')
    work.mkdir(mode=0o700, parents=True)
    project = work / 'oros'
    inputs = dict(module_inputs(ROOT))
    for files in inputs.values():
        for path in files:
            destination = project / path
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / path, destination)
    if dict(module_inputs(project)) != inputs:
        raise ValueError('staged module inventory differs from source')
    (project / 'docs').mkdir()
    shutil.copyfile(ROOT / 'docs/oros/cjdoc/index.md', project / 'docs/index.md')
    (project / 'cjpm.toml').write_text(f'[workspace]\nmembers = {json.dumps(MODULES)}\n', encoding='utf-8')
    (project / 'cjdoc.toml').write_text(CONFIG, encoding='utf-8')
    return project


def packages(project, inputs):
    result = {}
    for name, files in inputs.items():
        for path in files[1:]:
            match = PACKAGE.search((project / path).read_text(encoding='utf-8'))
            if not match:
                raise ValueError(f'cannot identify package: {path}')
            result.setdefault((name, match[1]), []).append(path)
    return result


def halves(group):
    modules = sorted({name for name, _ in group})
    if len(modules) == 1:
        if len(group) == 1:
            raise ValueError(f'cjdoc resource limit exceeded for {next(iter(group))}')
        first = set(sorted(group)[:len(group) // 2])
    else:
        names = set(modules[:len(modules) // 2])
        first = {key for key in group if key[0] in names}
    return ({key: files for key, files in group.items() if (key in first) == side} for side in (True, False))


def stage_part(root, project, group):
    members = set()
    for files in group.values():
        for path in files:
            member = next(m for m in MODULES if path.is_relative_to(Path(m) / 'src'))
            members.add(member)
            target = project / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.hardlink_to(root / path)
    for member in members:
        (project / member / 'cjpm.toml').hardlink_to(root / member / 'cjpm.toml')
    (project / 'cjpm.toml').write_text(f'[workspace]\nmembers = {json.dumps(sorted(members))}\n', encoding='utf-8')
    names = {pkg for _, pkg in group}
    index = (root / 'docs/index.md').read_text(encoding='utf-8')
    lines = [line for line in index.splitlines()
             if not (match := BINDING.fullmatch(line)) or match[1].rpartition('.')[0] in names]
    (project / 'docs').mkdir()
    (project / 'docs/index.md').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    (project / 'cjdoc.toml').write_text(CONFIG + GATES, encoding='utf-8')


def invoke(project, action, *options):
    log = project.parent / f'{action}.log'
    with log.open('xb') as output:
        result = subprocess.run(['cjdoc', action, '--project', project, '--jobs', '4', *options],
                                stdout=output, stderr=subprocess.STDOUT, timeout=600)
    with log.open(encoding='utf-8') as diagnostics:
        if any('[CJDOC3027]' in line for line in diagnostics):
            return False
    if result.returncode:
        raise RuntimeError(f'cjdoc {action} exited {result.returncode}; see {log}')
    return True


def verify_collection(report, project):
    if report['unsupportedDeclarations'] or report['orphanDocComments'] or report['unboundSemanticDeclarations']:
        raise ValueError('unsupported or unbound declarations; inspect agent/docs.json')
    macros = 0
    for diagnostic in report['diagnostics']:
        code = diagnostic['code']
        if diagnostic['severity'] == 'error' or code == 'CJDOC2051':
            raise ValueError(f'{code}: {diagnostic["message"]}')
        if not code.startswith('CJDOC1'):
            continue
        if code != 'CJDOC1009' or not diagnostic['source']:
            raise ValueError(f'unresolved source diagnostic: {code}')
        # The external projection redacts macro names. Check the captured location
        # rather than accepting arbitrary partial reports or matching message text.
        source = diagnostic['source']
        path = (project / source['path']).resolve()
        if not path.is_relative_to(project.resolve()):
            raise ValueError('macro location outside project')
        line = source['start']['line'] - 1
        lines = path.read_text(encoding='utf-8').splitlines()
        if lines[line].strip() not in ('@Derive[Equatable]', '@Derive[Equatable, ToString]') and not (
                lines[line].strip() == '@When[test]' and lines[line + 1].strip() == '@Test'):
            raise ValueError(f'unreviewed macro at {source["path"]}:{line + 1}')
        macros += 1
    expected = ('partial', 'partial') if macros else ('complete', 'resolved')
    if (report['status'], report['apiCollectionState']) != expected:
        raise ValueError('unexplained API collection state; inspect agent/docs.json')
    return macros


def verify_scope(report, group):
    modules = {m['id']: m['name'] for m in report['modules']}
    if set(modules.values()) != {name for name, _ in group}:
        raise ValueError('module inventory mismatch')
    actual = Counter((modules[f['moduleId']], f['packageName'], f['path']) for f in report['files'])
    expected = Counter((name, pkg, str(path)) for (name, pkg), files in group.items() for path in files)
    # Empty package roots remain visible even when their files have no external API.
    packages_seen = {(modules[p['moduleId']], p['name']) for p in report['packages']}
    visible = Counter((modules[p['moduleId']], p['name'], path)
                      for p in report['packages'] for path in p['sourceFiles'])
    if packages_seen != group.keys() or actual != visible or not actual <= expected:
        raise ValueError(f'file or package inventory mismatch: {packages_seen ^ group.keys()}')


def read_json(path):
    return json.loads(path.read_text(encoding='utf-8'))


def declaration_inventory(report, group):
    """Fingerprint declarations per input, independently of comments and source positions."""
    signatures = defaultdict(list)
    for item in report['declarations']:
        signatures[item['source']['path']].append(
            (item['id'], item['ownerId'], item['visibility'], item['sourceApiSignature']))
    for files in group.values():
        for path in files:
            rows = signatures.pop(path.as_posix(), [])
            rows.sort(key=lambda row: row[0])
            digest = sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest() if rows else '-'
            yield f'{path.as_posix()}\t{len(rows)}\t{digest}\n'
    if signatures:
        raise ValueError(f'unexpected declaration source: {next(iter(signatures))}')


def verify_inventory(rows, work, baseline):
    # The reviewed baseline includes zero-API inputs; never derive it from this run.
    candidate = work / baseline.name
    actual = sorted(rows)
    candidate.write_text(''.join(actual), encoding='utf-8')
    expected = baseline.read_text(encoding='utf-8').splitlines(keepends=True)
    if actual != expected:
        changed = sorted({line.partition('\t')[0] for line in set(actual) ^ set(expected)})
        raise ValueError(f'public API inventory mismatch: {changed}; compare {candidate} with {baseline.name}')


def verify_site(output, group, project, inventory):
    html = output / 'html'
    if not (html / 'index.html').stat().st_size:
        raise ValueError('empty cjdoc homepage')
    report = read_json(html / 'agent/docs.json')
    verify_scope(report, group)
    inventory.extend(declaration_inventory(report, group))
    quality = read_json(output / 'coverage/quality.json')
    coverage = read_json(output / 'coverage/coverage.json')
    metrics = coverage['metrics']
    emitted = Counter(d['packageName'] for d in report['declarations'])
    if emitted != Counter({p['name']: p['metrics']['symbols']['total'] for p in coverage['packages']}):
        raise ValueError('coverage and public declaration inventory differ')
    if quality['findings']:
        raise ValueError(f'documentation quality findings in {output}')
    counts = Counter(macros=verify_collection(report, project))
    for key in METRICS:
        if metrics[key]['documented'] != metrics[key]['total']:
            raise ValueError(f'incomplete {key} in {output}')
        counts[key, 'documented'] = metrics[key]['documented']
        counts[key, 'total'] = metrics[key]['total']
    return counts


def search_links(html, site):
    for entry in read_json(html / 'search-index.json')['entries']:
        href = entry['href']
        url = urlsplit(href)
        path = (html / unquote(url.path)).resolve()
        if url.scheme or url.netloc or not path.is_relative_to(html) or not path.is_file():
            raise ValueError(f'invalid offline search destination: {href}')
        name = entry['qualifiedName'] or entry['name']
        if url.path == 'concepts/index.html' or url.path.startswith('concepts/modules/'):
            name += f'（第 {html.parent.name} 组）'
        elif entry['kind'] == 'extend':
            name += ' · 扩展：' + entry['summary']
        if entry['parameterTypes'] or entry['kind'] in ('function', 'constructor'):
            name += '(' + ', '.join(entry['parameterTypes']) + ')'
        target = f'../{html.relative_to(site)}/{escape(href, quote=True)}'
        yield f'<li><a href="{target}">{escape(name)}</a></li>'


def write_index(site, parts):
    home = site / 'html'
    home.mkdir()
    with (home / 'index.html').open('x', encoding='utf-8') as page:
        page.write('''<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<title>Oros API 参考</title>
<style>body{font:1rem/1.7 system-ui;margin:2rem auto;max-width:72rem;padding:0 1rem;overflow-wrap:anywhere}
input{font:inherit;width:100%}a{color:#1658a5}li{margin:.25rem 0}</style>
<h1>Oros API 参考</h1>
<p>Linux x86_64 源码参考，含进程和文件服务选配。测试辅助不在 combined 生产包中。制品资格见 SUPPORT.md。</p>
<p>按包选择：纯库 <code>oros</code>、JSON 选配 <code>oros_json_*</code>、Linux 实现 <code>oros_linux*</code>、
TLS 提供方 <code>oros_awslc</code>、测试辅助 <code>oros.testing</code>。</p>
<p>源码模式不展开宏。带有未展开宏的分组保留 cjdoc 的 partial 状态，不包含自动派生的成员。</p>
<label>按名称、包或参数类型搜索（Ctrl+K）<input type="search" id="query"></label><ul id="entries">
''')
        for part in parts:
            for link in search_links(part / 'html', site):
                page.write(link + '\n')
        page.write('''</ul><script>
const field = document.getElementById('query');
const items = Array.from(document.querySelectorAll('#entries li'), li => [li, li.textContent.toLowerCase()]);
field.addEventListener('input', () => {
    const query = field.value.trim().toLowerCase();
    for (const [li, name] of items) li.hidden = !name.includes(query);
});
document.addEventListener('keydown', event => {
    if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'k') {
        event.preventDefault();
        field.focus();
        field.select();
    }
});
</script></html>''')


def generate(root):
    site = root.parent / 'site'
    groups = [packages(root, dict(module_inputs(root)))]
    parts = []
    totals = Counter()
    inventory = []
    attempt = 0
    while groups:
        group = groups.pop()
        project, output = root, site
        if attempt:
            project = root.parent / 'groups' / str(attempt) / 'oros'
            output = site / 'parts' / str(len(parts) + 1)
            stage_part(root, project, group)
        attempt += 1
        if not invoke(project, 'check') or not invoke(
                project, 'generate', '--format', 'html', '--format', 'coverage', '--output', output):
            if output.exists():
                output.rename(project.parent / 'oversized')
            left, right = halves(group)
            groups.extend((right, left))
            continue
        totals.update(verify_site(output, group, project, inventory))
        parts.append(output)
    verify_inventory(inventory, root.parent, INVENTORY)
    if not all(totals[key, 'total'] for key in METRICS):
        raise ValueError('empty coverage denominator')
    if len(parts) > 1:
        write_index(site, parts)
    for key in METRICS:
        print(f"{key}: {totals[key, 'documented']}/{totals[key, 'total']}")
    if totals['macros']:
        print(f"apiCollectionState: partial ({totals['macros']} unexpanded source macros, CJDOC1009)")
    print(site / 'html/index.html')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    try:
        project = prepare_workspace(args.work.resolve())
        with (project / 'cjdoc.toml').open('a', encoding='utf-8') as config:
            config.write(GATES)
        generate(project)
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
