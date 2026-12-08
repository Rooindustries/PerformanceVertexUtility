"""Stage this checkout on a Windows test PC, run the missing-command checks and film the Defender row with Defender's PowerShell module hidden, or with a Defender module that fails to load."""
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import windows_ssh as windows

CHECKS = r"""
$ErrorActionPreference='Continue'
$source=__SOURCE__
Set-Location -LiteralPath $source
$env:MSBUILDDISABLENODEREUSE='1';$env:DOTNET_CLI_USE_MSBUILD_SERVER='0';$env:DOTNET_CLI_TELEMETRY_OPTOUT='1';$env:UseSharedCompilation='false'
$dotnet=@((Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\dotnet.exe'),(Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'),(Join-Path $env:ProgramFiles 'dotnet\dotnet.exe')|Where-Object {Test-Path -LiteralPath $_ -PathType Leaf}|Where-Object {@(& $_ --list-sdks 2>$null).Count}|Select-Object -First 1)[0]
& (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $source 'backend\scripts\Test-WindowsControlOutput.ps1') 2>&1
'ROO_INDUSTRIES_CHECK output '+$LASTEXITCODE
& (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $source 'backend\scripts\Test-OptimizerCore.ps1') -DotNetPath $dotnet -Area control-reads 2>&1
'ROO_INDUSTRIES_CHECK control-reads '+$LASTEXITCODE
& $dotnet run --project (Join-Path $source 'tools\validation\WindowsTweaksUi\WindowsTweaksUi.csproj') --configuration Release --disable-build-servers -- --freshness 2>&1
'ROO_INDUSTRIES_CHECK freshness '+$LASTEXITCODE
"""


def lease(args, receipt):
    deadline = time.monotonic() + args.lease_minutes * 60
    while True:
        try:
            return windows.enter_host_lease(args.host, args.expected_machine, receipt)
        except subprocess.CalledProcessError as error:
            text = (error.stdout or '') + (error.stderr or '')
            if 'leased by frame' not in text or time.monotonic() > deadline:
                raise
            print('host lease busy; waiting', flush=True)
            time.sleep(60)


def encode(capture: Path, frames: Path, output: Path):
    rows = json.loads(capture.read_text(encoding='utf-8-sig'))['data']['frames']
    listing = frames / 'frames.txt'
    lines = []
    for row in rows:
        lines += [f"file '{row['file']}'", f"duration {max(float(row['duration']), 0.04):.3f}"]
    lines.append(f"file '{rows[-1]['file']}'")
    listing.write_text('\n'.join(lines) + '\n')
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', str(listing), '-vf', 'scale=trunc(min(iw\\,1920)/2)*2:-2', '-r', '30',
                    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '20', '-movflags', '+faststart', str(output)], check=True, timeout=600)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', required=True)
    parser.add_argument('--expected-machine', required=True)
    parser.add_argument('--label', required=True)
    parser.add_argument('--out-dir', type=Path, required=True)
    parser.add_argument('--parent', required=True, choices=[r'C:\RooBuild'], help=r'Staging parent; frames are staged only under C:\RooBuild')
    parser.add_argument('--lease-minutes', type=float, default=40)
    parser.add_argument('--skip-checks', action='store_true')
    parser.add_argument('--before-fix', action='store_true', help='Expect the row as it read before the fix')
    parser.add_argument('--broken-module', action='store_true', help="Put a Defender module that fails to load on the app's module path")
    parser.add_argument('--reads', action='store_true', help='Expect the row to read its real value from Windows')
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=False)
    receipt = windows.upload_frame(args.host, args.expected_machine, 'roo-industries-ur', True, args.parent)
    (args.out_dir / 'frame.json').write_text(json.dumps(receipt, indent=2))
    output = None
    failure = None
    try:
        lease(args, receipt)
        prepare = '. ' + windows.ps_literal(receipt['stagingPath'] + r'\tools\validation\Update\Harness.Common.ps1')
        prepare += '; Open-HarnessRun ' + ' '.join(windows.ps_literal(receipt[key]) for key in ('runRoot', 'frameId', 'manifestSha256', 'frameId'))
        prepare += '; Initialize-HarnessBuildFolders ' + windows.ps_literal(receipt['stagingPath'])
        prepare += '; Ensure-HarnessOutputDirectory ' + windows.ps_literal(receipt['stagingPath'] + r'\backend\bin')
        windows.invoke(args.host, args.expected_machine, prepare, timeout=windows.SOURCE_TIMEOUT)
        if not args.skip_checks:
            checks = windows.invoke(args.host, args.expected_machine, CHECKS.replace('__SOURCE__', windows.ps_literal(receipt['stagingPath'])), timeout=1800)
            (args.out_dir / 'checks.log').write_text(checks.stdout)
            print('\n'.join(line for line in checks.stdout.splitlines() if line.startswith(('PASS', 'FAIL', 'ROO_INDUSTRIES_CHECK', 'Completed', 'Exception'))), flush=True)
            markers = [line.split() for line in checks.stdout.splitlines() if line.startswith('ROO_INDUSTRIES_CHECK')]
            expected = {'output', 'control-reads', 'freshness'}
            if (len(markers) != len(expected)
                    or any(len(marker) != 3 or marker[1] not in expected or marker[2] != '0' for marker in markers)
                    or {marker[1] for marker in markers} != expected):
                raise RuntimeError('Remote checks failed or returned incomplete results: ' + json.dumps(markers))
        try:
            output = windows.interactive_frame(args.host, args.expected_machine, receipt, 'tools/validation/WindowsTweaksUi/Capture-UnavailableRow.ps1',
                                               {'Source': receipt['stagingPath'], 'OutRoot': receipt['runRoot'] + r'\capture', 'Label': args.label,
                                                **({'BeforeFix': True} if args.before_fix else {}), **({'BrokenModule': True} if args.broken_module else {}),
                                                **({'Reads': True} if args.reads else {})}, 30).stdout
        except subprocess.CalledProcessError as error:
            output = error.stdout or ''
            raise
    except BaseException as error:
        failure = error

    def marker():
        return next((line.split(' ', 2) for line in (output or '').splitlines() if line.startswith('ROO_INDUSTRIES_ROW_CAPTURE ')), None)

    uncopied = False

    def download(f):
        nonlocal uncopied
        found = marker()
        try:
            folder = found[2] if found else receipt['runRoot'] + '\\capture\\unavailable-row-' + args.label + '-' + windows.completion(output or '')['nonce']
        except ValueError:
            return
        uncopied = True
        windows.run_transport(args.host, 'scp', ['-r', args.host + ':' + folder.replace('\\', '/'), str(args.out_dir / 'evidence')],
                              timeout=windows.TRANSFER_TIMEOUT, capture_output=True)
        uncopied = False

    def conclude(f):
        if f is None:
            found = marker()
            if not found or found[1] != 'pass':
                raise RuntimeError('Row capture did not report a pass')
            capture = next((args.out_dir / 'evidence').glob('capture-*.json'))
            encode(capture, args.out_dir / 'evidence' / 'frames', args.out_dir / (args.label + '.mp4'))

    def clear(f):
        if uncopied:
            raise RuntimeError(f'The evidence was not copied, so the Windows frame {receipt["runRoot"]} was kept with it. Copy the evidence, then remove the frame with Clear-UpdateFrame.ps1.')
        command = '& ' + windows.ps_literal(receipt['stagingPath'] + r'\tools\validation\Update\Clear-UpdateFrame.ps1') + ' -Frame ' + windows.ps_literal(receipt['runRoot']) + ' -ExpectedMachine ' + windows.ps_literal(args.expected_machine)
        try:
            closed = windows.invoke(args.host, args.expected_machine, command, timeout=windows.CLEANUP_TIMEOUT).stdout
        except subprocess.CalledProcessError as error:
            (args.out_dir / 'cleanup.log').write_text((error.stdout or '') + (error.stderr or ''))
            raise
        (args.out_dir / 'cleanup.log').write_text(closed)

    windows.finish(failure, [(lambda f: output is None or (args.out_dir / 'capture.log').write_text(output), False), (download, True), (conclude, False), (clear, True),
                             (lambda f: print('capture ' + ('fail' if f else 'pass') + ': ' + str(args.out_dir), flush=True), False)])

if __name__ == '__main__':
    main()
