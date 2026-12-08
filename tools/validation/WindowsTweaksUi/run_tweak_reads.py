import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import windows_ssh as windows


def main():
    parser = argparse.ArgumentParser(description='Stage this checkout on a Windows test PC with Defender at its defaults, open the Windows tweaks page, read every row and fail on any new Defender detection, any row with empty, truncated or failed helper output, any helper process that did not finish, any unread row the product does not refuse with one of its own stated reasons, any row marked Not available here without one of the product\'s own stated reasons, and any failed wrapper or cleanup on the test PC.')
    parser.add_argument('--host', required=True)
    parser.add_argument('--expected-machine', required=True)
    parser.add_argument('--label', required=True)
    parser.add_argument('--out-dir', type=Path, required=True)
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=False)
    receipt = windows.upload_frame(args.host, args.expected_machine, 'roo-industries-tr', True, r'C:\RooBuild')
    marker = ''
    failures = []
    copied = False
    kept = ''
    output = None
    failure = None
    try:
        (args.out_dir / 'frame.json').write_text(json.dumps(receipt, indent=2))
        windows.enter_host_lease(args.host, args.expected_machine, receipt)
        try:
            output = windows.interactive_frame(args.host, args.expected_machine, receipt, 'tools/validation/WindowsTweaksUi/Capture-TweakReads.ps1',
                                               {'Source': receipt['stagingPath'], 'OutRoot': receipt['runRoot'] + r'\capture', 'Label': args.label}, 45).stdout
        except subprocess.CalledProcessError as error:
            if isinstance(error, (windows.HostUnreachable, windows.RemoteTimeout)):
                raise
            output = error.stdout or ''
            failures.append(f'The Windows wrapper exited with code {error.returncode}.')
        nonce = ''
        try:
            done = windows.completion(output)
            nonce = done['nonce']
            if done['passed'] is not True:
                failures.append('The Windows wrapper receipt says the run did not pass.')
        except ValueError as error:
            failures.append(str(error))
        marker = next((line for line in output.splitlines() if line.startswith('ROO_INDUSTRIES_TWEAK_READS ')), '')
        evidence = re.search(r' detections=(\d+|not read) (.+)$', marker)
        if not evidence:
            failures.append('The capture printed no evidence folder.')
            kept = receipt['runRoot'] + '\\capture\\tweak-reads-' + args.label + '-' + nonce if nonce else ''
        else:
            if evidence.group(1) == 'not read':
                failures.append('The capture did not read Defender, so new detections were not checked.')
            kept = evidence.group(2)
        (args.out_dir / 'capture.log').write_text(output)
    except BaseException as error:
        failure = error

    def download(f):
        nonlocal copied
        if kept:
            windows.run_transport(args.host, 'scp', ['-r', args.host + ':' + kept.replace('\\', '/'), str(args.out_dir / 'evidence')],
                                  timeout=windows.TRANSFER_TIMEOUT, capture_output=True)
            copied = True

    def clear(f):
        if output is not None and not copied:
            return
        command = '& ' + windows.ps_literal(receipt['stagingPath'] + r'\tools\validation\Update\Clear-UpdateFrame.ps1') + ' -Frame ' + windows.ps_literal(receipt['runRoot']) + ' -ExpectedMachine ' + windows.ps_literal(args.expected_machine)
        try:
            closed = windows.invoke(args.host, args.expected_machine, command, timeout=windows.CLEANUP_TIMEOUT).stdout
        except subprocess.CalledProcessError as error:
            (args.out_dir / 'cleanup.log').write_text((error.stdout or '') + (error.stderr or ''))
            raise
        (args.out_dir / 'cleanup.log').write_text(closed)

    def report(f):
        if f is not None:
            failures.append(f'The run stopped early: {f}')
        if output is not None and not copied:
            failures.append(f'The capture evidence was not copied, so the Windows frame {receipt["runRoot"]} on {args.host} was kept with its evidence in {kept or receipt["runRoot"]}. Copy the evidence, then remove the frame with Clear-UpdateFrame.ps1.')
        elif not copied:
            failures.append('The capture evidence was not copied from the Windows frame.')
        print(marker, flush=True)
        for line in failures:
            print(line, flush=True)

    windows.finish(failure, [(download, True), (clear, True), (report, False)])
    sys.exit(0 if marker.startswith('ROO_INDUSTRIES_TWEAK_READS pass ') and not failures else 1)

if __name__ == '__main__':
    main()
