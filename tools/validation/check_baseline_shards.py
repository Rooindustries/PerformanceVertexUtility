import json
from pathlib import Path
import re
import sys

import yaml

ROOT = Path(__file__).resolve().parents[2]
TABLE = 'tools/scripts/baseline-shards.json'
LAYOUT = 'baseline.yml: the suites shards must differ only in -ShardIndex 0..N-1, each once, and -BuildFrontend'


def plan(names, count, table):
    seconds = {name: table['testSeconds'].get(name, table['unlistedTestSeconds']) for name in names}
    loads = [table['buildFrontendSeconds']] + [0] * (count - 1)
    shards = [[] for _ in range(count)]
    for name in sorted(sorted(names), key=lambda name: -seconds[name]):
        target = loads.index(min(loads))
        loads[target] += seconds[name]
        shards[target].append(name)
    return loads, shards


def suites(root):
    workflow = yaml.safe_load((root / '.github/workflows/baseline.yml').read_text(encoding='utf-8'))
    shards, shared = {}, set()
    for entry in workflow['jobs']['windows']['strategy']['matrix']['include']:
        index = re.search(r'-ShardIndex (\d+)', entry['arguments'])
        if index and '-ShardCount' in entry['arguments']:
            shards.setdefault(int(index[1]), []).append(entry['shard'])
            shared.add(re.sub(r' -ShardIndex \d+| -BuildFrontend', '', entry['arguments']))
    count = re.search(r'-ShardCount (\d+)', min(shared)) if len(shared) == 1 else None
    if not count or sorted(shards) != list(range(int(count[1]))) or any(len(names) != 1 for names in shards.values()):
        return None
    excluded = {name for value in re.findall(r'-ExcludeTestName (\S+)', min(shared)) for name in value.split(',')}
    tests = sorted(path.name for path in (root / 'backend/scripts').glob('Test-*.ps1') if path.name not in excluded)
    return [shards[index][0] for index in sorted(shards)], tests


def check(root):
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    names = {path.name for path in (root / 'backend/scripts').glob('Test-*.ps1')}
    failures = [f'{TABLE}: {name} is not a backend/scripts suite' for name in table['testSeconds'] if name not in names]
    layout = suites(root)
    if layout is None:
        return failures + [LAYOUT]
    shards, tests = layout
    loads, _ = plan(tests, len(shards), table)
    budget = table['budgetSeconds']
    for name, load in zip(shards, loads):
        if load > budget:
            failures.append(f'Baseline shard {name} plans {load / 60:.1f} min, over the {budget / 60:g} min budget'
                            f' ({TABLE}): add a suites shard or list a new suite\'s measured seconds')
    return failures


def coverage(root, folder):
    failures = check(root)
    layout = suites(root)
    if layout is None:
        return failures
    shards, tests = layout
    loads, planned = plan(tests, len(shards), json.loads((root / TABLE).read_text(encoding='utf-8')))
    ran = {}
    for path in sorted(Path(folder).glob('**/summary.json')):
        summary = json.loads(path.read_text(encoding='utf-8-sig'))
        index = summary['shardIndex']
        seconds = sum(test['seconds'] for test in summary['tests'])
        print(f'{shards[index]}: planned {loads[index] / 60:.1f} min, tests ran {seconds / 60:.1f} min')
        for test in summary['tests']:
            ran.setdefault(test['test'], []).append(index)
    for name in sorted(set(tests) | set(ran)):
        where = ran.get(name, [])
        if len(where) != 1:
            failures.append(f'{name} ran in {len(where)} suites shards, not exactly one')
        elif name not in planned[where[0]]:
            failures.append(f'{name} ran in {shards[where[0]]}, which was not planned for it')
    return failures


if __name__ == '__main__':
    failures = coverage(ROOT, sys.argv[1]) if len(sys.argv) > 1 else check(ROOT)
    print('\n'.join(failures) or 'Baseline suites shards are within budget.')
    sys.exit(bool(failures))
