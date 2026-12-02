import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

OLDER = {'045ea8cccc16408007c8ea647e5c6c92792df840': ['--plans-carry-no-kept'], '8114f182f9646105c298e3f7c608fa464ddf1ce8': []}
SOURCES = ['backend/native/Optimizer.Core', 'backend/native/CpuSets', 'backend/catalogs/adobe-hosts.txt', 'tools/release/update-keys.json']


def check(root):
    dotnet = os.environ.get('DOTNET', 'dotnet')
    for commit in OLDER:
        if subprocess.run(['git', 'cat-file', '-e', commit + '^{commit}'], cwd=root, capture_output=True).returncode != 0:
            subprocess.run(['git', 'fetch', '--quiet', '--depth', '1', 'origin', commit], cwd=root, check=True)
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        run = [dotnet, 'run', '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '--project']
        steps = [('shapes', [*run, str(root / 'tools/validation/StateCompat/Shapes/Shapes.csproj'), '--', str(root), str(work / 'shapes')])]
        for commit, flags in OLDER.items():
            archive = subprocess.run(['git', 'archive', commit, *SOURCES], cwd=root, capture_output=True, check=True).stdout
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                files.extractall(work / commit, filter='data')
            shutil.copytree(root / 'tools/validation/StateCompat', work / commit / 'reader', ignore=shutil.ignore_patterns('bin', 'obj'))
            core = work / commit / 'backend/native/Optimizer.Core/Optimizer.Core.csproj'
            steps.append((commit[:8], [*run, str(work / commit / 'reader/Older/Older.csproj'), f'-p:Core={core}', '--', str(root), str(work / 'shapes'), *flags]))
        for label, step in steps:
            result = subprocess.run(step, cwd=root, capture_output=True, text=True)
            if result.returncode != 0:
                return [f'Saved state compatibility ({label}) failed: {(result.stdout + result.stderr).strip()[-4000:]}']
    return []


if __name__ == '__main__':
    problems = check(Path(__file__).resolve().parents[2])
    print('\n'.join(problems) or 'Saved state compatibility check passed')
    raise SystemExit(bool(problems))
