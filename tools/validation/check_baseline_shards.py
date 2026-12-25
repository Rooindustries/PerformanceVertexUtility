import json
from pathlib import Path
import re
import sys
import tempfile

import yaml

ROOT = Path(__file__).resolve().parents[2]
TABLE = 'tools/scripts/baseline-shards.json'
GOVERNOR = 'Test-GovernorScenarios.ps1'
REFUSING = 'Test-CleanupRefusingVolume.ps1'
OWN = f'{REFUSING},{GOVERNOR}'
REFUSED = 'PASS The cleanup test volume refuses POSIX delete'
REFUSING_JOB = 'cleanup-refs'
JOBS = ('windows', 'windows-by-hand')
LAYOUT = (f'baseline.yml: every {" and ".join(JOBS)} row but -TestName {GOVERNOR} must run only -ExcludeTestName {OWN}'
          ' -ShardCount N -ShardIndex I, I = 0..N-1 once each, with -BuildFrontend on index 0 only, and job'
          f' {REFUSING_JOB} must run only -TestName {REFUSING} on windows-2022 before verify-shards')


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


def suites(root, job='windows'):
    workflow = yaml.safe_load((root / '.github/workflows/baseline.yml').read_text(encoding='utf-8'))
    jobs = workflow['jobs']
    runs = [step.get('run', '') for step in jobs.get(REFUSING_JOB, {}).get('steps', [])]
    refusing = [run for run in runs if 'Test-Baseline.ps1' in run]
    if (jobs.get(REFUSING_JOB, {}).get('runs-on') != 'windows-2022' or refusing != [rf'.\tools\scripts\Test-Baseline.ps1 -TestName {REFUSING}']
            or REFUSING_JOB not in jobs['verify-shards']['needs']):
        return None
    rows, shared = [], set()
    for entry in jobs[job]['strategy']['matrix']['include']:
        found = options(entry['arguments'])
        if found.get('-testname') == GOVERNOR:
            continue
        rows.append((str(found.pop('-shardindex', '')), entry['shard'], found.pop('-buildfrontend', None)))
        shared.add(tuple(sorted(found.items())))
    common = dict(min(shared)) if len(shared) == 1 else {}
    count = str(common.pop('-shardcount', ''))
    if common != {'-excludetestname': OWN} or not count.isdigit():
        return None
    if sorted(index for index, _, _ in rows) != sorted(map(str, range(int(count)))):
        return None
    if [(index, build) for index, _, build in rows if build is not None] != [('0', True)]:
        return None
    return [name for _, name, _ in sorted(rows, key=lambda row: int(row[0]))]


def expected(root):
    return sorted(path.name for path in (root / 'backend/scripts').glob('Test-*.ps1') if path.name not in (GOVERNOR, REFUSING))


def check(root):
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    names = {path.name for path in (root / 'backend/scripts').glob('Test-*.ps1')}
    failures = [f'{TABLE}: {name} is not a backend/scripts suite' for name in table['testSeconds'] if name not in names]
    layouts = [suites(root, job) for job in JOBS]
    if None in layouts:
        return failures + [LAYOUT]
    budget = table['budgetSeconds']
    planned = [item for shards in layouts for item in zip(shards, plan(expected(root), len(shards), table)[0])]
    for name, load in planned:
        if load > budget:
            failures.append(f'Baseline shard {name} plans {load / 60:.1f} min, over the {budget / 60:g} min budget'
                            f' ({TABLE}): add a suites shard or list a new suite\'s measured seconds')
    with tempfile.TemporaryDirectory() as folder:
        name = expected(root)[0]
        unstarted = {'test': name, 'exitCode': None, 'timedOut': True, 'timeoutSeconds': 0, 'seconds': 0, 'stdout': None, 'stderr': None}
        (Path(folder) / 'summary.json').write_text(json.dumps({'shardIndex': 0, 'tests': [unstarted]}), encoding='utf-8')
        if f'{name} ran in 0 suites shards, not exactly one' not in executed(root, folder):
            failures.append('Baseline shard coverage must not count a suite the job deadline left unstarted as run')
    return failures


def executed(root, folder, job='windows'):
    failures = []
    shards, tests = suites(root, job), expected(root)
    table = json.loads((root / TABLE).read_text(encoding='utf-8'))
    loads, planned = plan(tests, len(shards), table) if shards else ([], [])
    ran, refused = {}, 0
    for path in sorted(Path(folder).glob('**/summary.json')):
        summary = json.loads(path.read_text(encoding='utf-8-sig'))
        index = summary['shardIndex']
        if any(test['test'] == REFUSING for test in summary['tests']):
            log = path.with_name(Path(REFUSING).stem + '.stdout.log')
            refused += log.is_file() and REFUSED in log.read_text(encoding='utf-8-sig', errors='replace').splitlines()
        records = [test for test in summary['tests'] if test['test'] not in (GOVERNOR, REFUSING) and test['stdout'] is not None]
        if shards and records:
            seconds = sum(test['seconds'] for test in records)
            print(f'{shards[index]}: planned {loads[index] / 60:.1f} min, tests ran {seconds / 60:.1f} min')
        for test in records:
            ran.setdefault(test['test'], []).append(index)
    if refused != 1:
        failures.append(f'{REFUSING} ran on a volume that refuses POSIX delete {refused} times, not exactly once')
    for name in sorted(set(tests) | set(ran)):
        where = ran.get(name, [])
        if len(where) != 1:
            failures.append(f'{name} ran in {len(where)} suites shards, not exactly one')
        elif shards and name not in planned[where[0]]:
            failures.append(f'{name} ran in {shards[where[0]]}, which was not planned for it')
    return failures


if __name__ == '__main__':
    failures = check(ROOT) + executed(ROOT, *sys.argv[1:]) if len(sys.argv) > 1 else check(ROOT)
    print('\n'.join(failures) or 'Baseline suites shards are within budget.')
    sys.exit(bool(failures))
