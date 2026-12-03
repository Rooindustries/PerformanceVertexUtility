import os, runpy; runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vm_guard.py'))
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

OLDER = {
    'main': ('2eb60f1347b87eaea4ed9ce780c90718d18f821e', 'journal'),
    'way-back': ('863e4f97563608b96b83046922444dbb30a8d9c4', ''),
}
SOURCES = ['backend/native/Optimizer.Core', 'backend/native/CpuSets', 'backend/catalogs', 'tools/release/update-keys.json']


def check(root):
    dotnet = os.environ.get('DOTNET', 'dotnet')
    run = [dotnet, 'run', '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '--project']
    current = str(root / 'tools/validation/ReceiptCompat/Current/Current.csproj')
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        steps = [[*run, current, '--', 'write', str(root), str(work / 'new')]]
        for name, (commit, refused) in OLDER.items():
            known = subprocess.run(['git', 'cat-file', '-e', commit + '^{commit}'], cwd=root, capture_output=True)
            if known.returncode != 0:
                subprocess.run(['git', 'fetch', '--quiet', '--depth', '1', 'origin', commit], cwd=root, check=True)
            archive = subprocess.run(['git', 'archive', commit, *SOURCES], cwd=root, capture_output=True, check=True).stdout
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                files.extractall(work / name, filter='data')
            reader = work / name / 'reader'
            shutil.copytree(root / 'tools/validation/ReceiptCompat', reader, ignore=shutil.ignore_patterns('bin', 'obj'))
            core = work / name / 'backend/native/Optimizer.Core/Optimizer.Core.csproj'
            older = [str(work / name), str(work / name / 'shapes'), str(work / 'new'), refused]
            steps.append([*run, str(reader / 'Older/Older.csproj'), f'-p:Core={core}', '--', *older])
            steps.append([*run, current, '--', 'read', str(root), str(work / name / 'shapes')])
        for step in steps:
            try:
                result = subprocess.run(step, cwd=root, capture_output=True, text=True)
            except FileNotFoundError:
                return ['Recovery receipt compatibility needs the .NET 8 SDK (dotnet).']
            if result.returncode != 0:
                return [f'Recovery receipt compatibility failed: {(result.stdout + result.stderr).strip()[-4000:]}']
    return []


if __name__ == '__main__':
    problems = check(Path(__file__).resolve().parents[2])
    print('\n'.join(problems) or 'Recovery receipt compatibility check passed')
    raise SystemExit(bool(problems))
