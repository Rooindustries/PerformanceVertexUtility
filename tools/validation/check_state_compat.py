import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

OLDER = {'045ea8cccc16408007c8ea647e5c6c92792df840': ['--plans-carry-no-kept'], '8114f182f9646105c298e3f7c608fa464ddf1ce8': [],
         '9c59d7dc2c1ce8552ef9e77464a9de7ba5fc39b5': ['--audio-only']}
DEPTH = '7'
SOURCES = ['backend/native/Optimizer.Core', 'backend/native/CpuSets', 'backend/native/ProcessOutput', 'backend/catalogs/adobe-hosts.txt',
           'backend/catalogs/windows-tweaks.json', 'tools/release/update-keys.json']
REPORT = []


def check(root):
    dotnet = os.environ.get('DOTNET', 'dotnet')
    for commit in OLDER:
        if subprocess.run(['git', 'cat-file', '-e', commit + '^{commit}'], cwd=root, capture_output=True).returncode != 0:
            subprocess.run(['git', 'fetch', '--quiet', '--depth', '1', 'origin', commit], cwd=root, check=True)
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        shapes = root / 'tools/validation/StateCompat/Shapes/Shapes.csproj'
        readers = {}
        for commit, flags in OLDER.items():
            archive = subprocess.run(['git', 'archive', commit, *SOURCES], cwd=root, capture_output=True, check=True).stdout
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                files.extractall(work / commit, filter='data')
            shutil.copytree(root / 'tools/validation/StateCompat', work / commit / 'reader', ignore=shutil.ignore_patterns('bin', 'obj'))
            core = work / commit / 'backend/native/Optimizer.Core/Optimizer.Core.csproj'
            readers[commit[:8]] = (work / commit / 'reader/Older/Older.csproj', [f'-p:Core={core}'], flags, work / commit)
        build = [dotnet, 'build', '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '-nologo', '-verbosity:quiet']
        for label, (project, properties) in [('shapes', (shapes, []))] + [(label, (project, properties)) for label, (project, properties, _, _) in readers.items()]:
            result = subprocess.run([*build, *properties, str(project)], cwd=root, capture_output=True, text=True)
            if result.returncode != 0:
                return [f'Saved state compatibility ({label}) did not build: {(result.stdout + result.stderr).strip()[-4000:]}']
        run = [dotnet, 'run', '--no-build', '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '--project']
        logs = {label: open(work / f'{label}.log', 'w+') for label in readers}
        older = {label: subprocess.Popen([*run, str(project), *properties, '--', str(source), str(work / 'shapes'), *flags], cwd=root,
                                         stdin=subprocess.PIPE, stdout=logs[label], stderr=subprocess.STDOUT, text=True)
                 for label, (project, properties, flags, source) in readers.items()}
        writer = subprocess.Popen([*run, str(shapes), '--', str(root), str(work / 'shapes'), DEPTH], cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        head = []
        listening = dict(older)
        for line in writer.stdout:
            if not line.startswith('CASE '):
                head.append(line)
                continue
            for label, process in list(listening.items()):
                try:
                    process.stdin.write(line[5:])
                except BrokenPipeError:
                    del listening[label]
        writer.wait()
        for process in older.values():
            try:
                process.stdin.close()
            except BrokenPipeError:
                pass
            process.wait()
        REPORT[:] = ['=== head (this tree)\n', *head]
        problems = [] if writer.returncode == 0 else [f'Saved state compatibility (head) failed: {"".join(head).strip()[-4000:]}']
        back = []
        for label, process in older.items():
            logs[label].seek(0)
            lines = logs[label].read().splitlines(keepends=True)
            logs[label].close()
            back.extend(json.dumps({**json.loads(line[5:]), 'reader': label}) + '\n' for line in lines if line.startswith('BACK '))
            output = ''.join(line for line in lines if not line.startswith('BACK '))
            REPORT.extend([f'=== reader built from {label}\n', output])
            if process.returncode != 0:
                problems.append(f'Saved state compatibility ({label}) failed: {output.strip()[-4000:]}')
        upgrade = subprocess.run([*run, str(shapes), '--', str(root), str(work / 'shapes'), 'back'], cwd=root, input=''.join(back), capture_output=True, text=True)
        REPORT.extend(['=== head again after each older reader\n', upgrade.stdout + upgrade.stderr])
        if upgrade.returncode != 0:
            problems.append(f'Saved state compatibility (back in head) failed: {(upgrade.stdout + upgrade.stderr).strip()[-4000:]}')
    return problems


if __name__ == '__main__':
    problems = check(Path(__file__).resolve().parents[2])
    print(''.join(REPORT))
    print('\n'.join(problems) or 'Saved state compatibility check passed')
    raise SystemExit(bool(problems))
