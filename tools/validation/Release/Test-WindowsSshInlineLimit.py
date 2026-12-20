import argparse
import base64
import hashlib
import importlib.util
import json
import re
from pathlib import Path
import subprocess
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument('--host', required=True)
parser.add_argument('--expected-machine', required=True)
parser.add_argument('--expected-sid', required=True)
parser.add_argument('--out', type=Path, required=True)
parser.add_argument('--refusal-only', action='store_true')
args = parser.parse_args()
args.out.mkdir(parents=True, exist_ok=False)
root = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('windows_ssh', root / 'tools/validation/windows_ssh.py')
w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)

def check_interactive_ledger_probe():
    frame_id = '0123456789abcdef0123456789abcdef'
    frame = r'C:\Staging\roo-industries-inline-probe-' + frame_id
    receipt = {'machine': 'PROBE', 'sid': 'S-1-5-21-0', 'frameId': frame_id, 'runRoot': frame,
               'stagingPath': frame + r'\source', 'manifestSha256': '0' * 64}
    sent = []
    def offline(host, machine, script, **unused):
        sent.append(script)
        return subprocess.CompletedProcess([], 0, 'NO_FRAME_LEDGER', '')
    real, w.invoke = w.invoke, offline
    try:
        w.interactive('must-not-connect.invalid', 'PROBE', receipt, 'probe.ps1', {}, 1)
    finally:
        w.invoke = real
    probe, setup = sent
    assert 'function Get-CanonicalFramePath(' in probe
    assert 'public static class Native' in probe
    assert receipt['stagingPath'] not in probe
    assert setup.index('$m=Assert-SourceSnapshot') < setup.index(". '" + receipt['stagingPath'])

check_interactive_ledger_probe()
machine = args.expected_machine
host = 'must-not-connect.invalid' if args.refusal_only else args.host
guard = "$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'\n" + f"if ($env:COMPUTERNAME -ine {w.ps_literal(machine)}) {{throw 'Unexpected Windows computer'}}\n"
proof = {'passed': False, 'checks': [], 'toolHash': hashlib.sha256(Path(w.__file__).read_bytes()).hexdigest()}

def sized(body, size, character=' '):
    count = size - len((guard + body).encode())
    return body + character * (count // len(character.encode())) + ' ' * (count % len(character.encode()))

def chain_payloads():
    offline = 'must-not-connect.invalid'
    sizes, label = [], ['']
    original_invoke, original_transport = w.invoke, w.run_transport
    def measured(host, machine, script, *rest, **options):
        text = guard + script
        copies = text.count('namespace RooIndustriesValidationOwnership') + sum(base64.b64decode(blob).decode('utf-8-sig', 'replace').count('namespace RooIndustriesValidationOwnership') for blob in re.findall(r"FromBase64String\('([A-Za-z0-9+/=]+)'\)", text))
        sizes.append({'action': label[0], 'bytes': len(text.encode()), 'nativeCopies': copies})
        try:
            return original_invoke(host, machine, script, *rest, **options)
        except ValueError as error:
            sizes[-1]['refused'] = str(error)
            raise
    def transport(host, program, arguments, **options):
        assert host == offline
        script = base64.b64decode(options['input']).decode() if program == 'ssh' else ''
        stdout = 'NO_FRAME_LEDGER' if "'NO_FRAME_LEDGER'" in script else json.dumps({'machine': machine, 'admin': True}) if 'GetTempPath' in script else json.dumps({'sid': args.expected_sid}) if '@{sid=' in script else ''
        return subprocess.CompletedProcess(arguments, 0, stdout, '')
    w.invoke, w.run_transport = measured, transport
    try:
        def action(name, call):
            label[0] = name
            try:
                return call()
            except ValueError:
                if 'refused' not in sizes[-1]:
                    raise
        action('inspect', lambda: w.inspect(offline, machine))
        receipt = action('upload', lambda: w.upload(offline, machine, 'roo-industries-final-run', True, 'C:\\RooBuild'))
        action('verify-source', lambda: w.verify_source(offline, machine, receipt))
        action('host-lease', lambda: w.enter_host_lease(offline, machine, receipt))
        stage, run_root = receipt['stagingPath'], receipt['runRoot']
        common = {'Source': stage, 'Evidence': run_root + '\\evidence', 'BackupRoot': run_root + '\\recovery'}
        old, new = run_root + '\\old\\setup.exe', run_root + '\\release\\setup.exe'
        phases = [('preflight', {}), ('validators', {}), ('release-build', {'BuildOutput': run_root + '\\release'}), ('install-old', {'OldInstaller': old}),
                  ('upgrade', {'NewInstaller': new, 'PayloadHashes': run_root + '\\evidence\\payload-hashes.json'}), ('static-checks', {}), ('setup-fallbacks', {}),
                  ('install-other', {'OtherInstaller': new, 'Label': 'fresh'}), ('uninstall', {}), ('summary', {}), ('cleanup', {})]
        phases += [('scenario ' + name, {'Scenario': name}) for name in ('loadtimes', 'invalidation', 'modes', 'migration-before', 'migration-after', 'migration-undo-blocker', 'migration-timer-on', 'migration-clm-remove', 'permissions', 'hardware', 'launchers', 'launchers-session', 'override', 'incomplete')]
        for name, extra in phases:
            action(name, lambda: w.interactive(offline, machine, receipt, 'tools\\validation\\Release\\Invoke-IntegrationVerification.ps1', dict({'Phase': name.split(' ')[0]}, **common, **extra), 60))
        action('gi', lambda: w.interactive(offline, machine, receipt, 'tools\\validation\\Governor\\Test-GovernorInstalled.ps1', {'Phase': 'initialize', 'GIWork': run_root + '\\gi-' + receipt['frameId'], 'Source': stage, 'SourceManifestSha256': receipt['manifestSha256'], 'FixtureId': receipt['frameId'], 'OwnerSha256': ''}, 10))
        action('screen', lambda: w.interactive(offline, machine, receipt, 'tools\\validation\\Governor\\Capture-GovernorUi.ps1', {'Name': 'games', 'Page': 'Games'}, 3))
    finally:
        w.invoke, w.run_transport = original_invoke, original_transport
    return sizes

try:
    payloads = chain_payloads()
    proof['chainPayloads'] = payloads
    for payload in payloads:
        print(f"{payload['action']}: {payload['bytes']} bytes, {payload['nativeCopies']} native copies" + (' REFUSED' if 'refused' in payload else ''))
    assert not [p for p in payloads if 'refused' in p or p['bytes'] > 65536], 'A booking chain action builds an inline script over 65536 bytes'
    assert not [p for p in payloads if p['nativeCopies'] > 1], 'A booking chain action carries the ownership native section more than once'
    for size, character in [(65537, ' '), (65537, 'é'), (178205, ' ')]:
        script = sized("throw 'Oversized input must never execute'\n", size, character)
        started = time.monotonic()
        try:
            w.invoke(host, machine, script)
        except ValueError as error:
            if '65536' not in str(error) or 'protected file' not in str(error):
                raise
        else:
            raise AssertionError('Oversized inline script was accepted')
        proof['checks'].append({'bytes': len((guard + script).encode()), 'character': character, 'refused': True, 'seconds': time.monotonic() - started})
    if not args.refusal_only:
        frame = 'C:\\RooBuild\\inline-limit-' + uuid.uuid4().hex
        p = w.ps_literal
        w.invoke(host, machine, w.REMOTE_GUARDS + f"\nif([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -cne {p(args.expected_sid)}){{throw 'SID differs'}};New-ProtectedFrame {p(frame)}")
        proof['frame'] = frame
        boundary = sized(f"[IO.File]::WriteAllText({p(frame + '/boundary.txt')},'MAX');'PASS exact inline boundary'\n", 65536)
        started = time.monotonic()
        boundary_result = w.invoke(host, machine, boundary)
        assert 'PASS exact inline boundary' in boundary_result.stdout
        proof['checks'].append({'bytes': len((guard + boundary).encode()), 'accepted': True, 'seconds': time.monotonic() - started})
        bulk = sized(f"[IO.File]::WriteAllText({p(frame + '/bulk.txt')},'FILE');'PASS protected bulk file'\n", 178205)
        payload = args.out / 'bulk.ps1'
        payload.write_text(guard + bulk)
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        remote = frame.replace('\\', '/') + '/bulk.ps1'
        subprocess.run(['scp', *w.SSH_OPTIONS, str(payload), host + ':' + remote], capture_output=True, text=True, check=True)
        result = w.invoke(host, machine, w.REMOTE_GUARDS + f"\nAssert-ProtectedFrame {p(frame)};if((Get-FileHash -LiteralPath {p(remote)}).Hash -ine {p(digest)}){{throw 'Bulk hash differs'}};& {p(remote)};if([IO.File]::ReadAllText({p(frame + '/boundary.txt')}) -cne 'MAX' -or [IO.File]::ReadAllText({p(frame + '/bulk.txt')}) -cne 'FILE'){{throw 'Markers differ'}};'PASS both native markers'")
        assert 'PASS both native markers' in result.stdout and 'PASS protected bulk file' in result.stdout
        proof['checks'].append({'fileBytes': payload.stat().st_size, 'fileHash': digest, 'accepted': True})
    proof['passed'] = True
finally:
    (args.out / 'proof.json').write_text(json.dumps(proof, indent=2))
print(json.dumps(proof, indent=2))
