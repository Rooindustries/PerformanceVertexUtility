from __future__ import annotations

from pathlib import Path
import re
import tempfile

SCOPE = re.compile(r'^tools/validation/.+\.(?:cs|ps1)$|^backend/scripts/(?:Test-[^/]+\.ps1|GovernorScenarios/[^/]+\.(?:cs|ps1))$|^tools/scripts/Test-[^/]+\.ps1$')
REAL_ROOT = re.compile(r'LocalDataRoot|LOCALAPPDATA|LocalApplicationData|Get-RooIndustriesLocal(?:DataRoot|AppData)|RuntimeEnvironment\.LocalAppData', re.I)
SETTINGS = re.compile(r'(?<![\w.-])settings\.json\b|[\'"\\/]settings[\'"\\/]')
STORE = re.compile(r'\bnew\s+SettingsStore\s*\(')
DIRECTIVE = re.compile(r'\s*#\s*(if|elif|else|endif)\b(.*)$')
REVIEWED = {
    'backend/scripts/GovernorScenarios/Claims.ps1': 'its data folder is a new roo-industries-claims-* fixture beside the real one',
    'tools/validation/Update/Check-UpgradeRehearsalRecovery.ps1': 'its settings files live under the run output folder',
    'tools/validation/Release/Invoke-IntegrationVerification.ps1': 'drives a shipped installer, which no test data folder can redirect',
    'tools/validation/Update/Invoke-ShippedScenario.ps1': 'drives a shipped installer, which no test data folder can redirect',
    'tools/validation/Update/Invoke-UpdateScenario.ps1': 'drives the installed app, which no test data folder can redirect',
    'tools/validation/Memory/Measure-Memory.ps1': 'measures the installed app, which no test data folder can redirect',
    'tools/validation/Background/Measure-MemoryBaseline.ps1': 'measures the installed app, which no test data folder can redirect',
    'tools/validation/Background/Invoke-DesktopScenario.ps1': 'drives the installed app, which no test data folder can redirect',
    'tools/validation/Background/Test-InterruptedApplyUi.ps1': 'drives a staged release app, which no test data folder can redirect',
    'tools/validation/GameTune/Invoke-GameTuneReviewUi.ps1': 'drives a caller-supplied release app, which no test data folder can redirect',
    'tools/validation/LoadTimes/Test-DataFolderPermissions.ps1': 'checks the installed app data folder permissions',
}


def hooked_lines(text: str) -> set[int]:
    stack: list[bool] = []
    hooked: set[int] = set()
    for number, line in enumerate(text.splitlines(), 1):
        directive = DIRECTIVE.match(line)
        if directive:
            kind, condition = directive.groups()
            if kind == 'if':
                stack.append('ROO_INDUSTRIES_TEST_HOOKS' in condition and '!' not in condition)
            elif kind in ('elif', 'else') and stack:
                stack[-1] = False
            elif kind == 'endif' and stack:
                stack.pop()
        elif any(stack):
            hooked.add(number)
    return hooked


def check(root: Path | str, reviewed: dict[str, str] | None = None) -> list[str]:
    root = Path(root)
    reviewed = REVIEWED if reviewed is None else reviewed
    failures = []
    flagged = set()
    for path in sorted(path for folder in ('tools', 'backend/scripts') for path in (root / folder).rglob('*')):
        relative = path.relative_to(root).as_posix()
        if not SCOPE.match(relative) or not path.is_file() or {'bin', 'obj'} & set(path.parts):
            continue
        text = path.read_text(encoding='utf-8', errors='replace')
        if REAL_ROOT.search(text) and SETTINGS.search(text):
            flagged.add(relative)
            if relative not in reviewed:
                failures.append(f'{relative}: a test names the app settings and the real profile data folder; give it its own folder with ROO_INDUSTRIES_TEST_DATA_ROOT')
        if relative.endswith('.cs'):
            inside = hooked_lines(text)
            for number, line in enumerate(text.splitlines(), 1):
                if STORE.search(line) and number not in inside:
                    failures.append(f'{relative}:{number}: a test opens app settings outside #if ROO_INDUSTRIES_TEST_HOOKS, where they are the real profile settings')
    failures.extend(f'{name}: listed as reviewed but no longer names the real settings; remove it from check_test_settings.py' for name in sorted(set(reviewed) - flagged))
    return failures


def negative_controls() -> dict[str, bool]:
    cases = {
        'a script restoring the real settings file': ({'tools/validation/X/Run.ps1': "$p=Join-Path (Get-RooIndustriesLocalDataRoot) 'settings.json'"}, {}, True),
        'a script writing the real settings folder': ({'tools/validation/X/Run.ps1': "$p=Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite\\settings\\x.json'"}, {}, True),
        'a check reading the real settings path': ({'tools/validation/X/C.cs': 'var p = Path.Combine(BrandCompatibility.LocalDataRoot, "settings.json");'}, {}, True),
        'a settings store opened in every build': ({'tools/validation/X/C.cs': 'var s = new SettingsStore();'}, {}, True),
        'a settings store opened in the release branch': ({'tools/validation/X/C.cs': '#if ROO_INDUSTRIES_TEST_HOOKS\nint a;\n#else\nvar s = new SettingsStore();\n#endif'}, {}, True),
        'a settings store opened only in test-hook builds': ({'tools/validation/X/C.cs': '#if ROO_INDUSTRIES_TEST_HOOKS\nvar s = new SettingsStore();\n#endif'}, {}, False),
        'a settings file in a fixture folder': ({'tools/validation/X/Run.ps1': "$p=Join-Path $fixture 'settings.json'"}, {}, False),
        'a reviewed installed-app scenario': ({'tools/validation/X/Run.ps1': "$p=Join-Path $env:LOCALAPPDATA 'settings.json'"}, {'tools/validation/X/Run.ps1': 'installed app'}, False),
        'a stale reviewed entry': ({'tools/validation/X/Run.ps1': "$p=Join-Path $fixture 'settings.json'"}, {'tools/validation/X/Run.ps1': 'installed app'}, True),
    }
    results = {}
    for label, (files, reviewed, should_fail) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            for name, text in files.items():
                path = Path(folder, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            results[label] = bool(check(folder, reviewed)) == should_fail
    return results


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[2]
    problems = check(root) + [f'Negative control failed: {label}' for label, passed in negative_controls().items() if not passed]
    print('\n'.join(problems) or 'Test settings check passed')
    raise SystemExit(1 if problems else 0)
