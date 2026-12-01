import json
from pathlib import Path
import re
import sys

import yaml

ROOT = Path(__file__).resolve().parents[2]
TABLE = 'tools/scripts/baseline-shards.json'
GOVERNOR = 'Test-GovernorScenarios.ps1'
ORDERS = 'Test-ProcessGovernorRestoreOrders*.ps1'
PARTS = re.compile(r'ORDER PARTS setup=(\S+) depth=(\d+) first=(\d+) last=(\d+) walked=(\d+) before=(\S+) through=(\S+)')
LAYOUT = (f'baseline.yml: every windows row but -TestName {GOVERNOR} must run only -ExcludeTestName {GOVERNOR}'
          ' -ShardCount N -ShardIndex I, I = 0..N-1 once each, with -BuildFrontend on index 0 only')


def plan(names, count, table):
    seconds = {name: table['testSeconds'].get(name, table['unlistedTestSeconds']) for name in names}
    loads = [table['buildFrontendSeconds']] + [0] * (count - 1)
    shards = [[] for _ in range(count)]
    for name in sorted(sorted(names, key=lambda name: name.encode('utf-16-be')), key=lambda name: -seconds[name]):
        target = loads.index(min(loads))
        loads[target] += seconds[name]
        shards[target].append(name)
    return loads, shards


def options(arguments):
    tokens, found = arguments.split(), {}
    while tokens:
        name = tokens.pop(0).lower()
        value = tokens.pop(0) if tokens and not tokens[0].startswith('-') else True
        found[name if name.startswith('-') else ''] = value
    return found


def suites(root):
    workflow = yaml.safe_load((root / '.github/workflows/baseline.yml').read_text(encoding='utf-8'))
    rows, shared = [], set()
    for entry in workflow['jobs']['windows']['strategy']['matrix']['include']:
        found = options(entry['arguments'])
        if found.get('-testname') == GOVERNOR:
            continue
        rows.append((str(found.pop('-shardindex', '')), entry['shard'], found.pop('-buildfrontend', None)))
        shared.add(tuple(sorted(found.items())))
    common = dict(min(shared)) if len(shared) == 1 else {}
    count = str(common.pop('-shardcount', ''))
    if common != {'-excludetestname': GOVERNOR} or not count.isdigit():
        return None
    if sorted(index for index, _, _ in rows) != sorted(map(str, range(int(count)))):
        return None
    if [(index, build) for index, _, build in rows if build is not None] != [('0', True)]:
        return None
    return [name for _, name, _ in sorted(rows, key=lambda row: int(row[0]))]


def expected(root):
    return sorted(path.name for path in (root / 'backend/scripts').glob('Test-*.ps1') if path.name != GOVERNOR)


def order_parts(root):
    setups, failures = {}, []
    for path in sorted((root / 'backend/scripts').glob(ORDERS)):
        text = path.read_text(encoding='utf-8')
        setup = re.search(r"^\$Setup = '(\w+)'$", text, re.M)
        depth = re.search(r'^\$SplitDepth = (\d+)$', text, re.M)
        leaves = re.search(r'^\$Leaves = (\d+), (\d+)$', text, re.M)
        if not (setup and depth and leaves):
            failures.append(f'{path.name} must set $Setup, $SplitDepth and $Leaves = first, last')
            continue
        setups.setdefault(setup[1], []).append((int(leaves[1]), int(leaves[2]), int(depth[1]), path.name))
    for setup, parts in sorted(setups.items()):
        parts.sort()
        expected = 1
        for first, last, depth, name in parts:
            if depth != parts[0][2] or first != expected or (last and last < first):
                failures.append(f'{name}: the {setup} order parts must split at one depth and take leaves'
                                f' {expected} onward, each part starting where the last one ended')
                break
            expected = last + 1
        else:
            if parts[-1][1] != 0:
                failures.append(f'{parts[-1][3]}: the last {setup} order part must run to the end (last = 0)')
    return failures


def order_runs(folder):
    seen = {}
    for path in sorted(Path(folder).glob('**/Test-ProcessGovernorRestoreOrders*.stdout.log')):
        for line in path.read_text(encoding='utf-8-sig', errors='replace').splitlines():
            found = PARTS.search(line)
            if found:
                setup, _, first, last, walked, before, through = found.groups()
                seen.setdefault(setup, []).append((int(first), int(last), int(walked), before, through, path.name))
    failures = []
    for setup, parts in sorted(seen.items()):
        parts.sort()
        for (_, _, _, _, through, name), (_, _, _, before, _, after) in zip(parts, parts[1:]):
            if through != before:
                failures.append(f'{after} walked different {setup} leaves than {name} ran: the order parts did not cover the search exactly once')
    return failures


def check(root):
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    names = {path.name for path in (root / 'backend/scripts').glob('Test-*.ps1')}
    failures = [f'{TABLE}: {name} is not a backend/scripts suite' for name in table['testSeconds'] if name not in names]
    failures += order_parts(root)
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
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    loads, planned = plan(tests, len(shards), table) if shards else ([], [])
    ran = {}
    for path in sorted(Path(folder).glob('**/summary.json')):
        summary = json.loads(path.read_text(encoding='utf-8-sig'))
        index = summary['shardIndex']
        records = [test for test in summary['tests'] if test['test'] != GOVERNOR]
        if shards and records:
            seconds = sum(test['seconds'] for test in records)
            print(f'{shards[index]}: planned {loads[index] / 60:.1f} min, tests ran {seconds / 60:.1f} min')
        for test in records:
            ran.setdefault(test['test'], []).append(index)
    for name in sorted(set(tests) | set(ran)):
        where = ran.get(name, [])
        if len(where) != 1:
            failures.append(f'{name} ran in {len(where)} suites shards, not exactly one')
        elif shards and name not in planned[where[0]]:
            failures.append(f'{name} ran in {shards[where[0]]}, which was not planned for it')
    return failures + order_runs(folder)


if __name__ == '__main__':
    failures = coverage(ROOT, sys.argv[1]) if len(sys.argv) > 1 else check(ROOT)
    print('\n'.join(failures) or 'Baseline suites shards are within budget.')
    sys.exit(bool(failures))
