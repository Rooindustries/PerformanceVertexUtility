import re
from pathlib import Path

HARNESS = 'tools/validation/Release/Invoke-IntegrationVerification.ps1'
READ_ONLY = {'private-display-exclusions.json'}
DATA_ROOT = r'(?:(?:RooIndustries\.Optimizer\.)?(?:BrandCompatibility\.LocalDataRoot|DataFolder\.(?:Root|Ensure\(\)|Require\(\)))|\(?Get-RooIndustriesLocalDataRoot(?: -Protected)?\)?)'
ASSIGNED = re.compile(r'(?:var\s+(\w+)|\$(\w+))\s*=\s*' + DATA_ROOT + r'\s*[;\r\n]')


def child(base):
    return re.compile(r'(?:Path\.Combine\(\s*|Join-Path\s+)' + base + r'\s*,?\s*["\']([^"\'\\/]+)')


def product_entries(root: Path):
    found = {}
    for path in [*root.glob('backend/native/**/*.cs'), *root.glob('docs/internal/frontend/**/*.cs'), *root.glob('backend/scripts/*.ps1')]:
        relative = path.relative_to(root).as_posix()
        if re.search(r'/(bin|obj)/|/Test-[^/]*\.ps1$', relative):
            continue
        text = path.read_text(encoding='utf-8-sig', errors='ignore')
        bases = [DATA_ROOT] + [re.escape('$' + m.group(2) if m.group(2) else m.group(1)) + r'\b' for m in ASSIGNED.finditer(text)]
        for base in bases:
            for m in child(base).finditer(text):
                found.setdefault(m.group(1), f'{relative}:{text.count(chr(10), 0, m.start()) + 1}')
    return found


def allowed_entries(root: Path):
    text = (root / HARNESS).read_text(encoding='utf-8-sig')
    m = re.search(r"\$r -match '\^\(([^)]+)\)\(\\\\\|\$\)' -or \$r -in ((?:'[^']+',?)+)", text)
    if not m:
        return None
    return set(m.group(1).split('|')) | set(re.findall(r"'([^']+)'", m.group(2)))


def check(root: Path):
    allowed = allowed_entries(root)
    if allowed is None:
        return [f'{HARNESS}: Test-RecoveryProductPath no longer has the folder pattern and file list the data folder entry check reads']
    return [f'{HARNESS}: Test-RecoveryProductPath does not allow {name}, which the product creates in the data folder at {where}'
            for name, where in sorted(product_entries(root).items()) if name not in allowed and name not in READ_ONLY]
