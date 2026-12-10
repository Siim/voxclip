import argparse
from collections import Counter
import json
from pathlib import Path
import re


SOURCE_ROOTS = ('apps/macos/Sources', 'apps/windows/src')
SKIPPED_DIRS = {'bin', 'obj', '.artifacts', '.build'}
NAME = re.compile(r'^name:[ \t]*([a-z0-9]+(?:-[a-z0-9]+)*)[ \t]*$', re.MULTILINE)


def read(path):
    return path.read_text(encoding='utf-8-sig')


def skill_names(root):
    names = set()
    for path in sorted((root / 'shared/skills').glob('*/SKILL.md')):
        sections = re.split(r'^---[ \t]*$', read(path), maxsplit=2, flags=re.MULTILINE)
        match = NAME.search(sections[1]) if len(sections) == 3 and not sections[0] else None
        if match is None or match[1] in names:
            raise ValueError(f'{path.relative_to(root)}: expected a unique shipped skill name')
        names.add(match[1])
    return names


def literal_counts(root, names):
    if not names:
        return {}
    literals = re.compile(r'''["'](''' + '|'.join(map(re.escape, sorted(names))) + r''')["']''')
    counts = {}
    for folder in SOURCE_ROOTS:
        for path in sorted((root / folder).rglob('*')):
            relative = path.relative_to(root)
            if path.suffix not in {'.swift', '.cs', '.xaml'} or set(relative.parts) & SKIPPED_DIRS or not path.is_file():
                continue
            if matches := literals.findall(read(path)):
                counts[relative.as_posix()] = Counter(matches)
    return counts


def catalog_names(root):
    def values(entries):
        for item in entries.values() if isinstance(entries, dict) else entries:
            if not isinstance(item, dict):
                continue
            for key in ('id', 'label', 'name', 'displayName', 'provider', 'defaultModel', 'modelId'):
                if isinstance(value := item.get(key), str):
                    yield value.split(' (')[0].casefold()
            yield from values(item.get('models', []))
            yield from (model.casefold() for model in item.get('retiredModels', []) if isinstance(model, str))
            yield from values(item.get('retiredModels', []))

    terms = set()
    for path in (root / 'shared/catalog').glob('*.json'):
        document = json.loads(read(path))
        for key in ('connectors', 'models', 'entries'):
            terms.update(name for name in values(document.get(key, [])) if len(name) > 2)
    return terms - {'default', 'cli default'}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    root = parser.parse_args().root
    allowlist = root / 'tools/skills/existing-literals.json'
    baseline = json.loads(read(allowlist)) if allowlist.exists() else {}
    try:
        names = skill_names(root)
    except ValueError as error:
        print(error)
        return 1
    errors = []
    for path, counts in literal_counts(root, names).items():
        for name, count in counts.items():
            if count > baseline.get(path, {}).get(name, 0):
                errors.append(f'{path}: use skill metadata instead of the literal {name!r}')
    terms = catalog_names(root)
    for path in sorted((root / 'shared/skills').glob('*/SKILL.md')):
        text = read(path).casefold()
        for term in sorted(terms):
            if re.search(r'(?<![\w-])' + re.escape(term) + r'(?![\w-])', text):
                errors.append(f'{path.relative_to(root)}: mentions provider or model {term!r}')
    for error in errors:
        print(error)
    return int(bool(errors))


if __name__ == '__main__':
    raise SystemExit(main())
