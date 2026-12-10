import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


CHECKER = Path(__file__).with_name('check_boundary.py')


class SkillBoundaryTests(unittest.TestCase):
    def test_refuses_a_skill_name_in_code_and_a_model_or_provider_in_a_skill(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            skill = root / 'shared/skills/film-opening/SKILL.md'
            catalog = root / 'shared/catalog/llm-providers.json'
            source = root / 'apps/macos/Sources/VoxClip/Composer.swift'
            for path in (skill, catalog, source):
                path.parent.mkdir(parents=True, exist_ok=True)
            header = '---\nname: film-opening\ndescription: Begin with the stakes.\ncategory: Clips\n---\n'
            skill.write_text(header + 'Open with a complete thought.', encoding='utf-8')
            catalog.write_text(json.dumps({'connectors': [{
                'id': 'ExampleCo', 'models': [{'id': 'sample-model'}], 'retiredModels': ['former-model'],
            }]}))
            source.write_text('let folder = "skills"\n', encoding='utf-8')

            def check():
                return subprocess.run([sys.executable, CHECKER, '--root', root], capture_output=True, text=True)

            self.assertEqual(check().returncode, 0)
            source.write_text('let skill = "film-opening"\n', encoding='utf-8')
            skill.write_text(header + 'Use EXAMPLECO, sample-model and former-model.', encoding='utf-8')
            result = check()
            self.assertNotEqual(result.returncode, 0)
            for text in ('composer.swift', 'film-opening', 'exampleco', 'sample-model', 'former-model'):
                self.assertIn(text, result.stdout.casefold())


if __name__ == '__main__':
    unittest.main()
