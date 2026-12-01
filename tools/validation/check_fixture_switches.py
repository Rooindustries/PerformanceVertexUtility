from __future__ import annotations
import os, runpy; runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vm_guard.py'))

from pathlib import Path
import re
import tempfile

SWITCH = re.compile(r'AllowFixtureExecution|AllowDisposableFixtureApply|FixtureMarkerKey', re.IGNORECASE)
DIRECTIVE = re.compile(r'\s*#\s*(if|elif|else|endif)\b\s*(.*?)\s*$')
HOOKS = {'ROO_INDUSTRIES_TEST_HOOKS', 'GOVERNOR_TEST_HOOKS'}
STRING_START = re.compile(r'(\$*@\$*|\$*)("+)')
PRODUCT = ('backend/native/Optimizer.Core', 'backend/native/Optimizer.Host', 'backend/native/Optimizer.SessionHost', 'docs/internal/frontend')
SKIP = {'bin', 'obj'}


def advance(line: str, state: str | int | None) -> str | int | None:
    i = 0
    while i < len(line):
        if state == 'block':
            end = line.find('*/', i)
            if end < 0:
                return state
            state, i = None, end + 2
        elif state == 'verbatim':
            end = line.find('"', i)
            if end < 0:
                return state
            i = end + (2 if line.startswith('""', end) else 1)
            state = state if line.startswith('""', end) else None
        elif isinstance(state, int):
            end = line.find('"' * state, i)
            if end < 0:
                return state
            state, i = None, end + state
        elif line.startswith('//', i):
            return None
        elif line.startswith('/*', i):
            state, i = 'block', i + 2
        elif line[i] == "'":
            i = skip_quoted(line, i + 1, "'")
        else:
            start = STRING_START.match(line, i)
            if not start:
                i += 1
            elif '@' in start.group(1):
                state, i = 'verbatim', start.start(2) + 1
            elif len(start.group(2)) >= 3:
                state, i = len(start.group(2)), start.end()
            else:
                i = start.end() if len(start.group(2)) == 2 else skip_quoted(line, start.end(), '"')
    return state


def skip_quoted(line: str, i: int, quote: str) -> int:
    while i < len(line) and line[i] != quote:
        i += 2 if line[i] == '\\' else 1
    return i + 1


def check(root: Path | str) -> list[str]:
    root = Path(root)
    failures = []
    for folder in PRODUCT:
        for path in sorted((root / folder).rglob('*')):
            relative = path.relative_to(root)
            if path.suffix.lower() not in ('.cs', '.xaml') or SKIP.intersection(relative.parts) or not path.is_file():
                continue
            branches = []
            state = None
            for number, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
                preprocessor = state is None and line.lstrip().startswith('#')
                directive = DIRECTIVE.match(line) if preprocessor else None
                if not preprocessor:
                    state = advance(line, state)
                if directive:
                    kind, condition = directive.groups()
                    condition = condition.split('//')[0].strip()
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
        'a test-hook directive inside a block comment': ({app: '/*\n#if ROO_INDUSTRIES_TEST_HOOKS\n*/\nargs += " -AllowFixtureExecution";'}, True),
        'a test-hook directive inside a verbatim string': ({app: 'const string Text = @"\n#if ROO_INDUSTRIES_TEST_HOOKS\n";\nargs += " -AllowFixtureExecution";'}, True),
        'a test-hook directive inside a raw string': ({helper: 'const string Text = """\n#if GOVERNOR_TEST_HOOKS\n""";\nstring[] fixture = ["-AllowFixtureExecution"];'}, True),
        'a test-hook directive with a trailing comment': ({helper: '#if GOVERNOR_TEST_HOOKS // test builds only\nstring[] fixture = ["-AllowFixtureExecution"];\n#endif'}, False),
        'a test-hook directive after a closed block comment': ({app: '/* note\n*/\n#if ROO_INDUSTRIES_TEST_HOOKS\nconst string S = " -AllowDisposableFixtureApply";\n#endif'}, False),
        'a test-hook directive after a string holding a comment opener': ({app: 'const string Glob = "/*";\n#if ROO_INDUSTRIES_TEST_HOOKS\nconst string S = " -AllowDisposableFixtureApply";\n#endif'}, False),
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
