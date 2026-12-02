import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

OLDER = {
    'main': ('2eb60f1347b87eaea4ed9ce780c90718d18f821e', 'journal'),
    'way-back': ('542e8c04db091b23c31d72c02cc2a07596a21bfe', ''),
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
            if subprocess.run(['git', 'cat-file', '-e', commit + '^{commit}'], cwd=root, capture_output=True).returncode != 0:
                subprocess.run(['git', 'fetch', '--quiet', '--depth', '1', 'origin', commit], cwd=root, check=True)
            archive = subprocess.run(['git', 'archive', commit, *SOURCES], cwd=root, capture_output=True, check=True).stdout
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                files.extractall(work / name, filter='data')
            shutil.copytree(root / 'tools/validation/ReceiptCompat', work / name / 'reader', ignore=shutil.ignore_patterns('bin', 'obj'))
            core = work / name / 'backend/native/Optimizer.Core/Optimizer.Core.csproj'
            steps.append([*run, str(work / name / 'reader/Older/Older.csproj'), f'-p:Core={core}', '--', str(work / name), str(work / name / 'shapes'), str(work / 'new'), refused])
            steps.append([*run, current, '--', 'read', str(root), str(work / name / 'shapes')])
        for step in steps:
            result = subprocess.run(step, cwd=root, capture_output=True, text=True)
            if result.returncode != 0:
                return [f'Recovery receipt compatibility failed: {(result.stdout + result.stderr).strip()[-4000:]}']
    return []


if __name__ == '__main__':
    problems = check(Path(__file__).resolve().parents[2])
    print('\n'.join(problems) or 'Recovery receipt compatibility check passed')
    raise SystemExit(bool(problems))
