from __future__ import annotations

from hashlib import sha256
from pathlib import Path, PureWindowsPath
import re
import tempfile

SCOPE = re.compile(r'^tools/validation/.+\.(?:cs|ps1|py)$|^backend/scripts/(?:Test-[^/]+\.ps1|GovernorScenarios/[^/]+\.(?:cs|ps1))$|^tools/scripts/Test-[^/]+\.ps1$')
REAL_ROOT = re.compile(r'''LocalDataRoot|\$env:LOCALAPPDATA|%LOCALAPPDATA%|(?:environ\s*\[|getenv\s*\(|environ\.get\s*\(|GetEnvironmentVariable\s*\(|Env:\\?)\s*['"]?LOCALAPPDATA|LocalApplicationData|Get-RooIndustriesLocal(?:DataRoot|AppData)|RuntimeEnvironment\.LocalAppData|AppData\W{1,6}Local\b(?!\W{1,6}(?:Temp|Programs|Microsoft)\b)''', re.I)
SETTINGS = re.compile(r'''(?<![\w.-])settings\.json\b|[\\/]settings[\\/'"]|['"]settings[\\/]|(?:\b(?:Combine|join|Path)\s*\([^;()]*?|Join-Path\s+(?:\([^()]*\)|\$[\w:.]+)\s+|[/=]\s*)['"]settings['"]''', re.I)
FUNCTION = re.compile(r'^\s*function\s+([\w-]+)', re.M | re.I)
STORE = re.compile(r'\bnew\s+(?:global::)?(?:[A-Za-z_]\w*\s*\.\s*)*SettingsStore\s*\(|\bSettingsStore\??\s+[A-Za-z_]\w*\s*=\s*new\s*\(')
CHOICES = re.compile(r'\bnew\s+(?:global::)?(?:[A-Za-z_]\w*\s*\.\s*)*TweakChoiceStore\s*\(')
DOT_SOURCE = re.compile(r'''^\s*\.\s+(.+)$''', re.M)
HELPER = re.compile(r'''['"]([^'"]+\.ps1)['"]''', re.I)
DIRECTIVE = re.compile(r'\s*#\s*(if|elif|else|endif)\b(.*)$')
HOOKS = 'ROO_INDUSTRIES_TEST_HOOKS'
REVIEWED = {
    'backend/scripts/GovernorScenarios/Claims.ps1': ('its data folder is a new roo-industries-claims-* fixture beside the real one', '199fc3ccc7ea96f7'),
    'tools/validation/Update/Check-UpgradeRehearsalRecovery.ps1': ('its settings files live under the run output folder', '507262510480217d'),
    'tools/validation/Release/Invoke-IntegrationVerification.ps1': ('drives a shipped installer, which no test data folder can redirect', 'e89bf910db71a1c1'),
    'tools/validation/Update/Invoke-ShippedScenario.ps1': ('drives a shipped installer, which no test data folder can redirect', '385e5495900d6068'),
    'tools/validation/Update/Invoke-UpdateScenario.ps1': ('drives the installed app, which no test data folder can redirect', '54673abecc22ecff'),
    'tools/validation/Memory/Measure-Memory.ps1': ('measures the installed app, which no test data folder can redirect', 'f7a695ca20d0f98d'),
    'tools/validation/Background/Measure-MemoryBaseline.ps1': ('measures the installed app, which no test data folder can redirect', '278cb0d41dcdd4fa'),
    'tools/validation/Background/Invoke-DesktopScenario.ps1': ('drives the installed app, which no test data folder can redirect', '348afb75b25737db'),
    'tools/validation/Background/Test-InterruptedApplyUi.ps1': ('drives a staged release app, which no test data folder can redirect', '41fa251ed4615022'),
    'tools/validation/GameTune/Invoke-GameTuneReviewUi.ps1': ('drives a caller-supplied release app, which no test data folder can redirect', '0e5f03866feae0b7'),
    'tools/validation/LoadTimes/Test-DataFolderPermissions.ps1': ('checks the installed app data folder permissions', '02c8b2e8234082cc'),
}


def pure_hooks(condition: str) -> bool:
    return '||' not in condition and re.search(rf'(?<![!\w]){HOOKS}\b', condition) is not None and re.search(rf'!\s*\(?\s*{HOOKS}\b', condition) is None


def hooked_lines(text: str) -> set[int]:
    stack: list[list[bool]] = []
    hooked: set[int] = set()
    for number, line in enumerate(text.splitlines(), 1):
        directive = DIRECTIVE.match(line)
        if directive:
            kind, condition = directive.group(1), directive.group(2).split('//')[0].strip()
            if kind == 'if':
                stack.append([pure_hooks(condition), condition == '!' + HOOKS])
            elif kind == 'elif' and stack:
                stack[-1] = [pure_hooks(condition), False]
            elif kind == 'else' and stack:
                stack[-1] = [stack[-1][1], False]
            elif kind == 'endif' and stack:
                stack.pop()
        elif any(frame[0] for frame in stack):
            hooked.add(number)
    return hooked


def fingerprint(text: str) -> str:
    lines = sorted({line.strip().lower() for line in text.splitlines() if SETTINGS.search(line)})
    return sha256('\n'.join(lines).encode()).hexdigest()[:16]


def helpers(root: Path, path: Path, text: str, seen: set[Path]) -> list[Path]:
    found = []
    for line in DOT_SOURCE.findall(text):
        for name in HELPER.findall(line):
            parts = PureWindowsPath(name.replace('/', '\\')).parts
            for base in (root, path.parent):
                helper = base.joinpath(*parts).resolve()
                if helper.is_file() and helper not in seen:
                    seen.add(helper)
                    found += [helper] + helpers(root, helper, helper.read_text(encoding='utf-8', errors='replace'), seen)
                    break
    return found


def real_root_functions(texts: list[str]) -> set[str]:
    bodies = {}
    for text in texts:
        starts = [(match.start(), match.group(1)) for match in FUNCTION.finditer(text)] + [(len(text), '')]
        for (start, name), (end, _) in zip(starts, starts[1:]):
            bodies[name.lower()] = text[start:end]
    real = {name for name, body in bodies.items() if REAL_ROOT.search(body)}
    while True:
        more = {name for name, body in bodies.items() if name not in real and any(re.search(rf'(?<![\w-]){re.escape(called)}(?![\w-])', body, re.I) for called in real)}
        if not more:
            return real
        real |= more


def reaches_real_root(text: str, functions: set[str]) -> bool:
    return REAL_ROOT.search(text) is not None or any(re.search(rf'(?<![\w-]){re.escape(name)}(?![\w-])', text, re.I) for name in functions)


def construction_lines(text: str, pattern: re.Pattern[str]) -> list[tuple[int, str]]:
    found = []
    for match in pattern.finditer(text):
        tail = text[match.end():match.end() + 400].split(';')[0]
        found.append((text.count('\n', 0, match.start()) + 1, tail))
    return found


def check(root: Path | str, reviewed: dict[str, tuple[str, str]] | None = None) -> list[str]:
    root = Path(root).resolve()
    reviewed = REVIEWED if reviewed is None else reviewed
    failures = []
    flagged = set()
    paths = {path.resolve() for folder in ('tools', 'backend/scripts') for path in (root / folder).rglob('*')
             if SCOPE.match(path.relative_to(root).as_posix()) and path.is_file() and not {'bin', 'obj'} & set(path.parts)}
    sources = {}
    for path in sorted(paths):
        if path.suffix == '.ps1':
            sources[path] = helpers(root, path, path.read_text(encoding='utf-8', errors='replace'), {path})
            paths |= set(sources[path])
    for path in sorted(paths):
        relative = path.relative_to(root).as_posix()
        if relative == 'tools/validation/check_test_settings.py':
            continue
        text = path.read_text(encoding='utf-8', errors='replace')
        functions = real_root_functions([helper.read_text(encoding='utf-8', errors='replace') for helper in sources.get(path, [])])
        if reaches_real_root(text, functions) and SETTINGS.search(text):
            flagged.add(relative)
            if relative not in reviewed:
                failures.append(f'{relative}: a test names the app settings and the real profile data folder (directly or through a helper it dot-sources); give it its own folder with ROO_INDUSTRIES_TEST_DATA_ROOT')
            elif reviewed[relative][1] != fingerprint(text):
                failures.append(f'{relative}: its settings references changed since it was reviewed as a scenario no test folder can redirect (now {fingerprint(text)}); review the new lines, then update its entry in check_test_settings.py')
        if relative.endswith('.cs'):
            inside = hooked_lines(text)
            for number, _ in construction_lines(text, STORE):
                if number not in inside:
                    failures.append(f'{relative}:{number}: a test opens app settings outside a plain #if {HOOKS} block, where they are the real profile settings')
            for number, arguments in construction_lines(text, CHOICES):
                if number not in inside and REAL_ROOT.search(arguments):
                    failures.append(f'{relative}:{number}: a test opens the saved Windows choices in the real profile data folder')
    failures.extend(f'{name}: listed as reviewed but no longer names the real settings; remove it from check_test_settings.py' for name in sorted(set(reviewed) - flagged))
    return failures


def negative_controls() -> dict[str, bool]:
    store = 'tools/validation/X/C.cs'
    script = 'tools/validation/X/Run.ps1'
    frozen = "$p=Join-Path $env:LOCALAPPDATA 'settings.json'"
    cases = {
        'a script restoring the real settings file': ({script: "$p=Join-Path (Get-RooIndustriesLocalDataRoot) 'settings.json'"}, {}, True),
        'a script naming the real settings file in capitals': ({script: "$p=Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite\\SETTINGS.JSON'"}, {}, True),
        'a script writing the real settings folder': ({script: "$p=Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite\\Settings\\x.json'"}, {}, True),
        'a script reaching the real folder through a dot-sourced helper': ({script: ". (Join-Path $PSScriptRoot 'Paths.Common.ps1')\n$p=Join-Path (Get-AppFolder) 'settings.json'", 'tools/validation/X/Paths.Common.ps1': 'function Get-AppFolder{Join-Path $env:LOCALAPPDATA "RooIndustriesOptimizationSuite"}'}, {}, True),
        'a script reaching the real folder through a helper named from the repo root': ({script: ". (Join-Path $Source 'tools\\validation\\Y\\Paths.Common.ps1')\n$p=Join-Path (Get-AppFolder) 'Settings'", 'tools/validation/Y/Paths.Common.ps1': 'function Get-AppFolder{Join-Path $env:LOCALAPPDATA "RooIndustriesOptimizationSuite"}'}, {}, True),
        'a python script building the real settings path from LOCALAPPDATA': ({'tools/validation/X/run.py': "p = Path(os.environ['LOCALAPPDATA'], 'RooIndustriesOptimizationSuite', 'settings.json')"}, {}, True),
        'a python script building the real settings path from USERPROFILE': ({'tools/validation/X/run.py': "p = Path(os.environ['USERPROFILE'], 'AppData', 'Local', 'RooIndustriesOptimizationSuite', 'settings')"}, {}, True),
        'a check reading the real settings path': ({store: 'var p = Path.Combine(BrandCompatibility.LocalDataRoot, "settings.json");'}, {}, True),
        'a settings store opened in every build': ({store: 'var s = new SettingsStore();'}, {}, True),
        'a settings store opened by its full name': ({store: 'var s = new RooIndustries.OptimizationSuite.Services.SettingsStore();'}, {}, True),
        'a settings store opened with new on its own line': ({store: 'var s =\n    new\n    SettingsStore();'}, {}, True),
        'a settings store opened with a target-typed new': ({store: 'SettingsStore s = new();'}, {}, True),
        'a settings store opened in the release branch': ({store: f'#if {HOOKS}\nint a;\n#else\nvar s = new SettingsStore();\n#endif'}, {}, True),
        'a settings store opened in a test-hook or debug build': ({store: f'#if {HOOKS} || DEBUG\nvar s = new SettingsStore();\n#endif'}, {}, True),
        'a settings store opened in a build without test hooks': ({store: f'#if !{HOOKS}\nvar s = new SettingsStore();\n#endif'}, {}, True),
        'saved Windows choices opened in the real data folder': ({store: 'var c = new TweakChoiceStore(Path.Combine(BrandCompatibility.LocalDataRoot, "settings", "windows-choices.json"));'}, {}, True),
        'a settings store opened only in test-hook builds': ({store: f'#if {HOOKS}\nvar s = new SettingsStore();\n#endif'}, {}, False),
        'a settings store opened in the test-hook branch of a negated block': ({store: f'#if !{HOOKS}\nthrow new X();\n#else\nvar s = new SettingsStore();\n#endif'}, {}, False),
        'saved Windows choices in a fixture folder': ({store: 'var c = new TweakChoiceStore(Path.Combine(fixture, "settings", "windows-choices.json"));'}, {}, False),
        'a settings file in a fixture folder': ({script: "$p=Join-Path $fixture 'settings.json'"}, {}, False),
        'a Settings page and the real dotnet folder': ({script: "$d=Join-Path $env:LOCALAPPDATA 'Microsoft\\dotnet\\dotnet.exe'\nNav 'Settings'"}, {}, False),
        'a reviewed installed-app scenario': ({script: frozen}, {script: ('installed app', fingerprint(frozen))}, False),
        'a reviewed scenario with a new settings reference': ({script: frozen + "\n$q=Join-Path $env:LOCALAPPDATA 'settings\\custom-windows-settings.json'"}, {script: ('installed app', fingerprint(frozen))}, True),
        'a stale reviewed entry': ({script: "$p=Join-Path $fixture 'settings.json'"}, {script: ('installed app', '')}, True),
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
