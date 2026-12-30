"""Regression tests for the external API inventory and offline navigation."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
from generate_api_docs import declaration_inventory, search_links, verify_inventory, verify_scope


class ApiDocsTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.work = self.root / 'work'
        self.work.mkdir()

    def test_same_package_public_file_missing_from_both_projections(self):
        group = {('oros', 'oros.bytes'): [Path('view.cj'), Path('buffer.cj'), Path('internal.cj')]}
        view = {'id': 'ByteView', 'source': {'path': 'view.cj'}, 'ownerId': None,
                'visibility': 'public', 'sourceApiSignature': {'tokens': ['struct', 'ByteView']}}
        buffer = dict(view, id='ByteBuffer', source={'path': 'buffer.cj'},
                      sourceApiSignature={'tokens': ['class', 'ByteBuffer']})
        baseline = self.root / 'inventory.tsv'
        original = list(declaration_inventory({'declarations': [buffer, view]}, group))
        baseline.write_text(''.join(sorted(original)), encoding='utf-8')
        self.assertIn('internal.cj\t0\t-\n', original)
        partial = {'modules': [{'id': 'm', 'name': 'oros'}],
                   'packages': [{'moduleId': 'm', 'name': 'oros.bytes', 'sourceFiles': ['view.cj']}],
                   'files': [{'moduleId': 'm', 'packageName': 'oros.bytes', 'path': 'view.cj'}],
                   'declarations': [view]}
        verify_scope(partial, group)
        with self.assertRaisesRegex(ValueError, 'buffer.cj'):
            verify_inventory(declaration_inventory(partial, group), self.work, baseline)
        changed = dict(buffer, sourceApiSignature={'tokens': ['struct', 'ByteBuffer']})
        with self.assertRaisesRegex(ValueError, 'buffer.cj'):
            verify_inventory(declaration_inventory({'declarations': [changed, view]}, group), self.work, baseline)
        self.assertEqual(baseline.read_text(encoding='utf-8'), ''.join(sorted(original)))

    def test_extension_and_module_labels_distinguish_targets(self):
        links = []
        for number in ('1', '2'):
            html = self.work / 'parts' / number / 'html'
            html.mkdir(parents=True)
            entries = [{'kind': 'concept', 'qualifiedName': None, 'name': 'Module `oros`',
                        'href': 'concepts/modules/oros.html', 'parameterTypes': []}]
            if number == '1':
                for capability in ('Seekable', 'Sized', 'WriteShutdown'):
                    entries.append({'kind': 'extend', 'qualifiedName': 'Writer<W>', 'summary': capability,
                                    'href': f'{capability}.html', 'parameterTypes': []})
            for entry in entries:
                target = html / entry['href']
                target.parent.mkdir(exist_ok=True, parents=True)
                target.write_text(entry['href'], encoding='utf-8')
            (html / 'search-index.json').write_text(json.dumps({'entries': entries}), encoding='utf-8')
            links.extend(search_links(html, self.work))
        labels = [link.split('">', 1)[1].split('</a>')[0] for link in links]
        self.assertEqual(len(set(labels)), 5)
        self.assertIn('Writer&lt;W&gt;', labels[1])
        self.assertIn('Seekable', labels[1])
        self.assertIn('../parts/2/html/concepts/modules/oros.html', links[-1])
