import json
from pathlib import Path
import re
import sys

import yaml

ROOT = Path(__file__).resolve().parents[2]
TABLE = 'tools/scripts/baseline-shards.json'
GOVERNOR = 'Test-GovernorScenarios.ps1'
LAYOUT = (f'baseline.yml: each suites shard must run -ExcludeTestName {GOVERNOR} -ShardCount N -ShardIndex I,'
          ' I = 0..N-1 once each, with -BuildFrontend on index 0 only')


def plan(names, count, table):
    seconds = {name: table['testSeconds'].get(name, table['unlistedTestSeconds']) for name in names}
    loads = [table['buildFrontendSeconds']] + [0] * (count - 1)
    shards = [[] for _ in range(count)]
    for name in sorted(sorted(names, key=lambda name: name.encode('utf-16-be')), key=lambda name: -seconds[name]):
        target = loads.index(min(loads))
        loads[target] += seconds[name]
        shards[target].append(name)
    return loads, shards


def suites(root):
    workflow = yaml.safe_load((root / '.github/workflows/baseline.yml').read_text(encoding='utf-8'))
    shards, shared, builds = [], set(), []
    for entry in workflow['jobs']['windows']['strategy']['matrix']['include']:
        tokens = entry['arguments'].split()
        if '-ShardIndex' not in tokens:
            continue
        at = tokens.index('-ShardIndex')
        index, rest = int(tokens[at + 1]), tokens[:at] + tokens[at + 2:]
        shards.append((index, entry['shard']))
        if '-BuildFrontend' in rest:
            builds.append(index)
            rest.remove('-BuildFrontend')
        shared.add(' '.join(rest))
    pattern = rf'-ExcludeTestName {re.escape(GOVERNOR)} -ShardCount (\d+)'
    count = re.fullmatch(pattern, min(shared)) if len(shared) == 1 else None
    if not count or builds != [0] or sorted(index for index, _ in shards) != list(range(int(count[1]))):
        return None
    return [name for _, name in sorted(shards)]


def expected(root):
    return sorted(path.name for path in (root / 'backend/scripts').glob('Test-*.ps1') if path.name != GOVERNOR)


def check(root):
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    names = {path.name for path in (root / 'backend/scripts').glob('Test-*.ps1')}
    failures = [f'{TABLE}: {name} is not a backend/scripts suite' for name in table['testSeconds'] if name not in names]
    shards = suites(root)
    if shards is None:
        return failures + [LAYOUT]
    loads, _ = plan(expected(root), len(shards), table)
    budget = table['budgetSeconds']
    for name, load in zip(shards, loads):
        if load > budget:
            failures.append(f'Baseline shard {name} plans {load / 60:.1f} min, over the {budget / 60:g} min budget'
                            f' ({TABLE}): add a suites shard or list a new suite\'s measured seconds')
    return failures


def coverage(root, folder):
    failures = check(root)
    shards, tests = suites(root), expected(root)
    loads, planned = plan(tests, len(shards), json.loads((root / TABLE).read_text(encoding='utf-8'))) if shards else ([], [])
    ran = {}
    for path in sorted(Path(folder).glob('**/summary.json')):
        summary = json.loads(path.read_text(encoding='utf-8-sig'))
        index = summary['shardIndex']
        seconds = sum(test['seconds'] for test in summary['tests'])
        if shards:
            print(f'{shards[index]}: planned {loads[index] / 60:.1f} min, tests ran {seconds / 60:.1f} min')
        for test in summary['tests']:
            ran.setdefault(test['test'], []).append(index)
    for name in sorted(set(tests) | set(ran)):
        where = ran.get(name, [])
        if len(where) != 1:
            failures.append(f'{name} ran in {len(where)} suites shards, not exactly one')
        elif shards and name not in planned[where[0]]:
            failures.append(f'{name} ran in {shards[where[0]]}, which was not planned for it')
    return failures


if __name__ == '__main__':
    failures = coverage(ROOT, sys.argv[1]) if len(sys.argv) > 1 else check(ROOT)
    print('\n'.join(failures) or 'Baseline suites shards are within budget.')
    sys.exit(bool(failures))
