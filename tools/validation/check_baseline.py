"""Validate maintained data contracts and repository structure without running the app."""
from __future__ import annotations

import argparse
import base64
import json
from pathlib import Path
import re
import runpy
import sys
import tempfile
import xml.etree.ElementTree as ET

try:
    from jsonschema import Draft202012Validator
except ImportError:
    raise SystemExit('Install validation dependencies: python -m pip install -r tools/validation/requirements.txt')

ROOT = Path(__file__).resolve().parents[2]


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate JSON key: {key}')
        result[key] = value
    return result


def read_json(path):
    return json.loads(path.read_text(encoding='utf-8-sig'), object_pairs_hook=unique_object)


def public_hygiene_text(relative: str, source: str):
    if relative != 'backend/catalogs/upstream-settings-inventory.json':
        return source
    catalog = json.loads(source, object_pairs_hook=unique_object)
    # Inventoried third-party application names, package IDs and publisher links
    # are source facts. Keep authored explanations subject to the normal check.
    for app in catalog.get('applications', []):
        if app.get('sourceId') != 'winutil' or app.get('recordKind') != 'application-package':
            continue
        for key in ('id', 'sourceSettingId', 'displayName', 'packageIds', 'publisherWebsite'):
            app.pop(key, None)
        for reference in app.get('evidenceRefs', []):
            reference.pop('symbol', None)
    return json.dumps(catalog)


def code_loading_failures(root: Path):
    def quoted(text):
        return re.findall(r"[\"']([A-Za-z0-9_()]+)[\"']", text)
    def same(label, found, wanted, failures):
        if len(found) != len(set(found)) or set(found) != set(wanted):
            failures.append(f'{label}: differs from RuntimeEnvironment (missing {sorted(set(wanted) - set(found))}, extra {sorted(set(found) - set(wanted))})')
    csharp = (root / 'backend/native/Optimizer.Core/RuntimeEnvironment.cs').read_text(encoding='utf-8-sig')
    def array(label):
        match = re.search(label + r'\s*=\s*\[(.*?)\];', csharp, re.S)
        return quoted(match.group(1)) if match else []
    def method(name):
        match = re.search(r'public static void ' + name + r'\(\)\s*\{(.*?)\n    \}', csharp, re.S)
        return match.group(1) if match else ''
    prefixes = array('ClearPrefixes')
    pinned = array('Pinned')
    failures = []
    if not prefixes or not pinned:
        return ['backend/native/Optimizer.Core/RuntimeEnvironment.cs: ClearPrefixes or Pinned was not found']
    development = array('DevelopmentCodeLoading') + array('DevelopmentClearOnly')
    if not development or len(development) != len(set(development)):
        failures.append('RuntimeEnvironment.cs: the development-only name list is missing or lists a name twice')
    if any(not name.endswith('_') for name in prefixes):
        failures.append('RuntimeEnvironment.cs: every clearing prefix must end in an underscore')
    for name in ('Sanitize', 'RequireClean'):
        if 'Prefixed()' not in method(name):
            failures.append(f'RuntimeEnvironment.cs {name}: a release build must work by prefix (Prefixed()), not by a name list')
    powershell = (root / 'backend/scripts/BrandCompatibility.Common.ps1').read_text(encoding='utf-8-sig')
    def ps(label):
        match = re.search(r'\$script:' + label + r'=@\((.*?)\)\r?\n', powershell, re.S)
        return quoted(match.group(1)) if match else []
    same('PowerShell RooIndustriesClearedPrefixes', ps('RooIndustriesClearedPrefixes'), prefixes, failures)
    same('PowerShell RooIndustriesPinnedVariables (pinned to 0)', ps('RooIndustriesPinnedVariables'), pinned, failures)
    if 'RooIndustriesCodeLoadingVariables' in powershell:
        failures.append('BrandCompatibility.Common.ps1 still defines a code-loading name list; use RooIndustriesClearedPrefixes')
    launcher = (root / 'backend/scripts/Start-RooIndustriesHelper.cmd').read_text(encoding='utf-8')
    lines = [line.rstrip('\r') for line in launcher.split('\n')]
    loops = re.findall(r'for %%p in \(([^)]*)\) do', launcher)
    if len(loops) < 3:
        failures.append('Start-RooIndustriesHelper.cmd: expected the prefix loop in the listing, the clear pass and the final check')
    for loop in loops:
        same('Start-RooIndustriesHelper.cmd prefix loop', loop.split(), prefixes, failures)
    same('Start-RooIndustriesHelper.cmd (pinned to 0)', re.findall(r'(?m)^set ([A-Za-z0-9_()]+)=0\r?$', launcher), pinned, failures)
    for name in re.findall(r'(?m)^set ([A-Za-z0-9_()]+)=\r?$', launcher):
        if name != 'RANDOM':
            failures.append(f'Start-RooIndustriesHelper.cmd clears {name} by name; the launcher must clear by prefix')
    if re.search(r"(?i)for /f[^\n]*in \([`']", launcher):
        failures.append('Start-RooIndustriesHelper.cmd enumerates with for /f over a command, which starts a second command interpreter')
    checks = re.findall(r'if not errorlevel 1 exit /b (\d+)', launcher)
    if len(checks) != 1 or checks[0] == '87':
        failures.append('Start-RooIndustriesHelper.cmd needs exactly one final check that exits with its own code (not 87) when a prefixed variable is left')
    final = next((index for index, line in enumerate(lines) if 'exit /b ' + (checks[0] if checks else '-') in line), len(lines))
    helper = next((index for index, line in enumerate(lines) if '"%P1%"' in line), len(lines))
    internal = {'@echo', 'setlocal', 'set', 'call', 'for', 'if', 'exit', 'goto', 'del', '(for'}
    subroutine = lines[next((index for index, line in enumerate(lines) if line.startswith(':clear')), len(lines)):]
    for line in lines[:final + 1] + subroutine:
        word = line.split(' ')[0].lower() if line.strip() else ''
        if word and not word.startswith(':') and word not in internal:
            failures.append(f'Start-RooIndustriesHelper.cmd runs {word} before the variables are cleared: {line.strip()}')
    if final > helper:
        failures.append('Start-RooIndustriesHelper.cmd starts the helper before the final check')
    installer = (root / 'tools/release/SetupProcess.iss').read_text(encoding='utf-8-sig')
    procedure = re.search(r'procedure ClearCodeLoading;.*?\nend;', installer, re.S)
    body = procedure.group(0) if procedure else ''
    prefix_block = re.search(r'Prefixes := \[(.*?)\];', installer, re.S)
    same('SetupProcess.iss HasClearedPrefix', quoted(prefix_block.group(1)) if prefix_block else [], prefixes, failures)
    arrays = re.findall(r'Names := \[(.*?)\];', body, re.S)
    same('SetupProcess.iss ClearCodeLoading (pinned to 0)', quoted(arrays[0]) if arrays else [], pinned, failures)
    if len(arrays) != 1 or 'PrefixedNames' not in body:
        failures.append('SetupProcess.iss ClearCodeLoading must clear by PrefixedNames and keep only the pinned list')
    return failures


def code_loading_negative_controls(root: Path):
    sources = {
        'backend/native/Optimizer.Core/RuntimeEnvironment.cs': (lambda text: text.replace('Release ? Prefixed() :', 'Release ? DevelopmentCodeLoading :', 1), 'Sanitize by a list'),
        'backend/scripts/BrandCompatibility.Common.ps1': (lambda text: text.replace("$script:RooIndustriesClearedPrefixes=", "$script:RooIndustriesCodeLoadingVariables=@('DOTNET_GCName')\n$script:RooIndustriesClearedPrefixes=", 1), 'PowerShell name list'),
        'backend/scripts/Start-RooIndustriesHelper.cmd': (lambda text: text.replace('set DOTNET_EnableDiagnostics=0\r\n', 'set DOTNET_GCName=\r\nset DOTNET_EnableDiagnostics=0\r\n', 1), 'launcher name list'),
        'tools/release/SetupProcess.iss': (lambda text: text.replace('Names := PrefixedNames;', "Names := ['DOTNET_GCName'];", 1), 'installer name list'),
    }
    results = {}
    for relative, (mutate, label) in sources.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            for needed in sources:
                target = temporary / needed
                target.parent.mkdir(parents=True, exist_ok=True)
                text = (root / needed).read_bytes().decode('utf-8')
                target.write_bytes((mutate(text) if needed == relative else text).encode('utf-8'))
            results[label] = bool(code_loading_failures(temporary))
    return results


def branding_negative_controls():
    check = runpy.run_path(str(Path(__file__).with_name('check_branding.py')))['check']
    prefix = 'Ro' + 'o'
    legacy = prefix + 'LegacyThing'
    exception = {'text': legacy, 'files': ['listed.ps1'], 'reason': 'fixture'}
    location = 'tools/validation/branding-exceptions.json'
    cases = {
        'new short name': ([], {'fixture.ps1': prefix + 'NewThing'}, ['fixture.ps1:1: shortened product reference']),
        'listed exception': ([exception], {'listed.ps1': legacy}, []),
        'unlisted exception': ([exception], {'listed.ps1': legacy, 'unlisted.ps1': legacy}, ['unlisted.ps1:1: shortened product reference']),
        'another short name on an excepted line': ([exception], {'listed.ps1': legacy + ' ' + prefix + 'Other'}, ['listed.ps1:1: shortened product reference']),
        'stale exception': ([exception], {'listed.ps1': 'unchanged'}, [f'{location}: stale exception {legacy!r} in listed.ps1']),
        'stale file in a used exception': ([dict(exception, files=['listed.ps1', 'other.ps1'])], {'listed.ps1': legacy, 'other.ps1': 'unchanged'}, [f'{location}: stale exception {legacy!r} in other.ps1']),
        'full name exception': ([dict(exception, text=prefix + 'IndustriesFine')], {'listed.ps1': prefix + 'IndustriesFine'}, [f'{location}: exception {prefix + "IndustriesFine"!r} is not shortened']),
        'empty exception reason': ([dict(exception, reason='')], {'listed.ps1': legacy}, [f'{location}: exception {legacy!r} has an empty reason']),
        'exception without files': ([dict(exception, files=[])], {'listed.ps1': legacy}, [f'{location}: exception {legacy!r} lists no files', 'listed.ps1:1: shortened product reference']),
    }
    results = {}
    for label, (exceptions, files, expected) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            manifest = temporary / location
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({'exceptions': exceptions}), encoding='utf-8')
            for relative, source in files.items():
                (temporary / relative).write_text(source, encoding='utf-8')
            results[label] = check(temporary) == expected
    return results


def path_lint_failures(root: Path):
    update = root / 'tools/validation/Update'
    if not (update / 'run_harness_checks.py').is_file():
        return []
    lint_tree = runpy.run_path(str(update / 'run_harness_checks.py'))['lint_tree']
    failures = []
    for folder in ('Update', 'Tour'):
        try:
            lint_tree(root / 'tools/validation' / folder)
        except RuntimeError as error:
            failures.append(f'Path lint tools/validation/{folder}: {error}')
    return failures


def path_lint_negative_controls():
    lint_tree = runpy.run_path(str(Path(__file__).with_name('Update') / 'run_harness_checks.py'))['lint_tree']
    target = 'tools/validation/Update/x.ps1'
    line = 'Remove-' + 'Item -LiteralPath $x'
    entry = {'file': target, 'line': 1, 'text': line, 'reason': 'fixture'}
    cases = {
        'forbidden token': ({target: line}, None, True),
        'clean file': ({target: '$x = 1'}, None, False),
        'allowlisted line': ({target: line}, [entry], False),
        'allowlist entry without a reason': ({target: line}, [dict(entry, reason='')], True),
        'allowlist entry for another line': ({target: '$x = 1\n' + line}, [entry], True),
        'build output ignored': ({target: '$x = 1', 'tools/validation/Update/bin/Release/x.dll': line, 'tools/validation/Update/obj/x.ps1': line}, None, False),
    }
    results = {}
    for label, (files, allowlist, should_fail) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            stubs = {'tools/validation/windows_ssh.py': '', 'tools/validation/LoadTimes/CleanupOwnership.Common.ps1': ''}
            for relative, source in {**stubs, **files}.items():
                (temporary / relative).parent.mkdir(parents=True, exist_ok=True)
                (temporary / relative).write_text(source, encoding='utf-8')
            if allowlist is not None:
                (temporary / 'tools/validation/path-lint-allowlist.json').write_text(json.dumps(allowlist), encoding='utf-8')
            try:
                lint_tree(temporary / 'tools/validation/Update')
                failed = False
            except RuntimeError as error:
                failed = any(relative in str(error) for relative in files)
            results[label] = failed == should_fail
    return results


def public_surface_negative_controls():
    check = runpy.run_path(str(Path(__file__).with_name('check_public_surface.py')))['check']
    sid = 'S-1-5-21-'
    users = 'C:\\Users\\'
    computer = '$env:COMPUTER' + 'NAME'
    cases = {
        'real account SID': ({'a.ps1': "$s='" + sid + "1234567890-1234567890-1234567890-1001'"}, ['a.ps1:1: account SID']),
        'fake account SIDs': ({'a.ps1': sid + '1-2-3-1001 ' + sid + '111-222-333-1002 ' + sid + '111111111-222222222-333333333-1001'}, []),
        'user folder name': ({'a.json': '"' + users.replace('\\', '\\\\') + 'jdoe\\\\x"\n' + users + 'jdoe\nC:/Users/' + 'jdoe/x'}, ['a.json:1: user folder name', 'a.json:2: user folder name', 'a.json:3: user folder name']),
        'placeholder user folders': ({'a.txt': users + 'Public\\x ' + users + 'Default User\\x ' + users + 'Client\\x ' + users + 'John Smith\\x' + ' ' + users + "J'+[char]0xFC"}, []),
        'home folder name': ({'a.sh': '/home/' + 'jdoe/x\n/Users/' + 'jdoe/y'}, ['a.sh:1: home folder name', 'a.sh:2: home folder name']),
        'placeholder home folders': ({'a.sh': '/home/' + 'runner/x /Users/' + 'example/y'}, []),
        'tailnet address': ({'a.md': '100.' + '101.2.3\n100.' + '63.1.1 100.' + '128.1.1'}, ['a.md:1: tailnet address']),
        'private network address': ({'a.md': '192.' + '168.1.20\n10.' + '0.19041.1'}, ['a.md:1: private network address']),
        'tailnet host name': ({'a.md': 'box.tail1234.ts' + '.net'}, ['a.md:1: tailnet host name']),
        'email address': ({'a.txt': 'ok\nok\njdoe@' + 'gmail.com\nme@example.com GetTickCount@kernel32.dll'}, ['a.txt:3: email address']),
        'computer name literal': ({'a.ps1': 'if(' + computer + " -cne 'PC-1'){}\nif('PC-1' -ieq " + computer + '){}\nif(' + computer + ' -cne $ExpectedMachine){}' + "\nparam([string]$Expected" + "Machine='PC-1')\nparam([string]$Expected" + "Computer='')"}, ['a.ps1:1: computer name literal', 'a.ps1:2: computer name literal', 'a.ps1:4: computer name literal']),
        'remote host literal': ({'a.py': 'w.inv' + "oke('test-pc', m, s)\n" + 'HO' + "ST = 'test-pc'\nhost = 'must-not-connect.invalid' if x else args.host\nw.inv" + "oke(args.host, m, s)" + "\nself.inv" + "oke('& ' + w.ps_literal(x), timeout=5)", 'a.ps1': 'w.inv' + "oke('test-pc', m, s)"}, ['a.py:1: remote host literal', 'a.py:2: remote host literal']),
    }
    results = {}
    for label, (files, expected) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            for relative, source in files.items():
                (temporary / relative).write_text(source, encoding='utf-8')
            results[label] = sorted(check(temporary)) == sorted(expected)
    return results


def product_name_negative_controls():
    check = runpy.run_path(str(Path(__file__).with_name('check_product_name.py')))['check']
    name = 'Ro' + 'o Industries'
    location = 'tools/validation/product-name-exceptions.json'
    shipped = 'backend/scripts/Shipped.ps1'
    kept = "'" + name + " kept'"
    exception = {'text': kept, 'files': [shipped], 'reason': 'fixture'}
    cases = {
        'product name in shipped text': ([], {shipped: name + ' checked it'}, [f'{shipped}:1: product name in shipped text']),
        'website in shipped text': ([], {shipped: 'rooindustries' + '.com'}, [f'{shipped}:1: product name in shipped text']),
        'product name in a test script': ([], {'backend/scripts/Test-Shipped.ps1': name + ' fixture'}, []),
        'product name outside shipped folders': ([], {'docs/notes.md': name}, []),
        'listed exception': ([exception], {shipped: kept}, []),
        'another product name on an excepted line': ([exception], {shipped: kept + ' ' + name}, [f'{shipped}:1: product name in shipped text']),
        'stale exception': ([exception], {shipped: 'unchanged'}, [f'{location}: stale exception {kept!r} in {shipped}']),
        'empty exception reason': ([dict(exception, reason='')], {shipped: kept}, [f'{location}: exception {kept!r} has an empty reason']),
    }
    results = {}
    for label, (exceptions, files, expected) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            manifest = temporary / location
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({'exceptions': exceptions}), encoding='utf-8')
            for relative, source in files.items():
                (temporary / relative).parent.mkdir(parents=True, exist_ok=True)
                (temporary / relative).write_text(source, encoding='utf-8')
            results[label] = check(temporary) == expected
    return results


def fixture_cleanup_binding_violations(source):
    function = ''
    for number, line in enumerate(source.splitlines(), 1):
        match = re.match(r'function\s+([\w-]+)', line, re.I)
        if match:
            function = match[1].lower()
        if function == 'resolve-value':
            continue
        if function == 'get-removal' and line.strip() in (
            '$bindings = @{}',
            '$bindings[$key] += @([pscustomobject]@{Node=$a; CanBeBlock=$canBeBlock})',
            'foreach ($a in $tree.FindAll({param($n) $n -is [AssignmentStatementAst]}, $true)) {',
        ):
            continue
        if function == 'get-commandtail' and line.strip() in (
            '$part.Parent.Right -eq $part) {', '$value = $part.Parent.Right',
        ):
            continue
        if (re.search(r'\bGet-Variable\b.*\bbindings\b', line, re.I) or
                re.search(r'\$\{?bindings\b|\bAssignmentStatementAst\b|\.\s*Right\b', line, re.I)):
            yield number


def fixture_cleanup_tail_violations(source):
    function, branch, depth = '', '', 0
    tail_depth, tail_return_depth = 0, None
    for number, line in enumerate(source.splitlines(), 1):
        match = re.match(r'function\s+([\w-]+)', line, re.I)
        if match:
            function = match[1].lower()
            tail_depth, tail_return_depth = 0, None
        stripped = line.strip()
        if function == 'get-removal' and stripped == "if ($name -in 'Start-Process','saps','start') {":
            branch = 'resolved'
        elif branch == 'resolved' and depth == 1 and stripped == '} else {':
            branch = 'syntax'
        if branch in ('resolved', 'syntax'):
            depth += line.count('{') - line.count('}')
            if depth == 0:
                branch = 'after'
        if function == 'get-commandtail':
            change = line.count('{') - line.count('}')
            if (tail_return_depth is not None and re.search(r'^\s*}\s*(?:else|elseif)\b', line, re.I) and
                    not re.search(r'EncodedCommand', line, re.I)):
                tail_return_depth = None
            if tail_return_depth is None and re.search(
                    r'\b(?:if|elseif)\b.*\$Text.*EncodedCommand.*\{\s*$', line, re.I):
                tail_return_depth = tail_depth + change
            if tail_return_depth is not None and re.search(r'\breturn\b', line, re.I):
                yield number
            tail_depth += change
            if tail_return_depth is not None and tail_depth < tail_return_depth:
                tail_return_depth = None
            continue
        encoded = re.search(r'\bGet-EncodedFlag\s+\$|\bGet-CommandTail\b.*\s-Encoded\b', line, re.I)
        resolved = (branch == 'resolved' and not re.search(r'\bGet-EncodedFlag\b', line, re.I) and
                    re.search(r'\bGet-CommandTail\s+-(?:Text\s+\$argument\.Value\.Value|Pieces\s+\$list)\s+-Encoded\b',
                              line, re.I))
        if encoded and not (resolved or function == 'get-csharpremoval' or
                            function == 'get-removal' and branch == 'syntax'):
            yield number
        if (re.search(r'\$(items|elements|args|arguments)\s*\[\s*(\$\w+\s*\+\s*1|\+\+\$\w+|\$next|-1)\s*\]', line, re.I)
                or re.search(r'\$flag\.Argument\b|\.CommandElements\s*\[(?!0\])', line, re.I)
                or re.search(r'(?:EncodedCommand|EncodedArguments|Command\|c).*?\\s[+*]', line, re.I)):
            yield number


def fixture_cleanup_negative_controls():
    cleanup = runpy.run_path(str(Path(__file__).with_name('check_fixture_cleanup.py')))
    check = cleanup['check']

    def context(statement, owner='script', sources=()):
        return cleanup['site_key']({'owner': owner, 'statement': statement, 'sources': sources})

    location = 'tools/validation/fixture-cleanup-allowlist.json'
    cs = 'tools/validation/Example/Checks.cs'
    ps = 'backend/scripts/Test-Example.ps1'
    parent = 'hive.DeleteSubKey("Software\\\\RooIndustriesExampleTests", false);'
    entry = {'file': cs, 'target': '"Software\\\\RooIndustriesExampleTests"', 'reason': 'fixture'}
    entry['contexts'] = [context(parent)]
    cases = {
        'fixed registry parent': ([], {cs: parent}, [f'{cs}:1:']),
        'unique registry key': ([], {cs: 'var name = "Software\\\\X\\\\" + Guid.NewGuid().ToString("N");\nhive.DeleteSubKeyTree(name, false);'}, []),
        'helper-owned registry key': ([], {cs: 'owned?.Dispose();\nhive.DeleteSubKey(created[index], false);'}, []),
        'class constant': ([], {cs: 'static class Other { public const string Root = @"Software\\X"; }\n'
                                     'static class Uses { void Run() { hive.DeleteSubKeyTree(Other.Root, false); '
                                     'game.Root.Delete(); Directory.Delete(game.Root, true); } }'},
                           [f'{cs}:2: unsafe recursive', f'{cs}:2: cleanup removes']),
        'fixed task through a variable': ([], {ps: "$task='RooIndustriesExample'\nUnregister-ScheduledTask -TaskName $task -Confirm:$false"}, [f'{ps}:2:']),
        'fixed folder from environment': (
            [], {ps: "$work=Join-Path $env:ProgramData 'RooIndustriesExample'\n"
                     "Remove-Item -LiteralPath $work -Recurse -Force"},
            [f'{ps}:2: unsafe recursive', f'{ps}:2: cleanup removes']),
        'unique folder': ([], {ps: "$work=Join-Path $env:TEMP ('roo-industries-'+[Guid]::NewGuid().ToString('N'))\n"
                                    "Remove-Item -LiteralPath $work -Recurse -Force"}, [f'{ps}:2: unsafe recursive']),
        'fixed task through a wrapper': ([], {ps: "function Remove-Task([string]$Name){Unregister-ScheduledTask -TaskName $Name -Confirm:$false}\n$stray='RooIndustriesExample'\nRemove-Task $stray"}, [f'{ps}:3:']),
        'fixed task from a case table': ([], {ps: "$cases=@(\n@{name='RooIndustriesExample';exe='x.exe'}\n)\nforeach($case in $cases){Unregister-ScheduledTask -TaskName $case.name -Confirm:$false}"}, [f'{ps}:4:']),
        'fixed account': ([], {ps: "$account='rooexample'\n& net.exe user $account /delete"}, [f'{ps}:2:']),
        'process environment variable': ([], {ps: "Remove-Item -LiteralPath 'Env:\\ROO_INDUSTRIES_EXAMPLE'"}, []),
        'listed proof': ([entry], {cs: parent}, []),
        'listed proof without a reason': ([dict(entry, reason=' ')], {cs: parent}, [f'{location}:']),
        'stale listed proof': ([entry], {cs: 'owned?.Dispose();'}, [f'{location}: stale']),
    }
    allowed = 'Remove-Item -LiteralPath $work -Recurse -Force'
    proof = {'file': ps, 'recursive': allowed, 'reason': 'fixture', 'contexts': [context(allowed)]}
    for label, extra in {
        'braced path': 'Remove-Item -LiteralPath "${x}" -Recurse -Force',
        'subexpression path': 'Remove-Item -LiteralPath $(if ($x) { $x } else { $y }) -Recurse -Force',
        'duplicate recursive statement': allowed,
        'here-string path': 'Remove-Item -LiteralPath @"\n${x} | ; }\n"@ -Recurse',
        'continued deletion': 'Remove-Item -LiteralPath $work `\n-Recurse',
        'recursive pipeline': 'Get-ChildItem "${x}" | Remove-Item -Recurse',
        'recursive walk': 'Get-ChildItem "${x}" -Recurse | ForEach-Object { $_.Delete() }',
        'splatted deletion': 'Remove-Item @params',
    }.items():
        setup = '$params=@{LiteralPath=$work;Recurse=$true}\n' if '@params' in extra else ''
        line = 3 if setup else 2
        cases[label] = ([proof], {ps: allowed + '\n' + setup + extra}, [f'{ps}:{line}: unsafe recursive'])
    walk = 'Get-ChildItem -LiteralPath $root -Recurse -Force'
    delete = 'Remove-Item -LiteralPath $root -Recurse'
    encoded = base64.b64encode(delete.encode('utf-16le')).decode()
    for label, extra in {
        **{f'alias {name}': f'{name} $root -Recurse' for name in ('rm', 'del', 'ri', 'rd', 'rmdir', 'erase')},
        'hashtable': 'Remove-Item @{LiteralPath=$root;Recurse=$true}',
        'nested walk': f'@({walk}) | ForEach-Object {{ if ($_) {{ $_.Delete() }} }}',
        'explicit recurse': 'Remove-Item $root -Recurse:$true',
        'grouped pipeline': f'({walk}) | Remove-Item -Force',
        'array pipeline': f'@({walk}) | ForEach-Object {{ $_.Delete() }}',
        'saved pipeline': f'$children = {walk}\n$children | Remove-Item -Force',
        'typed command': '[string]$cmd = "Remove-Item"\n& $cmd -LiteralPath $root -Recurse -Force',
        'typed splat': ("[hashtable]$opts = @{FilePath='cmd.exe'; ArgumentList='/c rd /s /q', $root}\n"
                        "Start-Process @opts"),
        'variable command': '$cmd="Remove-Item"\n& $cmd $root -Recurse',
        'invoked block': '$cmd={Remove-Item $root}\n$cmd.Invoke()',
        'expression': f"iex '{delete}'",
        'shell command': f"pwsh -Command '{delete}'",
        'encoded command': f'powershell -EncodedCommand {encoded}',
        'invalid encoding': 'pwsh -EncodedCommand !!!',
        'native process': "Start-Process rd -ArgumentList '/s',$root",
        'process splat': "$opts=@{FilePath='rd';ArgumentList='/s'}\nStart-Process @opts",
        'command interpreter': 'cmd /c rd /s $root',
        'native directory': 'rmdir /s $root',
        'mirror': 'robocopy source target /MIR',
        'purge': 'cmd /c robocopy source target /PURGE',
        'unknown recursion': '[IO.Directory]::Delete($root,$recursive)',
    }.items():
        line = extra.count('\n') + 1
        cases[label] = ([], {ps: extra}, [f'{ps}:{line}: unsafe recursive'])
    for label, write, read in (
        ('local write', '$local:children', '$children'),
        ('local read', '$children', '$local:children'),
        ('typed local', '[array]$local:children', '$children'),
        ('private braced', '${PrIvAtE:Children}', '$children'),
        ('global distinct', '$global:children', '$children'),
    ):
        body = f'function Clear-Fixture($root) {{\n{write} = {walk}\n{read} | Remove-Item -Force\n}}'
        expected = [] if label == 'global distinct' else [f'{ps}:3: unsafe recursive']
        cases[label] = ([], {ps: body}, expected)
    command = ('function Clear-Fixture($root) {\n[string]$local:cmd = "Remove-Item"\n'
               '& $cmd -LiteralPath $root -Recurse -Force\n}')
    cases['local command'] = ([], {ps: command}, [f'{ps}:3: unsafe recursive'])
    block = '$c={param($p) [IO.File]::Delete($p)}'
    cases['block command'] = ([], {ps: block + '\n& $c $root'}, [])
    mixed = block + '\n$c="Remove-Item"\n& $c -LiteralPath $root -Recurse'
    cases['mixed command'] = ([], {ps: mixed}, [f'{ps}:3: unsafe recursive'])
    recursive = '$c={param($p)\nRemove-Item -LiteralPath $p -Recurse -Force\n}\n& $c $root'
    cases['recursive block body'] = ([], {ps: recursive}, [f'{ps}:2: unsafe recursive'])
    payload = r"'Remove-Item -LiteralPath C:\fixture -Recurse -Force'"
    for label, source, argument, write, read, unsafe in (
        ('encoded cast', f'$payload = {payload}', '[string]$payload', '$local:encoded', '$encoded', True),
        ('encoded spaces', f'$payload = {payload}', ' $payload ', '$local:encoded', '$encoded', True),
        ('encoded scoped read', f'$payload = {payload}', '[string]$payload', '$encoded', '$local:encoded', True),
        ('encoded safe', "$payload = 'Get-Item $root'", '[string]$payload', '$local:encoded', '$encoded', False),
        ('runtime delete', '$payload = "Remove-Item $root"', '[string]$payload', '$local:encoded', '$encoded', True),
        ('runtime safe', '$payload = "Get-Item $root"', '[string]$payload', '$local:encoded', '$encoded', False),
    ):
        body = (f'{source}\n{write} = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes({argument}))\n'
                f'pwsh -EncodedCommand {read}')
        cases[label] = ([], {ps: body}, [f'{ps}:3: unsafe recursive'] if unsafe else [])
    typed = '[string]$cmd = {Remove-Item}\n& $cmd -LiteralPath $root -Recurse -Force'
    cases['string block'] = ([], {ps: typed}, [f'{ps}:2: unsafe recursive'])
    cases['typed block'] = ([], {ps: '[scriptblock]$cmd = {Get-Item}\n& $cmd $root'}, [])
    cases['typed file block'] = ([], {ps: '[scriptblock]' + block + '\n& $c $root'}, [])
    for suffix in ('', '[0]', '.FullName'):
        job = f"$files = @('x')\nStart-Job {{\n$files = {walk}\n$using:files{suffix} | Remove-Item -Force\n}}"
        cases[f'using files{suffix}'] = ([], {ps: job}, [])
    script = f'$children = {walk}\nfunction Clear-Fixture {{ $script:children | Remove-Item -Force }}'
    cases['script read'] = ([], {ps: script}, [f'{ps}:2: unsafe recursive'])
    control = 'tools/validation/RedirectedFolders/Clear-DirectPoisonControl.ps1'
    root = Path(__file__).resolve().parents[2]
    entries = [e for e in json.loads((root / location).read_text(encoding='utf-8-sig')) if e['file'] == control]
    lines = (root / control).read_text(encoding='utf-8-sig').splitlines()
    for scope in ('local', 'script'):
        second = lines[6].replace('$files', f'${scope}:files').replace('$root', '$Scratch')
        changed = '\n'.join([*lines[:7], second, *lines[7:]])
        cases[f'{scope} second walk'] = (entries, {control: changed},
                                         [f'{control}:12: unsafe recursive', f'{location}: stale'])

    def variants(name, bad, good, cast, target='$copy'):
        return {
            'direct': f'{target} = {bad}',
            'cast': f'{target} = [{cast}]({bad})',
            'copy': f'{name} = {bad}\n{target} = {name}',
            'copy+cast': f'{name} = {bad}\n{target} = [{cast}]{name}',
            '2-hop': f'{name} = {bad}\n$middle = $local:{name[1:]}\n{target} = ($middle)',
            'array copy': f'{name} = {bad}\n{target} = @({name})',
            'reassigned': f'{target} = {bad}\n{target} = {good}',
        }

    safe_payload = "'Get-Item -LiteralPath C:\\fixture'"
    safe_encoded = base64.b64encode('Get-Item'.encode('utf-16le')).decode()
    encoder = '[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes([string]$payload))'
    byte_source = f'[Text.Encoding]::Unicode.GetBytes({payload})'
    launch = 'Start-Process pwsh -ArgumentList $copy'
    array = "@('-NoProfile','-EncodedCommand',$encoded)"
    prefix = f'$payload = {payload}\n$encoded = {encoder}\n'
    safe_walk = 'Get-ChildItem -LiteralPath $root -File -Force'
    rows = (
        ('enumeration', '$files', walk, safe_walk, 'object[]', '', 'foreach ($f in $copy) { [IO.File]::Delete($f) }'),
        ('pipeline', '$files', walk, safe_walk, 'object', '', '$copy | Remove-Item -Force'),
        ('command', '$cmd', "'Remove-Item'", "'Get-Item'", 'string', '', '& $copy -LiteralPath $root -Recurse'),
        ('payload', '$body', payload, safe_payload, 'string', '', 'pwsh -Command $copy'),
        ('short', '$body', payload, safe_payload, 'string', '', 'pwsh -c $copy'),
        ('expression', '$body', payload, safe_payload, 'string', '', 'iex $copy'),
        ('encoded', '$encoded', f"'{encoded}'", f"'{safe_encoded}'", 'string', '', 'pwsh -EncodedCommand $copy'),
        ('bytes', '$body', payload, safe_payload, 'string', '',
         '$encoded = ' + encoder.replace('$payload', '$copy') + '\npwsh -EncodedCommand $encoded'),
        ('base64', '$bytes', byte_source, byte_source.replace(payload, safe_payload), 'byte[]', '',
         '$encoded = [Convert]::ToBase64String($copy)\npwsh -EncodedCommand $encoded'),
        ('arguments', '$arguments', array, "@('-NoProfile')", 'string[]', prefix, launch),
        ('splat', '$arguments', array, "@('-NoProfile')", 'string[]', prefix, 'pwsh @copy'),
        ('string', '$arguments', f"'-EncodedCommand {encoded}'", f"'-EncodedCommand {safe_encoded}'",
         'string', '', launch),
    )
    matrix = {}
    findings = []
    for entry_name, name, bad, good, cast, setup, call in rows:
        for form, binding in variants(name, bad, good, cast).items():
            source = f'{setup}{binding}\n{call}'
            safe = source.replace(payload, safe_payload) if setup else source.replace(bad, good)
            path = f'backend/scripts/Test-{entry_name}-{form}'
            matrix[path + '.ps1'] = source
            matrix[path + '-safe.ps1'] = safe
            findings.append(f'{path}.ps1:{len(source.splitlines())}: unsafe recursive')
    cases['binding matrix'] = ([], matrix, findings)

    body = f'$payload = {payload}\n$command="Write-Output ok; $payload"\n'
    indexed = ("$quoted = @('Remove-Item','C:\\fixture')\n"
               '$command="Write-Output ok;& $($quoted[0]) -LiteralPath $($quoted[1]) -Recurse -Force"\n')
    encoded_body = '$encoded = ' + encoder.replace('[string]$payload', '$command') + '\n'
    interpolated = {
        'direct': body + 'pwsh -Command "Write-Output ok; $command"',
        'assigned': body + 'pwsh -Command $command',
        'index': indexed + "& (Join-Path $PSHOME 'powershell.exe') -NoProfile -Command $command",
        'encoded': body + encoded_body + 'pwsh -EncodedCommand $encoded',
        'splat': body + "$opts = @{ArgumentList = @('-Command', $command)}\nStart-Process pwsh @opts",
        'reassigned': body + "$payload = 'Get-Date'\npwsh -Command $command",
        'string': body + '$args = "-Command $command"\nStart-Process pwsh -ArgumentList $args',
        'expression': body + 'Invoke-Expression $command',
        'unknown': body.replace('ok;', '$unknown;') + 'pwsh -c $command',
        'limit': "$n = " + '\n$n = '.join(map(str, range(9))) + '\n' +
                 body.replace('ok;', '$n $n;') + 'pwsh -Command $command',
    }
    for label, source in interpolated.items():
        path = f'backend/scripts/Test-Interpolated-{label}'
        safe = source.replace('Remove-Item', 'Get-ChildItem')
        cases[f'interpolated body / {label}'] = (
            [], {path + '.ps1': source, path + '-safe.ps1': safe},
            [f'{path}.ps1:{len(source.splitlines())}: unsafe recursive'])

    operator = (r"$cmd = $x -replace 'a','Remove-Item C:\t -Recurse -Force'" + '\n'
                "Start-Process pwsh -ArgumentList '-Command',$cmd")
    cases['process argument operator'] = ([], {ps: operator}, [f'{ps}:2: unsafe recursive'])
    governor = ("""$command=($wait -replace '^-NoProfile -NonInteractive -Command "','') -replace '"$',''""" + '\n'
                "Start-Process -FilePath $powershell -ArgumentList @('-NoProfile','-NonInteractive',"
                "'-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))")
    cases['process argument governor'] = ([], {ps: governor}, [])

    trailing = "@('-Command','Write-Output ok;',$p)"
    for label, call in {
        'last': "pwsh -Command 'Write-Output ok;' $p",
        'first': "pwsh -c $p '; Write-Output ok'",
        'unknown': "pwsh -Command 'Write-Output ok;' $p $unknown",
        'short': "powershell -c 'Write-Output ok;' $p",
        'iex': "iex 'Write-Output ok;' $p",
        'expression': "Invoke-Expression -Command 'Write-Output ok;' $p",
        'string': 'Start-Process pwsh -ArgumentList "-Command Write-Output ok; $p"',
        'array': f'Start-Process pwsh -ArgumentList {trailing}',
        'copy': f'$args1 = {trailing}\n$copy = $args1\nsaps pwsh $copy',
        'splat': f'$opts = @{{ArgumentList = {trailing}}}\nstart pwsh @opts',
        'encoded': f'pwsh -EncodedCommand {safe_encoded} $p',
        'encoded args': f'pwsh -EncodedCommand {safe_encoded} -Args $p',
        'command args': "pwsh -Command 'Write-Output ok' -args $p",
        'encoded arguments': f'pwsh -EncodedCommand {safe_encoded} -EncodedArguments $p',
        'encoded string': f'Start-Process pwsh -ArgumentList "-EncodedCommand {safe_encoded} $p"',
        'encoded copy': f"$copy = @('-EncodedCommand','{safe_encoded}',$p)\nStart-Process pwsh $copy",
        'encoded splat': f"$opts = @{{ArgumentList = @('-EncodedCommand','{safe_encoded}',$p)}}\n"
                         'Start-Process pwsh @opts',
    }.items():
        path = f'backend/scripts/Test-CommandParts-{label.replace(" ", "-")}'
        source = f'$p = {payload}\n{call}'
        safe = source.replace('Remove-Item', 'Get-ChildItem')
        cases[f'command parts / {label}'] = (
            [], {path + '.ps1': source, path + '-safe.ps1': safe},
            [f'{path}.ps1:{len(source.splitlines())}: unsafe recursive cleanup'])

    native = f'Process.Start("pwsh", "-EncodedCommand {safe_encoded} Remove-Item fixture -Recurse");'
    cases['command parts / native encoded'] = (
        [], {cs: native, cs.replace('Checks.cs', 'Safe.cs'): native.replace('Remove-Item', 'Get-Item')},
        [f'{cs}:1: unsafe recursive cleanup'])

    def serialized(value):
        xml = ('<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">'
               '<Obj RefId="0"><TN RefId="0"><T>System.Collections.ArrayList</T><T>System.Object</T></TN>'
               f'<LST><S>{value}</S></LST></Obj></Objs>')
        return base64.b64encode(xml.encode('utf-16le')).decode()

    def encoded_arguments(value, inline):
        data = serialized(value)
        if inline:
            return (f"$data = '{data}'\n"
                    f'Start-Process pwsh -ArgumentList "-EncodedCommand {safe_encoded} -EncodedArguments $data"')
        return f'pwsh -EncodedCommand {safe_encoded} -EncodedArguments {data}'

    for label, inline in (('serialized arguments', False), ('inline arguments', True)):
        source = encoded_arguments(delete, inline)
        cases[f'command parts / {label}'] = (
            [], {ps: source, ps.replace('Example', 'Safe'): encoded_arguments('Get-Item', inline)},
            [f'{ps}:{len(source.splitlines())}: unsafe recursive cleanup'])

    for label, source in {
        'direct-command': (
            "Start-Process pwsh -ArgumentList '-Command',"
            "'Get-Item -LiteralPath fixture-EncodedCommand -Force'"),
        'c-splat': ("$opts = @{ArgumentList = @('-c','Get-Item -LiteralPath fixture-EncodedCommand -Force')}\n"
                    'Start-Process pwsh @opts'),
        'array-copy': ("$parts = @('-Command','Get-Command -Name ConvertTo-EncodedCommand "
                       "-ErrorAction SilentlyContinue')\n$copy = $parts\n"
                       'Start-Process pwsh -ArgumentList $copy'),
    }.items():
        path = f'backend/scripts/Test-CommandFlagBoundary-{label}.ps1'
        cases[f'command flag boundary / {label}'] = ([], {path: source}, [])

    quoted = (f"""$a = '-EncodedCommand "{safe_encoded}"'\n"""
              f"""Start-Process pwsh -ArgumentList $a,'-EncodedArguments','{serialized(delete)}'""")
    path = 'backend/scripts/Test-ResolvedFlag-quoted-value-serialized-tail.ps1'
    cases['resolved encoded flag / quoted value with serialized tail'] = (
        [], {path: quoted}, [f'{path}:2: unsafe recursive cleanup'])

    flag = f"$a = '-EncodedCommand {safe_encoded}'\n"
    plain_delete = base64.b64encode('Remove-Item fixture -Recurse'.encode('utf-16le')).decode()
    for label, source in {
        'assigned': f'$p = {payload}\n{flag}Start-Process pwsh -ArgumentList $a,$p',
        'args': f'$p = {payload}\n{flag}Start-Process pwsh -Args $a,$p',
        'string': f'$p = {payload}\n{flag}Start-Process pwsh -ArgumentList "$a $p"',
        'array copy': f'$p = {payload}\n{flag}$b = @($a,$p)\n$c = $b\nsaps pwsh $c',
        'splat': f'$p = {payload}\n{flag}$b = @{{ArgumentList = @($a,$p)}}\nstart pwsh @b',
        'serialized': f"{flag}Start-Process pwsh -ArgumentList $a,'-EncodedArguments','{serialized(delete)}'",
        'unknown element': f"$a = '-EncodedCommand {plain_delete}'\nStart-Process pwsh -ArgumentList $a,$unknown",
        'interpolated value': (f'$p = {payload}\n$e = ' + encoder.replace('[string]$payload', '$p') + '\n'
                               'Start-Process pwsh -ArgumentList "-NoProfile -EncodedCommand $e $unknown"'),
    }.items():
        path = f'backend/scripts/Test-ResolvedFlag-{label.replace(" ", "-")}'
        safe = source.replace('Remove-Item', 'Get-ChildItem').replace(serialized(delete), serialized('Get-Item'))
        safe = safe.replace(plain_delete, safe_encoded)
        cases[f'resolved encoded flag / {label}'] = (
            [], {path + '.ps1': source, path + '-safe.ps1': safe},
            [f'{path}.ps1:{len(source.splitlines())}: unsafe recursive cleanup'])

    quoted ="""'-Command','"Remove-Item -LiteralPath C:\\fixture -Recurse -Force"'"""
    split = r"'-Command','& {', 'Remove-Item -LiteralPath C:\fixture -Recurse -Force', '}'"
    for label, source in {
        'quoted': f'Start-Process pwsh -ArgumentList {quoted}',
        'copy': f'$args1 = @({quoted})\n$copy = $args1\nStart-Process pwsh $copy',
        'splat': f'$opts = @{{ArgumentList = @({quoted})}}\nStart-Process pwsh @opts',
        'split': f'Start-Process pwsh -ArgumentList {split}',
        'unresolved': f"$part = {payload}\nStart-Process pwsh -ArgumentList '-c','& {{',$part,$end",
    }.items():
        path = f'backend/scripts/Test-ProcessArguments-{label}'
        safe = source.replace('Remove-Item', 'Get-ChildItem')
        cases[f'process arguments / {label}'] = (
            [], {path + '.ps1': source, path + '-safe.ps1': safe},
            [f'{path}.ps1:{len(source.splitlines())}: unsafe recursive cleanup'])

    mixed = {}
    mixed_findings = []
    bad_command = 'Remove-Item -LiteralPath C:\\fixture -Recurse -Force'
    good_command = 'Get-Item -LiteralPath C:\\fixture'

    def mixed_source(shape, order, command):
        if shape == 'string':
            encoded = f"$copy = '-EncodedCommand {safe_encoded}'"
            plain = f"$copy = '-Command \"{command}\"'"
            call = 'Start-Process pwsh -ArgumentList $copy'
        elif shape == 'array':
            encoded = f"$copy = @('-EncodedCommand','{safe_encoded}')"
            plain = f"$copy = @('-Command','{command}')"
            call = 'Start-Process pwsh -ArgumentList $copy'
        else:
            encoded = f"$copy = @{{ArgumentList=@('-EncodedCommand','{safe_encoded}')}}"
            plain = f"$copy = @{{ArgumentList=@('-Command','{command}')}}"
            call = 'Start-Process pwsh @copy'
        assignments = [encoded, plain] if order == 'encoded-first' else [plain, encoded]
        return '\n'.join([*assignments, call])

    for shape in ('string', 'array', 'splat'):
        for order in ('encoded-first', 'plain-first'):
            for state, command in (('unsafe', bad_command), ('safe', good_command)):
                path = f'backend/scripts/Test-Mixed-{shape}-{order}-{state}'
                source = mixed_source(shape, order, command)
                mixed[path + '.ps1'] = source
                if state == 'unsafe':
                    mixed_findings.append(f'{path}.ps1:{len(source.splitlines())}: unsafe recursive')

    encoded_line = f"$copy = '-EncodedCommand {safe_encoded}'"
    for state, command in (('unsafe', bad_command), ('safe', good_command)):
        plain = f"$copy = '-Command \"{command}\"'"
        sources = {
            'if': f'{encoded_line}\nif ($cleanup) {{ {plain} }}\n'
                  'Start-Process pwsh -ArgumentList $copy',
            'cast': f'{encoded_line}\n$other = {plain.split("= ", 1)[1]}\n'
                    '$copy = [string]$other\nStart-Process pwsh -ArgumentList $copy',
        }
        for variant, source in sources.items():
            path = f'backend/scripts/Test-Mixed-string-{variant}-{state}'
            mixed[path + '.ps1'] = source
            if state == 'unsafe':
                mixed_findings.append(f'{path}.ps1:{len(source.splitlines())}: unsafe recursive')
    cases['mixed encoded and plain alternatives'] = ([], mixed, mixed_findings)

    splat_shapes = {
        'direct': (
            "$copy = @{ArgumentList=@('-Command',$payload)}\n"
            'Start-Process pwsh @copy'),
        'cast': (
            "$copy = @{ArgumentList=@('-Command',[string]$payload)}\n"
            'Start-Process pwsh @copy'),
        'array copy': (
            "$plain = @('-Command',$payload)\n$copy = @{ArgumentList=$plain}\n"
            'Start-Process pwsh @copy'),
        'hashtable copy': (
            "$copy = @{ArgumentList=@('-Command',$payload)}\n$h2 = $copy\n"
            'Start-Process pwsh @h2'),
        'reassigned': (
            "$copy = @{ArgumentList=@('-Command',$payload)}\n"
            "$copy = @{ArgumentList=@('-Command','Get-Item -LiteralPath C:\\fixture')}\n"
            'Start-Process pwsh @copy'),
        'FilePath': '$copy = @{FilePath=$payload}\nStart-Process @copy',
    }
    for form, body in splat_shapes.items():
        path = f'backend/scripts/Test-splat-hashtable-{form.replace(" ", "-")}'
        unsafe = f'$payload = {payload}\n{body}'
        safe = f'$payload = {safe_payload}\n{body}'
        cases[f'splat hashtable value / {form}'] = (
            [], {path + '.ps1': unsafe, path + '-safe.ps1': safe},
            [f'{path}.ps1:{len(unsafe.splitlines())}: unsafe recursive'])

    task = "Unregister-ScheduledTask -TaskName 'Fixture'"
    original_walk = f'$copy = {walk}'
    loop = 'foreach ($file in $copy) { ' + task + ' }'
    key = context(task, 'script/block:foreach $copy', [original_walk])
    fixed = dict(entry, file=ps, target="'Fixture'", contexts=[key])
    for form, binding in variants('$other', walk.replace('$root', '$Scratch'), '$unknown', 'object[]').items():
        changed = '\n'.join([original_walk, binding, loop])
        safe = '\n'.join([original_walk, binding.replace('$copy', '$unused'), loop])
        label = f'matrix fixed / {form}'
        cases[label] = ([fixed], {ps: changed}, [f'{ps}:{len(changed.splitlines())}: cleanup removes',
                                                f'{location}: stale'])
        cases[label + ' safe'] = ([fixed], {ps: safe}, [])

    other = lines[6].split('=', 1)[1].replace('$root', '$Scratch')
    for form, binding in variants('$other', other, '$unknown', 'object[]', '$local:files').items():
        added = binding.replace('$other = ', '$other=')
        changed = '\n'.join([*lines[:10], added, *lines[10:]])
        safe = changed.replace('$local:files = ', '$unused = ')
        label = f'matrix proof / {form}'
        cases[label] = (entries, {control: changed},
                        [f'{control}:{11 + len(added.splitlines())}: unsafe recursive', f'{location}: stale'])
        cases[label + ' safe'] = (entries, {control: safe}, [])
    for label, value in (('parameter', '$Scratch'), ('dynamic', '(Get-Input)'), ('cycle', '$files')):
        changed = '\n'.join([*lines[:10], f'$files = {value}', *lines[10:]])
        cases[f'unresolved proof {label}'] = (entries, {control: changed},
                                              [f'{control}:12: unsafe recursive', f'{location}: stale'])
    cases['parse error'] = ([], {ps: 'if ($root) {'}, [f'{ps}:1: parse error'])
    cases['C# parse error'] = ([], {cs: 'class Broken { void Cleanup() {'}, [f'{cs}:1: parse error'] * 2)
    source = f'$files = @({walk})'
    removal = '[IO.File]::Delete($file.FullName)'
    loop = 'foreach ($file in $files) { ' + removal + ' }'
    key = context(removal, 'script/block:foreach $files', [source])
    saved = dict(proof, recursive=removal, contexts=[key])
    cases['walk line movement'] = ([saved], {ps: source + '\n\n' + loop}, [])
    cases['changed walk source'] = ([saved], {ps: source.replace('$root', '$Scratch') + '\n' + loop},
                                    [f'{ps}:2: unsafe recursive', f'{location}: stale'])
    moved = 'function Clear-OtherFixture($work) { ' + allowed + ' }'
    appx = 'backend/scripts/Test-AppxScopes.ps1'
    original = dict(proof, file=appx, contexts=[context(allowed, 'script/finally')])
    cases['moved exception'] = ([original], {appx: moved}, [f'{appx}:1: unsafe recursive', f'{location}: stale'])
    cases['line movement'] = ([original], {appx: 'try {} finally {\n\n' + allowed + '\n}'}, [])
    cases['literal false'] = ([], {cs: 'Directory.Delete(root, recursive: ((false)));'}, [])
    cases['ordinary dynamic call'] = ([], {ps: "$cmd='Get-Item'\n& $cmd $root"}, [])
    for label, call in {
        'commented recursive argument': 'System.IO.Directory.Delete(root, /* recursive */ true);',
        'grouped recursive argument': 'System.IO.Directory.Delete(root, recursive: (true));',
        'variable recursive argument': 'Directory.Delete(root, recursive);',
        'directory info': 'new DirectoryInfo(root).Delete(true);',
        'filesystem info': 'foreach (FileSystemInfo item in folder.EnumerateFileSystemInfos()) item.Delete();',
        'native command variable': 'var cmd = new ProcessStartInfo("cmd", "/c del root"); Process.Start(cmd);',
        'native encoded delete': f'Process.Start("pwsh", "-EncodedCommand {encoded}");',
        'native delete': 'Process.Start("cmd", "/c rd /s root");',
        'native mirror': 'Process.Start("robocopy", "source target /MIR");',
        'verbatim path': 'Directory.Delete($@"{root}\\cache", true);',
        'interpolated path': 'Directory.Delete($"{root}/cache", true);',
        'named recursive argument': 'info.Delete(recursive: true);',
        'multiline recursive call': 'Directory.Delete(\n    root,\n    true);',
    }.items():
        cases[label] = ([], {cs: call}, [f'{cs}:1: unsafe recursive'])
    results = {}
    for label, (entries, files, expected) in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            temporary = Path(folder)
            for relative, source in {location: json.dumps(entries), **files}.items():
                (temporary / relative).parent.mkdir(parents=True, exist_ok=True)
                (temporary / relative).write_text(source, encoding='utf-8')
            failures = check(temporary)
            results[label] = len(failures) == len(expected) and all(any(f.startswith(e) for f in failures) for e in expected)
    scanner = (root / 'tools/validation/Get-FixtureCleanup.ps1').read_text(encoding='utf-8')
    marker = 'function Get-Binding($Node) {'
    mutation = scanner.replace(marker, marker + '\n    $bindings[(Get-VariableKey $Node)]', 1)
    results['binding resolver self-check'] = (
        not any(fixture_cleanup_binding_violations(scanner)) and any(fixture_cleanup_binding_violations(mutation)))
    marker = 'function Get-Removal($Text, $Offset, $Context, $Targets) {'
    reads = ('$elements[$i+1]', '$elements[++$i]', '$items[$next]', '$node.CommandElements[-1]', '$flag.Argument',
             r"if ($line -match '-EncodedCommand\s+(\S+)') { $Matches[1] }")
    results['command tail self-check'] = (
        not any(fixture_cleanup_tail_violations(scanner)) and
        all(any(fixture_cleanup_tail_violations(scanner.replace(marker, marker + '\n    ' + read, 1)))
            for read in reads))
    dropped_tail = "} elseif (!$Flag -and !$items.Count) {"
    failed_read = (r"} elseif (!$Flag -and !$items.Count -and $Text -match "
                   r"'(?:^|\s)--?EncodedCommand\b') {")
    mutation = scanner.replace(dropped_tail, failed_read, 1)
    results['command tail self-check / decode failure returns without tail'] = (
        dropped_tail in scanner and not any(fixture_cleanup_tail_violations(scanner)) and
        any(fixture_cleanup_tail_violations(mutation)))
    branch = "            if ($name -in 'Start-Process','saps','start') {"
    for label, (anchor, feed) in {
        'flags after the launch branch': ('            $nested = @()', '            $flags = @(Get-EncodedFlag $node)'),
        'assigned flags with a resolved list': (
            branch, '                foreach ($assignment in $assigned) { $flags += @(Get-EncodedFlag $assignment.Value) }'),
        'flag reader with a resolved list': (
            branch, '                foreach ($flag in $flags) { $tails += @(Get-CommandTail -Flag $flag -Encoded) }'),
        'statement text with a resolved list': (
            branch, '                $tails += @(Get-CommandTail -Text $statement.Extent.Text -Encoded)'),
        'flag reader while resolving arguments': (
            'function Get-ProcessArgument($Elements) {', '    $null = Get-CommandTail -Flag $Elements[1] -Encoded'),
    }.items():
        results[f'command tail self-check / {label}'] = (
            anchor in scanner and not any(fixture_cleanup_tail_violations(scanner)) and
            any(fixture_cleanup_tail_violations(scanner.replace(anchor, anchor + '\n' + feed, 1))))
    mutations = {
        'addition read outside allowance': '$part.Parent.Right',
        'Get-Variable bindings': (
            'foreach ($group in (Get-Variable bindings -ValueOnly).Values) {\n'
            '    foreach ($part in $group.Node.Left) { $part.Parent.Right }\n'
            '}'),
        'Get-Variable -Name bindings': (
            '$index = Get-Variable -Name bindings -ValueOnly\n'
            '$index[(Get-VariableKey $Node)]'),
    }
    for label, snippet in mutations.items():
        mutation = scanner.replace(marker, marker + '\n' + snippet, 1)
        results[f'binding table read self-check / {label}'] = (
            not any(fixture_cleanup_binding_violations(scanner)) and
            any(fixture_cleanup_binding_violations(mutation)))
    return results


def validate(root: Path, contracts_only: bool = False):
    failures = []
    failures.extend(code_loading_failures(root))
    for label, rejected in code_loading_negative_controls(root).items():
        if not rejected:
            failures.append(f'Negative control failed: a {label} passed the clearing check')
    failures.extend(runpy.run_path(str(Path(__file__).with_name('check_windows_tweaks.py')))['check'](root))
    failures.extend(runpy.run_path(str(Path(__file__).with_name('check_windows_inventory.py')))['check'](root))
    failures.extend(runpy.run_path(str(Path(__file__).with_name('check_baseline_shards.py')))['check'](root))
    failures.extend(runpy.run_path(str(Path(__file__).with_name('check_finish_step.py')))['check'](root))
    if not contracts_only:
        tweak_reads = runpy.run_path(str(Path(__file__).with_name('check_tweak_reads.py')))
        failures.extend(tweak_reads['check'](root))
        for label, passed in tweak_reads['negative_controls'](root).items():
            if not passed:
                failures.append(f'Negative control failed: {label} was not stopped at the read walk timeout')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_launch_presets.py')))['check'](root))
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_tool_words.py')))['check'](root))
        memory_words = runpy.run_path(str(Path(__file__).with_name('check_memory_words.py')))
        failures.extend(memory_words['check'](root))
        for label, caught in memory_words['negative_controls'](root).items():
            if not caught:
                failures.append(f'Negative control failed: {label} passed the Memory plain words check')
        failures.extend(runpy.run_path(str(Path(__file__).with_name("check_branding.py")))["check"](root))
        for label, passed in branding_negative_controls().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the branding check result')
        failures.extend(path_lint_failures(root))
        for label, passed in path_lint_negative_controls().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the path lint result')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_public_surface.py')))['check'](root))
        for label, passed in public_surface_negative_controls().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the public surface check result')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_product_name.py')))['check'](root))
        for label, passed in product_name_negative_controls().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the product name check result')
        agent_files = runpy.run_path(str(Path(__file__).with_name('check_agent_files.py')))
        failures.extend(agent_files['check'](root))
        for label, passed in agent_files['negative_controls']().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the agent file check result')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_fixture_cleanup.py')))['check'](root))
        for label, passed in fixture_cleanup_negative_controls().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the fixture cleanup check result')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_workflow_runners.py')))['check'](root))
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_receipt_compat.py')))['check'](root))
        fixture_switches = runpy.run_path(str(Path(__file__).with_name('check_fixture_switches.py')))
        failures.extend(fixture_switches['check'](root))
        for label, passed in fixture_switches['negative_controls']().items():
            if not passed:
                failures.append(f'Negative control failed: {label} did not match the fixture switch check result')
        failures.extend(runpy.run_path(str(Path(__file__).with_name('check_state_compat.py')))['check'](root))
    documents = {}
    for folder in ('backend/contracts', 'backend/samples', 'backend/profiles', 'backend/uninstall', 'backend/catalogs', 'backend/capabilities', 'modules'):
        for path in sorted((root / folder).rglob('*.json')):
            try:
                documents[path.relative_to(root).as_posix()] = read_json(path)
            except (ValueError, OSError) as error:
                failures.append(f'{path.relative_to(root)}: {error}')
    schema = documents['backend/contracts/roo-industries-backend-contracts.schema.json']
    Draft202012Validator.check_schema(schema)
    mapping = documents['backend/contracts/validation-map.json']
    cases = 0

    def check(data, definition, label):
        nonlocal cases
        validator = Draft202012Validator(schema if definition == '$root' else {
            '$schema': schema['$schema'], '$defs': schema['$defs'], '$ref': f'#/$defs/{definition}'
        })
        for error in validator.iter_errors(data):
            location = '/'.join(str(part) for part in error.absolute_path)
            failures.append(f'{label}/{location}: {error.message}')
        cases += 1

    check(documents['backend/contracts/contract-catalog.json'], '$root', 'contract-catalog')
    for descriptor in documents['backend/contracts/contract-catalog.json']['contracts']:
        if descriptor['definitionRef'].split('/')[-1] not in schema['$defs']:
            failures.append(f'Unresolved contract reference: {descriptor["definitionRef"]}')
    for name, rule in mapping['schemas'].items():
        if name not in documents:
            failures.append(f'Mapped contract missing: {name}')
            continue
        data = documents[name]
        if isinstance(rule, str):
            check(data, rule, name)
        else:
            values = data[rule['itemsProperty']]
            for index, value in enumerate(values):
                check(value, rule['definition'], f'{name}[{index}]')
    for name in documents:
        if name.startswith('backend/samples/') and name not in mapping['schemas'] and name not in mapping['domainTests']:
            failures.append(f'Sample has no declared validator: {name}')
    for name, script in mapping['domainTests'].items():
        if name not in documents or not (root / script).is_file():
            failures.append(f'Domain validation mapping is incomplete: {name} -> {script}')
    for name, data in documents.items():
        if name.endswith('.routes.json'):
            check(data, 'capabilityRouteManifest', name)
    # A parseable object with the wrong apps type must fail the actual inventory contract.
    invalid = dict(documents['backend/samples/installed-app-inventory.sample.json'], apps='not an array')
    validator = Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/uninstallAppInventory'})
    if not any(list(error.absolute_path) == ['apps'] and error.validator == 'type' for error in validator.iter_errors(invalid)):
        failures.append('Negative control failed: an invalid inventory apps field passed validation')
    inventory_name = 'backend/catalogs/upstream-settings-inventory.json'
    trace_pattern = r'Cod[e]x|Cl[a]ude|Chat[G]PT|generated b[y]|AI assist[a]nt'
    if inventory_name in documents:
        catalog_text = json.dumps(documents[inventory_name])
        if re.search(trace_pattern, public_hygiene_text(inventory_name, catalog_text), re.I):
            failures.append('Research inventory contains an authored public tool trace')
        altered = json.loads(catalog_text)
        altered['applications'][0]['nextAction'] = 'generated ' + 'by a validation probe'
        if not re.search(trace_pattern, public_hygiene_text(inventory_name, json.dumps(altered)), re.I):
            failures.append('Negative control failed: factual metadata exception hid an authored trace')
    xml_count = 0
    if not contracts_only:
        frontend = root / 'docs/internal/frontend'
        for extension in ('*.xaml', '*.csproj', '*.manifest'):
            for path in frontend.rglob(extension):
                if {'bin', 'obj'}.intersection(path.parts):
                    continue
                try:
                    ET.parse(path)
                    xml_count += 1
                except ET.ParseError as error:
                    failures.append(f'{path.relative_to(root)}: {error}')
        for folder in ('backend', 'modules', 'tools', 'docs'):
            for path in (root / folder).rglob('*'):
                if not path.is_file() or path.suffix not in ('.ps1', '.cs', '.json', '.md', '.py', '.xaml'):
                    continue
                relative = path.relative_to(root).as_posix()
                if any(part in ('bin', 'obj', 'state', '__pycache__') for part in path.parts) or relative.startswith('docs/internal/gitignored/'):
                    continue
                source = path.read_text(encoding='utf-8-sig')
                if re.search(r'^(<{7}|={7}|>{7})(?: |$)', source, re.M):
                    failures.append(f'{relative}: unresolved merge marker')
                hygiene_source = public_hygiene_text(relative, source)
                if not relative.startswith('docs/internal/') and re.search(trace_pattern, hygiene_source, re.I):
                    failures.append(f'{relative}: public tool trace requires review')
        if any((root / 'backend/state').rglob('*')):
            failures.append('backend/state is not empty')
    result = {'jsonFiles': len(documents), 'schemaCases': cases, 'domainTestSamples': len(mapping['domainTests']), 'xmlFiles': xml_count, 'negativeControl': True, 'failures': failures}
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--contracts-only', action='store_true')
    parser.add_argument('--root', type=Path, default=ROOT)
    args = parser.parse_args()
    result = validate(args.root.resolve(), args.contracts_only)
    print(json.dumps(result, indent=2))
    sys.exit(bool(result['failures']))
