import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import windows_ssh as windows


def main():
    parser = argparse.ArgumentParser(description='Stage this checkout on a Windows test PC with Defender at its defaults, open the Windows tweaks page, read every row and fail on any new Defender detection, any row with empty, truncated or failed helper output, any helper process that did not finish, and any unread row the product does not refuse with one of its own stated reasons.')
    parser.add_argument('--host', required=True)
    parser.add_argument('--expected-machine', required=True)
    parser.add_argument('--label', required=True)
    parser.add_argument('--out-dir', type=Path, required=True)
    parser.add_argument('--parent', required=True, help='Existing admin-protected staging parent')
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=False)
    receipt = windows.upload_frame(args.host, args.expected_machine, 'roo-industries-tr', True, args.parent)
    (args.out_dir / 'frame.json').write_text(json.dumps(receipt, indent=2))
    marker = ''
    try:
        windows.enter_host_lease(args.host, args.expected_machine, receipt)
        try:
            output = windows.interactive_frame(args.host, args.expected_machine, receipt, 'tools/validation/WindowsTweaksUi/Capture-TweakReads.ps1',
                                               {'Source': receipt['stagingPath'], 'OutRoot': receipt['runRoot'] + r'\capture', 'Label': args.label}, 45).stdout
        except subprocess.CalledProcessError as error:
            output = error.stdout or ''
        (args.out_dir / 'capture.log').write_text(output)
        marker = next(line for line in output.splitlines() if line.startswith('ROO_INDUSTRIES_TWEAK_READS '))
        windows.run_transport(args.host, 'scp', ['-r', args.host + ':' + marker.rsplit(' ', 1)[1].replace('\\', '/'), str(args.out_dir / 'evidence')],
                              timeout=windows.TRANSFER_TIMEOUT, capture_output=True)
    finally:
        clear = '& ' + windows.ps_literal(receipt['stagingPath'] + r'\tools\validation\Update\Clear-UpdateFrame.ps1') + ' -Frame ' + windows.ps_literal(receipt['runRoot']) + ' -ExpectedMachine ' + windows.ps_literal(args.expected_machine)
        closed = windows.invoke(args.host, args.expected_machine, clear, timeout=windows.CLEANUP_TIMEOUT)
        (args.out_dir / 'cleanup.log').write_text(closed.stdout)
    print(marker, flush=True)
    sys.exit(0 if marker.startswith('ROO_INDUSTRIES_TWEAK_READS pass ') else 1)


if __name__ == '__main__':
    main()
