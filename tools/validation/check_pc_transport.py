import os, runpy; runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vm_guard.py'))
import base64
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
FAKE = r'''#!/usr/bin/env bash
input=''
if [[ "$(basename "$0")" == ssh ]]; then input="$(cat)"; fi
python3 - "$(basename "$0")" "${ROO_INDUSTRIES_PC_TRANSPORT:-}" "$input" "$@" <<'PY' >> "$FAKE_TRANSPORT_LOG"
import json, sys
print(json.dumps({'program': sys.argv[1], 'marker': sys.argv[2], 'stdin': sys.argv[3], 'arguments': sys.argv[4:]}))
PY
if [[ "$(basename "$0")" == ssh ]]; then printf '%s\n' "${FAKE_SSH_OUTPUT:-}"; fi
'''


def payloads(call):
    for line in call['stdin'].splitlines():
        try:
            yield base64.b64decode(line, validate=True).decode('utf-8', errors='replace')
        except ValueError:
            continue


def run(work, name, command, output=''):
    log = work / (name + '.jsonl')
    log.touch()
    env = dict(os.environ, PATH=str(work / 'bin') + os.pathsep + os.environ['PATH'], FAKE_TRANSPORT_LOG=str(log), FAKE_SSH_OUTPUT=output,
               HOST='pc.invalid', MACHINE='TEST-PC', OUT=str(work / (name + '-out')), PY=sys.executable)
    env.pop('ROO_INDUSTRIES_VM_SESSION', None)
    result = subprocess.run(command, cwd=ROOT, env=env, capture_output=True, text=True, timeout=600)
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    return result, calls


def main():
    failures = []
    with tempfile.TemporaryDirectory(prefix='roo-industries-transport-') as folder:
        work = Path(folder)
        (work / 'bin').mkdir()
        for program in ('ssh', 'scp'):
            (work / 'bin' / program).write_text(FAKE)
            (work / 'bin' / program).chmod(0o755)
        receipt = work / 'receipt.json'
        receipt.write_text(json.dumps({'machine': 'TEST-PC', 'sid': 'S-1-5-21-1-2-3-1001', 'frameId': '0' * 32, 'runRoot': 'C:\\Temp\\roo-industries-check-' + '0' * 32,
                                       'stagingPath': 'C:\\Temp\\roo-industries-check-' + '0' * 32 + '\\source', 'manifestSha256': '0' * 64}))
        evidence = work / 'evidence'
        evidence.mkdir()
        (evidence / 'setup.jsonl').write_text(json.dumps({'command': ['x', 'powershell.exe -EncodedCommand AAAA']}) + '\n')
        (evidence / 'checks.json').write_text('[]')
        release = ROOT / 'tools/validation/Release'
        noise = '#' + base64.b64encode(os.urandom(65536)).decode()
        boundary, over = work / 'boundary.ps1', work / 'over.ps1'
        boundary.write_text(noise[:65536], encoding='utf-8')
        over.write_text(noise[:65537], encoding='utf-8')
        cases = [
            ('inline-limit-refusal', [sys.executable, str(release / 'Test-WindowsSshInlineLimit.py'), '--refusal-only', '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', '--expected-sid', 'S-1-5-21-1-2-3-1001', '--out', str(work / 'inline')], ''),
            ('payload', [sys.executable, str(release / 'Test-WindowsSshPayload.py'), '--out', str(work / 'payload'), '--receipt', str(receipt), '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', '--expected-sid', 'S-1-5-21-1-2-3-1001', '--case', 'direct-5446-guarded'], ''),
            ('payload-leftovers', [sys.executable, str(release / 'Test-WindowsSshPayloadLeftovers.py'), '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', '--receipt', str(receipt), '--evidence', str(evidence), '--out', str(work / 'leftovers.json')], ''),
            ('final-verification-fetch', ['bash', str(release / 'Run-FinalVerification.sh'), 'fetch', 'C:\\Temp\\evidence', str(work / 'fetched')], 'PLAIN'),
            ('inspect', [sys.executable, str(ROOT / 'tools/validation/windows_ssh.py'), '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', 'inspect'], ''),
            ('inline-limit-boundary', [sys.executable, str(ROOT / 'tools/validation/windows_ssh.py'), '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', 'run', str(boundary)], ''),
            ('inline-limit-over', [sys.executable, str(ROOT / 'tools/validation/windows_ssh.py'), '--host', 'pc.invalid', '--expected-machine', 'TEST-PC', 'run', str(over)], ''),
        ]
        for name, command, output in cases:
            result, calls = run(work, name, command, output)
            own = [call for call in calls if call['marker'] != 'windows_ssh']
            starts = sum('-StartSession' in text for call in calls for text in payloads(call))
            refused = 'Only windows_ssh.py reaches a PC' in result.stderr
            if own or refused:
                failures.append(f'{name} opened its own connection to the PC: ' + json.dumps((own or [result.stderr[-300:]])[0])[:300])
            if starts > 1:
                failures.append(f'{name} started {starts} validation VM sessions; a driver keeps one')
            first = next((index for index, call in enumerate(calls) if any("Assert-ShadowRoom $c @($t) 'Starting a validation VM session'" in text for text in payloads(call))), len(calls))
            if starts and any(call['program'] == 'scp' for call in calls[:first]):
                failures.append(f'{name} wrote into the validation VM cache before checking shadow copy room')
            folders = {found.group(1) for call in calls if call['program'] == 'scp' for found in [re.search(r'/transfer/([0-9a-f]{32})/[^/]+\.zip', ' '.join(call['arguments']))] if found}
            if starts and (not folders or not all(any(f'transfer\\{folder}\\mark.json' in text for text in payloads(calls[first])) for folder in folders)):
                failures.append(f'{name} put the session source in the cache outside a folder marked as its own')
            if name == 'inline-limit-refusal' and (calls or result.returncode):
                failures.append(f'{name} connected before refusing oversized input locally: {len(calls)} calls, exit {result.returncode}: {result.stderr[-300:]}')
            if name == 'inline-limit-boundary' and (result.returncode or not any('Invoke-InValidationSession' in text for call in calls for text in payloads(call))):
                failures.append(f'{name} refused a 65536-byte script that does not compress: exit {result.returncode}: {result.stderr[-300:]}')
            if name == 'inline-limit-over' and (calls or not result.returncode or '65536' not in result.stderr):
                failures.append(f'{name} did not refuse a 65537-byte script before connecting: {len(calls)} calls, exit {result.returncode}: {result.stderr[-300:]}')
            print(f'{name}: {len(calls)} transport calls, all through windows_ssh.py: {not own and not refused}, sessions started: {starts}, exit {result.returncode}')
    for failure in failures:
        print('FAIL ' + failure)
    print('PC transport check: ' + ('PASS' if not failures else f'{len(failures)} failures'))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
