from pathlib import Path
import re
import tempfile

import yaml

INDEX = re.compile(r'''\[\s*['"]([\w-]+)['"]\s*\]''')
HEAD_REF = re.compile(r'github\.event\.pull_request\.head\.(?:sha|ref)\b|github\.head_ref\b|refs/pull/.+/head\b', re.I)


def checkout_refs(node):
    if isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from checkout_refs(item)
    elif isinstance(node, yaml.MappingNode):
        fields = {key.value: value for key, value in node.value if isinstance(key, yaml.ScalarNode)}
        uses, inputs = fields.get('uses'), fields.get('with')
        if (isinstance(uses, yaml.ScalarNode) and uses.value.lower().startswith('actions/checkout@')
                and isinstance(inputs, yaml.MappingNode)):
            for key, value in inputs.value:
                if str(key.value).lower() == 'ref' and isinstance(value, yaml.ScalarNode):
                    yield value
        for value in fields.values():
            yield from checkout_refs(value)


def check(root):
    failures = []
    for path in sorted((root / '.github/workflows').glob('*.y*ml')):
        relative = path.relative_to(root).as_posix()
        try:
            document = yaml.compose(path.read_text(encoding='utf-8-sig'), Loader=yaml.BaseLoader)
        except yaml.YAMLError as error:
            failures.append(f'{relative}: cannot be read as YAML, so its checkouts are unknown: {error}')
            continue
        for ref in checkout_refs(document):
            if HEAD_REF.search(INDEX.sub(r'.\1', ref.value)):
                failures.append(f'{relative}:{ref.start_mark.line + 1}: checks out the pull request head, so a branch'
                                ' older than a script the workflow runs lacks it; check out the default merge ref')
    return failures


def negative_controls():
    workflow = '.github/workflows/x.yml'
    checkout = 'steps:\n  - uses: actions/checkout@v4\n    with:\n      '
    cases = {
        'head sha checkout': (checkout + 'ref: ${{ github.event.pull_request.head.sha }}', True),
        'head branch checkout': (checkout + 'ref: "${{ github.head_ref }}"', True),
        'indexed head sha checkout': (checkout + "ref: ${{ github.event.pull_request.head['sha'] }}", True),
        'indexed head checkout': (checkout + "ref: ${{ github.event['pull_request']['head'].sha }}", True),
        'pull head ref checkout': (checkout + 'ref: refs/pull/${{ github.event.pull_request.number }}/head', True),
        'inline head checkout': ("steps: [{uses: actions/checkout@v4, with: {ref: '${{ github.head_ref }}'}}]", True),
        'unreadable workflow': ('steps: [', True),
        'commented out head checkout': (checkout + 'fetch-depth: 0\n      # ref: ${{ github.head_ref }}', False),
        'base sha checkout': (checkout + 'ref: ${{ github.event.pull_request.base.sha }}', False),
        'base or merge sha chosen by head repository': (
            checkout + 'ref: ${{ github.event.pull_request.head.repo.fork && github.event.pull_request.base.sha'
            ' || github.sha }}', False),
        'merge ref checkout': (checkout + 'ref: refs/pull/${{ github.event.pull_request.number }}/merge', False),
        'head sha in a ref variable': ('env:\n  ref: ${{ github.event.pull_request.head.sha }}', False),
        'head ref for another action': ('steps:\n  - uses: a/b@v1\n    with:\n      ref: ${{ github.head_ref }}', False),
    }
    results = {}
    for label, (source, should_fail) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            (temporary / workflow).parent.mkdir(parents=True)
            (temporary / workflow).write_text(source + '\n', encoding='utf-8')
            results[label] = bool(check(temporary)) == should_fail
    return results
