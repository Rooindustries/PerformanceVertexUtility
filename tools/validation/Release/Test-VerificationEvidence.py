import argparse
import json
import os
import re
import shlex
import sys
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--pwsh', required=True)
parser.add_argument('--out', required=True, type=Path)
args = parser.parse_args()
runner = Path(__file__).with_name('Invoke-IntegrationVerification.ps1')
args.out.mkdir(parents=True, exist_ok=True)
cases = {
    'complete': ('2026-10-01T00:00:00Z PASS setup-fallbacks exit 0\n', 0),
    'missing': (None, 1),
    'empty': ('', 1),
    'missing-required': ('2026-10-01T00:00:00Z PASS unrelated check\n', 1),
    'failure': ('2026-10-01T00:00:00Z PASS setup-fallbacks exit 0\n2026-10-01T00:00:01Z FAIL exact adverse state\n', 1),
    'skipped': ('2026-10-01T00:00:00Z PASS setup-fallbacks exit 0\n2026-10-01T00:00:01Z SKIPPED required probe\n', 1),
    'not-run': ('2026-10-01T00:00:00Z PASS setup-fallbacks exit 0\n2026-10-01T00:00:01Z NOT RUN required probe\n', 1),
    'fatal-after-pass': ('2026-10-01T00:00:00Z PASS setup-fallbacks exit 0\n2026-10-01T00:00:01Z FATAL System.IO.IOException\n', 1),
}
core_skip = 'SKIP Timer startup in ConstrainedLanguage: the check sets a machine-wide app control policy, so it runs only on a GitHub-hosted runner'
share_skip = 'SKIP A game picked through a mapped network drive (file sharing, the Server service, is off on this PC; run with -StartFileSharing to include it)'
needles = re.findall(r"'([^']+)'", re.search(r"^    'validators'=@\((.*)\)$", runner.read_text(encoding='utf-8-sig'), re.M).group(1))
def validators_log(skip, extra=''):
    rows = [f'2026-10-01T00:00:00Z PASS {needle} :: ok' for needle in needles if needle != 'optimizer-core exit 0']
    return '\n'.join(rows) + f'\n2026-10-01T00:00:01Z SKIP optimizer-core exit 0 in 208 s; PASS lines 1134, FAIL lines 0, SKIP lines 1; last line: PASS x :: {skip}\n' + extra
summary_cases = {
    'known-skip': (validators_log(core_skip), 0),
    'unknown-skip': (validators_log('SKIP Timer startup in ConstrainedLanguage: the app control policy that sets the mode needs an administrator session'), 1),
    'known-skip-other-suite': (validators_log(share_skip), 1),
    'known-skip-with-failure': (validators_log(core_skip, '2026-10-01T00:00:02Z FAIL protected-sessions exit 0 :: FAIL x\n'), 1),
}
suite_cases = {
    'suite-known-skip': ('optimizer-core', f"'PASS a';'{core_skip}'", 'SKIP', False),
    'suite-unknown-skip': ('optimizer-core', "'PASS a';'SKIP an unnamed check'", 'FAIL', False),
    'suite-known-skip-with-failure': ('optimizer-core', f"'PASS a';'{core_skip}';'FAIL b'", 'FAIL', False),
    'suite-known-skip-nonzero-exit': ('optimizer-core', f"'PASS a';'{core_skip}';$global:LASTEXITCODE=1", 'FAIL', False),
    'suite-known-skip-other-suite': ('tweaks', f"'PASS a';'{share_skip}'", 'FAIL', False),
    'suite-known-skip-guard-data-change': ('optimizer-core', f"[IO.Directory]::CreateDirectory((Join-Path $local 'RooIndustriesOptimizationSuite'))|Out-Null;[IO.File]::WriteAllText((Join-Path $local 'RooIndustriesOptimizationSuite\\guard-fixture.txt'),'fixture');'PASS a';'{core_skip}'", 'FAIL', True),
}

def powershell_literal(value):
    return "'" + value.replace("'", "''") + "'"

def recovery_redaction_body(profile, user, machine, text, expected, dns=''):
    return "\n".join((
        f"$env:USERPROFILE={powershell_literal(profile)}",
        f"$env:USERNAME={powershell_literal(user)}",
        f"$env:COMPUTERNAME={powershell_literal(machine)}",
        f"$actual=Protect-RecoveryText {powershell_literal(text)} -DnsHostName {powershell_literal(dns)}",
        f"if($actual -cne {powershell_literal(expected)}){{throw 'Recovery text differs from the expected redaction'}}",
        "'PASS recovery text redaction'",
    ))

for name, profile, user, machine, text, expected in (
    ('suite-redaction-apostrophe-powershell-51', '', "privacyzebra'quokka", '', r'identity=privacyzebra\u0027quokka; unrelated=keep', 'identity=<user>; unrelated=keep'),
    ('suite-redaction-apostrophe-powershell-7', '', "privacyotter'lynx", '', "identity=privacyotter'lynx; unrelated=keep", 'identity=<user>; unrelated=keep'),
    ('suite-redaction-json-apostrophe-escape', '', 'privacyzebra', '', r'a=\u0027privacyzebra\u0027', r'a=\u0027<user>\u0027'),
    ('suite-redaction-json-angle-escape', '', 'privacyotter', '', r'a=\u003cprivacyotter\u003e', r'a=\u003c<user>\u003e'),
    ('suite-redaction-ampersand-positive-control', '', 'privacybadger', '', 'a=&privacybadger', 'a=&<user>'),
    ('suite-redaction-newline-escape', '', 'privacylynx', '', r'x\nprivacylynx', r'x\n<user>'),
    ('suite-redaction-tab-escape', '', 'privacycougar', '', r'x\tprivacycougar', r'x\t<user>'),
    ('suite-redaction-carriage-return-escape', '', 'privacyfalcon', '', r'x\rprivacyfalcon', r'x\r<user>'),
    ('suite-redaction-json-angle-escape-uppercase', '', 'privacyyak', '', r'a=\u003Cprivacyyak\u003E', r'a=\u003C<user>\u003E'),
    ('suite-redaction-hex-apostrophe-escape', '', 'privacyotter', '', r'a=\x27privacyotter\x27', r'a=\x27<user>\x27'),
    ('suite-redaction-html-entity-positive-control', '', 'privacybadger', '', r'a=&lt;privacybadger&gt;', r'a=&lt;<user>&gt;'),
    ('suite-redaction-angle-positive-control', '', 'privacylynx', '', 'a=<privacylynx>', 'a=<<user>>'),
    ('suite-redaction-literal-apostrophe-positive-control', '', 'privacycougar', '', "a='privacycougar'", "a='<user>'"),
    ('suite-redaction-machine-after-escape', '', 'privacyunused', 'privacyfalcon-PC', r"host=\u0027privacyfalcon-PC\u0027", r"host=\u0027<machine>\u0027"),
    ('suite-redaction-machine-user-prefix', '', 'privacyotter', 'privacyotter-PC', 'host=privacyotter-PC', 'host=<machine>'),
    ('suite-redaction-machine-user-substring', '', 'privacyfox', 'LAB-privacyfox-PC', 'host=LAB-privacyfox-PC', 'host=<machine>'),
    ('suite-redaction-identity-tie-order', 'privacyyak', 'privacyyak', 'privacyyak', 'host=privacyyak', 'host=<profile>'),
    ('suite-redaction-profile-json-path', r"C:\Users\Client\privacyfox'badger", '', '', r'path=C:\\Users\\Client\\privacyfox\u0027badger\\Documents\\note.txt; unrelated=keep', r'path=<profile>\\Documents\\note.txt; unrelated=keep'),
    ('suite-redaction-escaped-users-segment', r'C:\Users\Client\privacycurrent', 'privacycurrent', 'privacy-machine', r'path=C:\\\u0055sers\\privacyotter\u0027lynx\\Documents; unrelated=keep', r'path=C:\\\u0055sers\\<user>\\Documents; unrelated=keep'),
    ('suite-redaction-unrelated-content', r'C:\Users\Client\privacycurrent', 'privacycurrent', 'privacy-machine', 'unrelated evidence remains byte-for-byte', 'unrelated evidence remains byte-for-byte'),
    ('suite-redaction-sid-overlap', '', '11', '', 'id=S-1-5-21-111111111-222222222-333333333-1001', 'id=<sid>'),
    ('suite-redaction-users-single-letter', '', 's', '', r'path=C:\\Users\\client\\x', r'path=C:\\Users\\<user>\\x'),
    ('suite-redaction-users-suffix', '', 'ers', '', r'path=C:\\Users\\client\\x', r'path=C:\\Users\\<user>\\x'),
    ('suite-redaction-ampersand-escape', '', 'privacybadger', '', r'a=\u0026privacybadger', r'a=\u0026<user>'),
):
    suite_cases[name] = ('recovery-redaction', recovery_redaction_body(profile, user, machine, text, expected), 'PASS', False)

for name, profile, user, machine, dns, text, expected in (
    ('suite-redaction-dns-machine-longer', '', '', 'PRIVACY-WORKSTA', 'privacy-workstation01', 'host=privacy-workstation01; unrelated=keep', 'host=<machine>; unrelated=keep'),
    ('suite-redaction-dns-machine-equal', '', '', 'PRIVACY-PC', 'privacy-pc', 'host=privacy-pc; unrelated=keep', 'host=<machine>; unrelated=keep'),
):
    suite_cases[name] = ('recovery-redaction', recovery_redaction_body(profile, user, machine, text, expected, dns), 'PASS', False)

long_run_text = 'a' + '\\' * 20000 + 'b'
long_run_body = "\n".join((
    "$env:USERPROFILE=''",
    "$env:USERNAME=''",
    "$env:COMPUTERNAME=''",
    f"$text={powershell_literal(long_run_text)}",
    "$timer=[Diagnostics.Stopwatch]::StartNew()",
    "$actual=Protect-RecoveryText $text -DnsHostName ''",
    "$timer.Stop()",
    "if($actual -cne $text){throw 'Recovery text differs from the expected redaction'}",
    "if($timer.Elapsed.TotalMilliseconds -gt 1000){throw ('Recovery text redaction exceeded 1000 ms: '+$timer.Elapsed.TotalMilliseconds.ToString('F3')+' ms')}",
    "'PASS recovery text long backslash run elapsed='+$timer.Elapsed.TotalMilliseconds.ToString('F3')+' ms'",
))
suite_cases['suite-redaction-long-backslash-run'] = ('recovery-redaction', long_run_body, 'PASS', False)

failures = []
with tempfile.TemporaryDirectory(prefix='roo-verification-evidence-') as scratch:
    env = os.environ | {name: scratch for name in ('TEMP', 'USERPROFILE', 'PROGRAMFILES' if os.name == 'nt' else 'ProgramFiles')}
    for name, (content, expected) in cases.items():
        evidence = Path(scratch) / name
        evidence.mkdir()
        if content is not None:
            (evidence / 'setup-fallbacks.log').write_text(content, newline='\n')
        result = subprocess.run([args.pwsh, '-NoProfile', '-File', str(runner), '-Phase', 'summary', '-Evidence', str(evidence), '-Expect', 'setup-fallbacks'], env=env, text=True, capture_output=True)
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr)
        passed = result.returncode == expected
        print(f'{"PASS" if passed else "FAIL"} {name}: exit={result.returncode} expected={expected}')
        if not passed:
            failures.append(name)
    for name, (content, expected) in summary_cases.items():
        evidence = Path(scratch) / name
        evidence.mkdir()
        (evidence / 'validators.log').write_text(content, newline='\n')
        result = subprocess.run([args.pwsh, '-NoProfile', '-File', str(runner), '-Phase', 'summary', '-Evidence', str(evidence), '-Expect', 'validators'], env=env, text=True, capture_output=True)
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr)
        shown = f'SKIP phase validators ran the check: optimizer-core exit 0 :: optimizer-core exit 0 in 208 s' in result.stdout and core_skip in result.stdout
        passed = result.returncode == expected and (shown or expected == 1) and 'PASS phase validators ran the check: optimizer-core exit 0' not in result.stdout
        print(f'{"PASS" if passed else "FAIL"} {name}: exit={result.returncode} expected={expected} skip shown={shown}')
        if not passed:
            failures.append(name)
    loader = "\n".join((
        "$ast=[Management.Automation.Language.Parser]::ParseFile($env:RUNNER,[ref]$null,[ref]$null)",
        "$names=@('Log','Check','Skip','Resolve-SkipRules','Get-DataFolderState','Run','Protect-RecoveryText')",
        "$functions=@($ast.FindAll({",
        "    param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and",
        "        $x.Name -in $names",
        "},$true))",
        "$functionNames=@($functions|ForEach-Object {$_.Name}|Select-Object -Unique)",
        "if($functions.Count -ne $names.Count -or $functionNames.Count -ne $names.Count){throw 'Missing functions'}",
        "foreach($function in $functions){. ([scriptblock]::Create($function.Extent.Text))}",
        "$skipNames=@('$knownSkips','$captureSkipSuffix','$captureEnvironmentPattern')",
        "$assignments=@($ast.EndBlock.Statements|Where-Object {",
        "    $_ -is [Management.Automation.Language.AssignmentStatementAst] -and",
        "        $_.Left.Extent.Text -cin $skipNames",
        "})",
        "if($assignments.Count -ne $skipNames.Count -or",
        "    @($assignments.Left.Extent.Text|Select-Object -Unique).Count -ne $skipNames.Count){throw 'Skip rules'}",
        "foreach($assignment in $assignments){. ([scriptblock]::Create($assignment.Extent.Text))}",
        "$Phase='validators';$Evidence=$env:EVIDENCE;$log=Join-Path $Evidence 'validators.log';$script:Failures=0;$local=$env:USERPROFILE;$markerKey='HKEY_CURRENT_USER\\Software\\RooIndustriesGuardEvidence-'+[Guid]::NewGuid().ToString('N');",
    ))
    for name, (suite, body, expected, guard_data) in suite_cases.items():
        evidence = Path(scratch) / name
        evidence.mkdir()
        guard = ' -GuardData' if guard_data else ''
        result = subprocess.run([args.pwsh, '-NoProfile', '-Command', loader + f"Run '{suite}' {{{body}}}{guard}|Out-Null;'failures='+$script:Failures"], env=env | {'RUNNER': str(runner), 'EVIDENCE': str(evidence)}, text=True, capture_output=True)
        log = (evidence / 'validators.log').read_text(encoding='utf-8-sig') if (evidence / 'validators.log').exists() else ''
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr + log)
        lines = [line.split(' ', 1)[1] for line in log.splitlines() if ' ' in line]
        expected_failures = int(expected == 'FAIL') + int(guard_data)
        outcome = 'PASS' if lines and all(line.startswith(f'PASS {suite} exit 0 ') for line in lines) and 'failures=0' in result.stdout else 'SKIP' if lines and all(line.startswith(f'SKIP {suite} exit 0 ') for line in lines) and 'failures=0' in result.stdout else 'FAIL' if any(line.startswith(f'FAIL {suite} exit ') for line in lines) and f'failures={expected_failures}' in result.stdout else 'other'
        suite_output = (evidence / ('validators-' + suite + '.txt')).read_text(encoding='utf-8-sig') if (evidence / ('validators-' + suite + '.txt')).exists() else ''
        guard_counted = not guard_data or ('PASS lines 1, FAIL lines 1, SKIP lines 1' in log and 'FAIL ' not in suite_output and not any(line.startswith(f'SKIP {suite} exit 0 ') for line in lines))
        passed = result.returncode == 0 and outcome == expected and guard_counted and (expected != 'SKIP' or all(line.endswith(' :: ' + core_skip) for line in lines))
        print(f'{"PASS" if passed else "FAIL"} {name}: outcome={outcome} expected={expected}')
        if not passed:
            failures.append(name)
    baseline = {'backupFormat': 3, 'appFolder': False, 'uninstallEntries': [], 'localSiblings': [], 'tasks': [], 'productKeys': [], 'enableTransparency': '<absent>', 'ifeoProbeKey': False, 'downloadBlockerFolder': False, 'userEnvironmentNames': [], 'tweakStateKey': '<absent>', 'rooHklmFingerprint': '<absent>', 'hypervisorlaunchtype': '', 'vbsStatus': '', 'vbsRunning': '', 'rebootPendingCbs': False, 'rebootRequiredUpdate': False, 'pendingFileRenames': '', 'machineKeys': '[]'}
    hosted = env | {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted'}
    for name, state, refusal in [('missing-baseline', None, 'No baseline machine-state.json'), ('historical-baseline', baseline | {'backupFormat': 1}, 'Historical backup format requires'), ('foreign-installation', baseline | {'appFolder': True, 'uninstallEntries': ['existing_is1']}, 'The as-found installation has no verified rollback source'), ('incomplete-baseline', {'backupFormat': 3}, 'The baseline is incomplete'), ('missing-original-backup', baseline | {'localSiblings': ['RooIndustriesOptimizationSuite']}, 'The backup of RooIndustriesOptimizationSuite is missing')]:
        evidence = Path(scratch) / name
        backup = Path(scratch) / (name + '-backup')
        backup.mkdir()
        if state is not None:
            (backup / 'machine-state.json').write_text(json.dumps(state))
        sentinel = backup / 'keep-original.txt'
        sentinel.write_text('original bytes')
        result = subprocess.run([args.pwsh, '-NoProfile', '-File', str(runner), '-Phase', 'cleanup', '-Evidence', str(evidence), '-BackupRoot', str(backup)], env=hosted, text=True, capture_output=True)
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr)
        passed = result.returncode == 1 and sentinel.read_text() == 'original bytes' and 'FAIL unhandled exception' in result.stdout and refusal in result.stdout
        print(f'{"PASS" if passed else "FAIL"} {name}: exit={result.returncode} original preserved={sentinel.exists()}')
        if not passed:
            failures.append(name)
    refusal = '-BackupRoot must lie outside the evidence folder and, if it lies inside the frame, directly under the frame root.'
    for name, nested, mode in [('backup-inside-evidence', 'backup', ''), ('backup-nested-in-frame', 'nested', 'frame'), ('backup-in-relative-evidence', 'evidence', 'relative')]:
        root = Path(scratch) / name
        (root / nested).mkdir(parents=True)
        sentinel = root / nested / 'keep-original.txt'
        sentinel.write_text('original bytes')
        backup = root / nested / 'backup' if mode else root / 'backup'
        launch = {'': ['-File', str(runner), '-Phase', 'cleanup', '-Evidence', str(root), '-BackupRoot', str(backup)], 'frame': ['-File', str(runner), '-Phase', 'cleanup', '-BackupRoot', str(backup)], 'relative': ['-Command', 'Set-Location -LiteralPath $env:CASE_ROOT; & $env:RUNNER -Phase cleanup -Evidence evidence -BackupRoot $env:CASE_BACKUP; exit $LASTEXITCODE']}[mode]
        result = subprocess.run([args.pwsh, '-NoProfile', *launch], cwd=scratch, env=env | {'RUNNER': str(runner), 'CASE_ROOT': str(root), 'CASE_BACKUP': str(backup)} | ({'ROO_INDUSTRIES_HARNESS_ROOT': str(root)} if mode == 'frame' else {}), text=True, capture_output=True)
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr)
        passed = result.returncode == 1 and 'FAIL unhandled exception' in result.stdout and refusal in result.stdout and sentinel.read_text() == 'original bytes' and sorted(str(p.relative_to(root)) for p in root.rglob('*')) == sorted([nested, str(Path(nested) / 'keep-original.txt')])
        print(f'{"PASS" if passed else "FAIL"} {name}: exit={result.returncode} original preserved={sentinel.exists()}')
        if not passed:
            failures.append(name)
    driver = runner.with_name('Run-FinalVerification.sh')
    git = Path(os.environ.get('ProgramFiles', '')) / 'Git'
    if os.name == 'nt' and not (git / 'bin' / 'bash.exe').is_file():
        raise SystemExit('Git Bash is missing from %ProgramFiles%\\Git; the driver cases need it.')
    bash_env = {'PATH': os.pathsep.join((str(git / 'usr' / 'bin'), env['PATH']))} if os.name == 'nt' else {}
    bash = str(git / 'bin' / 'bash.exe') if bash_env else 'bash'
    adapter = Path(scratch) / 'python-adapter'
    adapter.write_text(f'#!/bin/sh\ncase "$1" in */windows_ssh.py) touch "$TRANSPORT_MARK"; exit 1;; esac\nexec {shlex.quote(Path(sys.executable).as_posix())} "$@"\n', newline='\n')
    adapter.chmod(0o700)
    for name, command, expected, extra in [('transport-failure', ['phase', 'summary'], 1, {}), ('unknown-start-phase', ['all'], 2, {'FROM': 'unknown'})]:
        out = Path(scratch) / name
        out.mkdir()
        (out / 'stage.json').write_text(json.dumps({'machine': 'FIXTURE-ONLY', 'stagingPath': 'C:\\fixture\\source', 'runRoot': 'C:\\fixture', 'manifestSha256': '0' * 64, 'frameId': '0' * 32}))
        mark = out / 'transport-reached'
        result = subprocess.run([bash, driver.as_posix(), *command], env=env | bash_env | extra | {'OUT': out.as_posix(), 'HOST': 'fixture-only', 'MACHINE': 'FIXTURE-ONLY', 'PY': adapter.as_posix(), 'TRANSPORT_MARK': mark.as_posix()}, text=True, capture_output=True)
        (args.out / (name + '.txt')).write_text(result.stdout + result.stderr)
        passed = result.returncode == expected and mark.exists() == (name == 'transport-failure')
        print(f'{"PASS" if passed else "FAIL"} {name}: exit={result.returncode} expected={expected}')
        if not passed:
            failures.append(name)
raise SystemExit(bool(failures))
