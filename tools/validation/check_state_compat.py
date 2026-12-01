import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

OLDER = '045ea8cccc16408007c8ea647e5c6c92792df840'
SOURCES = ['backend/native/Optimizer.Core', 'backend/native/CpuSets', 'backend/catalogs/adobe-hosts.txt', 'tools/release/update-keys.json']


def check(root):
    dotnet = os.environ.get('DOTNET', 'dotnet')
    if subprocess.run(['git', 'cat-file', '-e', OLDER + '^{commit}'], cwd=root, capture_output=True).returncode != 0:
        subprocess.run(['git', 'fetch', '--quiet', '--depth', '1', 'origin', OLDER], cwd=root, check=True)
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        archive = subprocess.run(['git', 'archive', OLDER, *SOURCES], cwd=root, capture_output=True, check=True).stdout
        with tarfile.open(fileobj=io.BytesIO(archive)) as files:
            files.extractall(work / 'older', filter='data')
        shutil.copytree(root / 'tools/validation/StateCompat', work / 'reader', ignore=shutil.ignore_patterns('bin', 'obj'))
        run = [dotnet, 'run', '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '--project']
        steps = [
            [*run, str(root / 'tools/validation/StateCompat/Shapes/Shapes.csproj'), '--', str(root), str(work / 'shapes')],
            [*run, str(work / 'reader/Older/Older.csproj'), f'-p:Core={work / "older/backend/native/Optimizer.Core/Optimizer.Core.csproj"}', '--', str(root), str(work / 'shapes')],
        ]
        for step in steps:
            result = subprocess.run(step, cwd=root, capture_output=True, text=True)
            if result.returncode != 0:
                return [f'Saved state compatibility with {OLDER[:8]} failed: {(result.stdout + result.stderr).strip()[-4000:]}']
    return []


if __name__ == '__main__':
    problems = check(Path(__file__).resolve().parents[2])
    print('\n'.join(problems) or 'Saved state compatibility check passed')
    raise SystemExit(bool(problems))
