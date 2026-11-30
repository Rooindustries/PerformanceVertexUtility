from __future__ import annotations

from pathlib import Path
import re
import tempfile

SWITCH = re.compile(r'AllowFixtureExecution|AllowDisposableFixtureApply|FixtureMarkerKey', re.IGNORECASE)
DIRECTIVE = re.compile(r'\s*#\s*(if|elif|else|endif)\b\s*(.*?)\s*$')
HOOKS = {'ROO_INDUSTRIES_TEST_HOOKS', 'GOVERNOR_TEST_HOOKS'}
PRODUCT = ('backend/native/Optimizer.Core', 'backend/native/Optimizer.Host', 'backend/native/Optimizer.SessionHost', 'docs/internal/frontend')
SKIP = {'bin', 'obj'}


def check(root: Path | str) -> list[str]:
    root = Path(root)
    failures = []
    for folder in PRODUCT:
        for path in sorted((root / folder).rglob('*')):
            relative = path.relative_to(root)
            if path.suffix.lower() not in ('.cs', '.xaml') or SKIP.intersection(relative.parts) or not path.is_file():
                continue
            branches = []
            for number, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
                directive = DIRECTIVE.match(line)
                if directive:
                    kind, condition = directive.groups()
                    if kind == 'if':
                        branches.append(condition in HOOKS)
                    elif kind == 'endif' and branches:
                        branches.pop()
                    elif branches:
                        branches[-1] = False
                elif SWITCH.search(line) and not any(branches):
                    failures.append(f'{relative.as_posix()}:{number}: a release build would send a test fixture switch; send it only inside #if ROO_INDUSTRIES_TEST_HOOKS or #if GOVERNOR_TEST_HOOKS')
    return failures


def negative_controls() -> dict[str, bool]:
    app = 'docs/internal/frontend/App/Services/Live.cs'
    helper = 'backend/native/Optimizer.Host/Program.cs'
    cases = {
        'an app restore that sends the fixture switch in every build': ({app: 'args += " -ConfirmApply -AllowDisposableFixtureApply";'}, True),
        'the app switch inside its test-hook branch': ({app: '#if ROO_INDUSTRIES_TEST_HOOKS\nconst string S = " -AllowDisposableFixtureApply";\n#else\nconst string S = "";\n#endif'}, False),
        'the app switch in the release branch of a test-hook check': ({app: '#if ROO_INDUSTRIES_TEST_HOOKS\nconst string S = "";\n#else\nconst string S = " -AllowDisposableFixtureApply";\n#endif'}, True),
        'the app switch after its test-hook branch ends': ({app: '#if ROO_INDUSTRIES_TEST_HOOKS\n#endif\nargs += " -allowfixtureexecution";'}, True),
        'the app switch under another build condition': ({app: '#if DEBUG\nargs += " -AllowFixtureExecution";\n#endif'}, True),
        'a helper that passes the fixture switch in every build': ({helper: 'string[] fixture = ["-AllowFixtureExecution"];'}, True),
        'the helper switch inside its test-hook branch': ({helper: '#if GOVERNOR_TEST_HOOKS\nstring[] fixture = ["-AllowFixtureExecution"];\n#else\nstring[] fixture = [];\n#endif'}, False),
        'a validation tool that sends the switch': ({'tools/validation/X/Program.cs': 'args += " -AllowFixtureExecution";'}, False),
        'build output': ({'docs/internal/frontend/App/obj/Live.g.cs': 'args += " -AllowFixtureExecution";'}, False),
    }
    results = {}
    for label, (sources, should_fail) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for relative, source in sources.items():
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                (root / relative).write_text(source, encoding='utf-8')
            results[label] = bool(check(root)) == should_fail
    return results


if __name__ == '__main__':
    found = check(Path(__file__).resolve().parents[2])
    print('\n'.join(found) if found else 'Fixture switches: OK')
    raise SystemExit(1 if found else 0)
