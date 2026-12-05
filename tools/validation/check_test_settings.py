from __future__ import annotations

from hashlib import sha256
from pathlib import Path, PureWindowsPath
import re
import tempfile

SCOPE = re.compile(r'^tools/validation/.+\.(?:cs|ps1|py)$|^backend/scripts/(?:Test-[^/]+\.ps1|GovernorScenarios/[^/]+\.(?:cs|ps1))$|^tools/scripts/Test-[^/]+\.ps1$')
REAL_ROOT = re.compile(r'''LocalDataRoot|\$env:LOCALAPPDATA|%LOCALAPPDATA%|(?:environ\s*\[|getenv\s*\(|environ\.get\s*\(|GetEnvironmentVariable\s*\(|Env:\\?)\s*['"]?LOCALAPPDATA|LocalApplicationData|Get-RooIndustriesLocal(?:DataRoot|AppData)|RuntimeEnvironment\.LocalAppData|AppData\W{1,6}Local\b(?!\W{1,6}(?:Temp|Programs|Microsoft)\b)''', re.I)
SETTINGS = re.compile(r'''(?<![\w.-])settings\.json\b|[\\/]settings[\\/'"]|['"]settings[\\/]|(?:\b(?:Combine|join|Path)\s*\([^;()]*?|Join-Path\s+(?:\([^()]*\)|\$[\w:.]+)\s+|[/=]\s*)['"]settings['"]''', re.I)
FUNCTION = re.compile(r'^\s*function\s+([\w-]+)', re.M | re.I)
BAN_PROPS = 'tools/validation/Directory.Build.props'
BANNED = 'tools/validation/BannedSymbols.txt'
BANNED_CONSTRUCTORS = ('M:RooIndustries.OptimizationSuite.Services.SettingsStore.#ctor', 'M:RooIndustries.Optimizer.TweakChoiceStore.#ctor(System.String)')
BAN_EXCEPTIONS = {BAN_PROPS, 'tools/validation/Shared/TestStores.cs', 'tools/validation/ClientBoundary/ProductStores.cs'}
BAN_FILES = re.compile(r'\.(?:cs|csproj|props|targets|editorconfig|globalconfig)$|(?:^|/)\.editorconfig$', re.I)
DOT_SOURCE = re.compile(r'''^\s*\.\s+(.+)$''', re.M)
HELPER = re.compile(r'''['"]([^'"]+\.ps1)['"]''', re.I)
REVIEWED = {
    'backend/scripts/GovernorScenarios/Claims.ps1': ('its data folder is a new roo-industries-claims-* fixture beside the real one', 'b6fbcb068ce5d210'),
    'tools/validation/Update/Check-UpgradeRehearsalRecovery.ps1': ('its settings files live under the run output folder', '98033052e48d7926'),
    'tools/validation/Release/Invoke-IntegrationVerification.ps1': ('drives a shipped installer, which no test data folder can redirect', 'f2c8bb54080531ee'),
    'tools/validation/Update/Invoke-ShippedScenario.ps1': ('drives a shipped installer, which no test data folder can redirect', '6bc300bce0694517'),
    'tools/validation/Update/Invoke-UpdateScenario.ps1': ('drives the installed app, which no test data folder can redirect', '47d29d26e4b0c2e3'),
    'tools/validation/Memory/Measure-Memory.ps1': ('measures the installed app, which no test data folder can redirect', 'e80ef6759a88a0ad'),
    'tools/validation/Background/Measure-MemoryBaseline.ps1': ('measures the installed app, which no test data folder can redirect', '4b58a7b346c98730'),
    'tools/validation/Background/Invoke-DesktopScenario.ps1': ('drives the installed app, which no test data folder can redirect', '82d53871461b35ca'),
    'tools/validation/Background/Test-InterruptedApplyUi.ps1': ('drives a staged release app, which no test data folder can redirect', '44c55b348f140f87'),
    'tools/validation/GameTune/Invoke-GameTuneReviewUi.ps1': ('drives a caller-supplied release app, which no test data folder can redirect', '289c419cbfee4c46'),
    'tools/validation/LoadTimes/Test-DataFolderPermissions.ps1': ('checks the installed app data folder permissions', 'b54e15c3dfc42beb'),
}


def fingerprint(text: str) -> str:
    return sha256('\n'.join(text.splitlines()).encode()).hexdigest()[:16]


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


def compiler_ban(root: Path) -> list[str]:
    failures = []
    props = (root / BAN_PROPS).read_text(encoding='utf-8') if (root / BAN_PROPS).is_file() else ''
    if not all(part in props for part in ('Microsoft.CodeAnalysis.BannedApiAnalyzers', 'BannedSymbols.txt', 'RS0030')):
        failures.append(f'{BAN_PROPS}: validation builds must reject opening the app settings stores (banned API analyzer, RS0030 as an error)')
    symbols = (root / BANNED).read_text(encoding='utf-8') if (root / BANNED).is_file() else ''
    failures.extend(f'{BANNED}: {symbol} must stay banned in validation code' for symbol in BANNED_CONSTRUCTORS if not re.search(rf'^{re.escape(symbol)}(?:;|$)', symbols, re.M))
    for path in sorted((root / 'tools' / 'validation').rglob('*')):
        relative = path.relative_to(root).as_posix()
        if path.is_file() and BAN_FILES.search(relative) and not {'bin', 'obj'} & set(path.parts) and relative not in BAN_EXCEPTIONS and 'RS0030' in path.read_text(encoding='utf-8', errors='replace'):
            failures.append(f'{relative}: only tools/validation/Shared/TestStores.cs may open the app settings stores past the RS0030 ban')
    return failures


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
                failures.append(f'{relative}: it changed since it was reviewed as a scenario no test folder can redirect (now {fingerprint(text)}); review the whole file, then update its entry in check_test_settings.py')
    failures.extend(f'{name}: listed as reviewed but no longer names the real settings; remove it from check_test_settings.py' for name in sorted(set(reviewed) - flagged))
    return failures + compiler_ban(root)


def build_mark(root: Path | str) -> list[str]:
    root = Path(root)
    host = re.search(r'<Description Condition="[^"]*TestHooks[^"]*">([^<]+)</Description>', (root / 'backend/native/Optimizer.Host/Optimizer.Host.csproj').read_text(encoding='utf-8'))
    decider = re.search(r"\.Comments -ceq '([^']+)'", (root / 'backend/scripts/BrandCompatibility.Common.ps1').read_text(encoding='utf-8'))
    if host and decider and host.group(1) == decider.group(1):
        return []
    return ['backend/native/Optimizer.Host/Optimizer.Host.csproj: the build mark a test helper carries must be the one Test-RooIndustriesTestHost reads']


def negative_controls() -> dict[str, bool]:
    store = 'tools/validation/X/C.cs'
    script = 'tools/validation/X/Run.ps1'
    frozen = "$p=Join-Path $env:LOCALAPPDATA 'settings.json'"
    ban = {BAN_PROPS: '<PackageReference Include="Microsoft.CodeAnalysis.BannedApiAnalyzers" /><AdditionalFiles Include="BannedSymbols.txt" /><WarningsAsErrors>RS0030</WarningsAsErrors>',
           BANNED: '\n'.join(symbol + ';Open test stores through TestStores' for symbol in BANNED_CONSTRUCTORS)}
    cases = {
        'a script restoring the real settings file': ({script: "$p=Join-Path (Get-RooIndustriesLocalDataRoot) 'settings.json'"}, {}, True),
        'a script naming the real settings file in capitals': ({script: "$p=Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite\\SETTINGS.JSON'"}, {}, True),
        'a script writing the real settings folder': ({script: "$p=Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite\\Settings\\x.json'"}, {}, True),
        'a script reaching the real folder through a dot-sourced helper': ({script: ". (Join-Path $PSScriptRoot 'Paths.Common.ps1')\n$p=Join-Path (Get-AppFolder) 'settings.json'", 'tools/validation/X/Paths.Common.ps1': 'function Get-AppFolder{Join-Path $env:LOCALAPPDATA "RooIndustriesOptimizationSuite"}'}, {}, True),
        'a script reaching the real folder through a helper named from the repo root': ({script: ". (Join-Path $Source 'tools\\validation\\Y\\Paths.Common.ps1')\n$p=Join-Path (Get-AppFolder) 'Settings'", 'tools/validation/Y/Paths.Common.ps1': 'function Get-AppFolder{Join-Path $env:LOCALAPPDATA "RooIndustriesOptimizationSuite"}'}, {}, True),
        'a python script building the real settings path from LOCALAPPDATA': ({'tools/validation/X/run.py': "p = Path(os.environ['LOCALAPPDATA'], 'RooIndustriesOptimizationSuite', 'settings.json')"}, {}, True),
        'a python script building the real settings path from USERPROFILE': ({'tools/validation/X/run.py': "p = Path(os.environ['USERPROFILE'], 'AppData', 'Local', 'RooIndustriesOptimizationSuite', 'settings')"}, {}, True),
        'a check reading the real settings path': ({store: 'var p = Path.Combine(BrandCompatibility.LocalDataRoot, "settings.json");'}, {}, True),
        'saved Windows choices opened in the real data folder': ({store: 'var c = new TweakChoiceStore(Path.Combine(BrandCompatibility.LocalDataRoot, "settings", "windows-choices.json"));'}, {}, True),
        'validation builds without the store ban': ({BAN_PROPS: '<Project />'}, {}, True),
        'a store constructor left out of the ban': ({BANNED: BANNED_CONSTRUCTORS[0] + ';Open test settings through TestStores'}, {}, True),
        'a project that switches the store ban off': ({'tools/validation/X/X.csproj': '<NoWarn>RS0030</NoWarn>'}, {}, True),
        'a check that switches the store ban off around its own store': ({store: '#pragma warning disable RS0030\nvar s = new SettingsStore();'}, {}, True),
        'an analyzer setting that turns the store ban down': ({'tools/validation/X/.editorconfig': '[*.cs]\ndotnet_diagnostic.RS0030.severity = none'}, {}, True),
        'saved Windows choices in a fixture folder': ({store: 'var c = TestStores.Choices(Path.Combine(fixture, "settings", "windows-choices.json"));'}, {}, False),
        'a settings file in a fixture folder': ({script: "$p=Join-Path $fixture 'settings.json'"}, {}, False),
        'a Settings page and the real dotnet folder': ({script: "$d=Join-Path $env:LOCALAPPDATA 'Microsoft\\dotnet\\dotnet.exe'\nNav 'Settings'"}, {}, False),
        'a reviewed installed-app scenario': ({script: frozen}, {script: ('installed app', fingerprint(frozen))}, False),
        'a reviewed scenario with a new settings reference': ({script: frozen + "\n$q=Join-Path $env:LOCALAPPDATA 'settings\\custom-windows-settings.json'"}, {script: ('installed app', fingerprint(frozen))}, True),
        'a reviewed scenario with the same settings reference added again': ({script: frozen + '\n' + frozen}, {script: ('installed app', fingerprint(frozen))}, True),
        'a reviewed scenario with a computed settings file name': ({script: frozen + "\n$w=Join-Path (Get-RooIndustriesLocalDataRoot) ('settings.{0}' -f 'json');[IO.File]::WriteAllText($w,'{}')"}, {script: ('installed app', fingerprint(frozen))}, True),
        'a stale reviewed entry': ({script: "$p=Join-Path $fixture 'settings.json'"}, {script: ('installed app', '')}, True),
    }
    results = {}
    for label, (files, reviewed, should_fail) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            for name, text in {**ban, **files}.items():
                path = Path(folder, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            results[label] = bool(check(folder, reviewed)) == should_fail
    return results


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[2]
    problems = check(root) + build_mark(root) + [f'Negative control failed: {label}' for label, passed in negative_controls().items() if not passed]
    print('\n'.join(problems) or 'Test settings check passed')
    raise SystemExit(1 if problems else 0)
