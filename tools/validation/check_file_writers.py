"""Every file the product writes is listed as a report or not, found from the code: a write the list does not name fails, through any number of wrapper functions."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

INVENTORY = 'tools/validation/file-writers.json'
SCOPE = re.compile(r'^(?:[^/]+\.ps1|(?:backend|docs/internal/frontend|tools/scripts|tools/release)/.+\.(?:cs|ps1|iss))$')
EXCLUDED = re.compile(r'(?:^|/)(?:bin|obj|GovernorScenarios)/|(?:^|/)Test-[^/]*\.ps1$|\.Test\.iss$')
MASK = {
    'ps': re.compile(r"<#[\s\S]*?#>|#[^\n]*|@'\r?\n[\s\S]*?\n'@|@\"\r?\n[\s\S]*?\n\"@|'(?:[^']|'')*'|\"(?:[^\"`]|`[\s\S]|\"\")*\""),
    'cs': re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|(?:@\$?|\$@)"(?:[^"]|"")*"|"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)+\''),
    'iss': re.compile(r"//[^\n]*|\{[^}]*\}|\(\*[\s\S]*?\*\)|'(?:[^']|'')*'"),
}
HERE_STRING = re.compile(r"@(['\"])\r?\n([\s\S]*?)\r?\n\1@")
WRITE_MODE = re.compile(r'''(?:FileMode(?:\.|\]::)|['"])(?:Create|CreateNew|OpenOrCreate|Append|Truncate)\b|(?:FileAccess(?:\.|\]::)|['"])(?:Read)?Write\b|(?<![.\w:'"])\w*Write\w*''', re.I)
ZIP_MODE = re.compile(r'''(?:ZipArchiveMode(?:\.|\]::)|['"])(?:Create|Update)\b''', re.I)
CMDLETS = {
    'Set-Content': (('LiteralPath', 'Path'), 0), 'Add-Content': (('LiteralPath', 'Path'), 0), 'Out-File': (('LiteralPath', 'FilePath'), 0),
    'Export-Csv': (('LiteralPath', 'Path'), 0), 'Export-Clixml': (('LiteralPath', 'Path'), 0), 'Start-Transcript': (('LiteralPath', 'Path'), 0),
    'Compress-Archive': (('DestinationPath',), 1), 'Expand-Archive': (('DestinationPath',), 1), 'Copy-Item': (('Destination',), 1),
    'Move-Item': (('Destination',), 1), 'Rename-Item': (('NewName',), 1), 'New-Item': (('Path', 'LiteralPath'), 0), 'Tee-Object': (('FilePath', 'LiteralPath'), None),
    'Invoke-WebRequest': (('OutFile',), None), 'Invoke-RestMethod': (('OutFile',), None), 'Start-BitsTransfer': (('Destination',), 1),
    'Start-Process': (('RedirectStandardOutput', 'RedirectStandardError'), None),
}
SWITCHES = {'force', 'recurse', 'append', 'noclobber', 'nonewline', 'passthru', 'whatif', 'confirm', 'container', 'asbytestream', 'raw', 'update', 'wait', 'nonewwindow'}
CALLS = {
    'ps': [(re.compile(r'\[(?:System\.)?IO\.File\]::(WriteAll\w*|AppendAll\w*|Create\w*|AppendText|Copy|Move|Replace|OpenWrite|Open)\s*\(', re.I), '[IO.File]::{}', {'copy': 1, 'move': 1, 'replace': 1}, {'open': WRITE_MODE}),
           (re.compile(r'\[(?:System\.)?IO\.(FileStream|StreamWriter)\]::new\s*\(', re.I), '[IO.{}]::new', {}, {'filestream': WRITE_MODE}),
           (re.compile(r'\[(?:System\.)?IO\.Compression\.ZipFile(?:Extensions)?\]::(CreateFromDirectory|ExtractToDirectory|ExtractToFile|Open)\s*\(', re.I), '[ZipFile]::{}', {'createfromdirectory': 1, 'extracttodirectory': 1, 'extracttofile': 1}, {'open': ZIP_MODE}),
           (re.compile(r'\.(ExtractToFile|ExtractToDirectory)\s*\(', re.I), '.{}', {}, {})],
    'cs': [(re.compile(r'(?<![\w.])(?:System\.IO\.|IO\.)?File\.(WriteAll\w*|AppendAll\w*|Create\w*|AppendText|Copy|Move|Replace|OpenWrite|OpenHandle|Open)\s*\('), 'File.{}', {'Copy': 1, 'Move': 1, 'Replace': 1}, {'Open': WRITE_MODE, 'OpenHandle': WRITE_MODE}),
           (re.compile(r'\bnew\s+(?:System\.IO\.)?(FileStream|StreamWriter|ZipArchive)\s*\('), 'new {}', {}, {'FileStream': WRITE_MODE, 'ZipArchive': ZIP_MODE}),
           (re.compile(r'(?<![\w.])(CreateFile\w*)\s*\('), '{}', {}, {'*': WRITE_MODE}),
           (re.compile(r'\bZipFile\.(CreateFromDirectory|ExtractToDirectory|Open)\s*\('), 'ZipFile.{}', {'CreateFromDirectory': 1, 'ExtractToDirectory': 1}, {'Open': ZIP_MODE}),
           (re.compile(r'\.(ExtractToFile|ExtractToDirectory)\s*\('), '.{}', {}, {})],
    'iss': [(re.compile(r'(?<!\w)(SaveStringToFile|SaveStringsToFile|SaveStringsToUTF8File|FileCopy|RenameFile)\s*\(', re.I), '{}', {'filecopy': 1, 'renamefile': 1}, {})],
}
CS_KEYWORDS = {'if', 'for', 'foreach', 'while', 'switch', 'catch', 'using', 'lock', 'fixed', 'return', 'new', 'when', 'nameof', 'typeof', 'sizeof', 'default', 'base', 'this', 'await', 'throw', 'else', 'in', 'is', 'as', 'checked', 'unchecked', 'stackalloc'}


def mask(text, lang):
    return MASK[lang].sub(lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text)


def close(masked, i):
    depth = 0
    for j in range(i, len(masked)):
        if masked[j] in '([{':
            depth += 1
        elif masked[j] in ')]}':
            depth -= 1
            if depth == 0:
                return j
    return len(masked)


def statement_end(masked, i, stops):
    depth, j = 0, i
    while j < len(masked):
        c = masked[j]
        if c == '`':
            j += 2
            continue
        if c in '([{':
            depth += 1
        elif c in ')]}':
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and c in stops:
            break
        j += 1
    return j


def split(masked, start, end, separators):
    spans, depth, begin = [], 0, start
    for j in range(start, end + 1):
        c = masked[j] if j < end else separators[0]
        if c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
        elif depth == 0 and c in separators:
            if masked[begin:j].strip():
                spans.append((begin + len(masked[begin:j]) - len(masked[begin:j].lstrip()), j))
            begin = j + 1
    return spans


def tokens(masked, start, end):
    return split(masked.replace('`\n', '  ').replace('`\r', '  '), start, end, ' \t\r\n')


class Unit:
    def __init__(self, path, lang, text, masked):
        self.path, self.lang, self.text, self.masked, self.defs = path, lang, text, masked, []
        self.word = (lambda s: s.lower()) if lang != 'cs' else (lambda s: s)

    def variables(self, span):
        expr = self.masked[span[0]:span[1]]
        found = re.findall(r'\$(?:\w+:)?(\w+)', expr) if self.lang == 'ps' else re.findall(r'(?<![.\w])([A-Za-z_]\w*)', expr)
        return {self.word(v) for v in found}

    def enclosing(self, position):
        inside = [d for d in self.defs if d.start <= position < d.end]
        return max(inside, key=lambda d: d.start) if inside else None


class Def:
    def __init__(self, unit, name, owner, params, at, start, end):
        self.unit, self.name, self.owner, self.at, self.start, self.end = unit, name, owner, at, start, end
        self.params = [unit.word(p) for p, _ in params]
        self.switches = {unit.word(p) for p, switch in params if switch}
        assigns, masked = [], unit.masked
        pattern = {'ps': r'(?<![\w$.])\$(?:\w+:)?(\w+)\s*=(?!=)|\bforeach\s*\(\s*\$(\w+)\s+in\b', 'cs': r'(?<![\w.])([A-Za-z_]\w*)\s*=(?![=>])|\bforeach\s*\([^()]*?\b(\w+)\s+in\b', 'iss': r'\b(\w+)\s*:='}[unit.lang]
        for m in re.finditer(pattern, masked[start:end], re.I if unit.lang != 'cs' else 0):
            at = start + m.end()
            assigns.append((unit.word(m.group(1) or m.group(2)), unit.variables((at, statement_end(masked, at, ';\n|' if unit.lang == 'ps' else ';')))))
        self.reach = []
        for param in self.params:
            reach, grown = {param}, True
            while grown:
                grown = False
                for name, uses in assigns:
                    if name not in reach and uses & reach:
                        reach.add(name)
                        grown = True
            self.reach.append(reach)

    def destination(self, target_span):
        uses = self.unit.variables(target_span) if target_span else set()
        return next((i for i, reach in enumerate(self.reach) if uses & reach), None)


def parameters(unit, start, end):
    found = []
    separator = ';' if unit.lang == 'iss' else ','
    for a, b in split(unit.masked, start, end, separator):
        item = unit.masked[a:b]
        if unit.lang == 'ps':
            names = re.findall(r'\$(\w+)', item.split('=')[0] if not re.search(r'\[[^\]]*=', item) else re.sub(r'\[[^\]]*\]', ' ', item).split('=')[0])
            found += [(names[-1], bool(re.search(r'\[switch\]', item, re.I)))] if names else []
        elif unit.lang == 'cs':
            names = re.findall(r'([A-Za-z_]\w*)\s*$', re.sub(r'\[[^\]]*\]', ' ', item).split('=')[0])
            found += [(names[0], False)] if names else []
        else:
            found += [(n.strip(), False) for n in re.sub(r'^\s*(?:const|var|out)\s', '', item.split(':')[0], flags=re.I).split(',') if n.strip()]
    return found


def definitions(unit):
    masked = unit.masked
    if unit.lang == 'ps':
        for m in re.finditer(r'(?<![\w-])(?:function|filter)\s+([\w-]+)\s*(\()?', masked, re.I):
            header_end = close(masked, m.end() - 1) if m.group(2) else m.end()
            brace = masked.find('{', header_end)
            if brace < 0:
                continue
            end = close(masked, brace)
            params = parameters(unit, m.end(), header_end) if m.group(2) else []
            block = re.match(r'\s*(?:\[[^\]]*\]\s*)*param\s*\(', masked[brace + 1:end], re.I)
            if block:
                opener = brace + block.end()
                params = parameters(unit, opener + 1, close(masked, opener))
            unit.defs.append(Def(unit, m.group(1), '', params, m.start(1), brace, end))
    elif unit.lang == 'cs':
        classes = [(m.start(), m.group(1)) for m in re.finditer(r'\b(?:class|struct|record|interface)\s+(\w+)', masked)]
        for m in re.finditer(r'(?<![\w.])([A-Za-z_]\w*)\s*(?:<[^<>()]*(?:<[^<>()]*>[^<>()]*)*>)?\s*\(', masked):
            if m.group(1) in CS_KEYWORDS or re.search(r'\bnew\s+$', masked[max(0, m.start() - 12):m.start()]):
                continue
            header_end = close(masked, m.end() - 1)
            body = re.match(r'\s*(?::\s*(?:base|this)\s*\([^()]*\))?\s*(?:where\b[^{;=]*)?(\{|=>)', masked[header_end + 1:])
            if not body:
                continue
            opener = header_end + 1 + body.start(1)
            end = close(masked, opener) if body.group(1) == '{' else statement_end(masked, opener, ';')
            owner = [name for start, name in classes if start < m.start()]
            unit.defs.append(Def(unit, m.group(1), owner[-1] if owner else '', parameters(unit, m.end(), header_end), m.start(1), opener, end))
    else:
        headers = list(re.finditer(r'(?<!\w)(?:procedure|function)\s+(\w+)\s*(\()?', masked, re.I))
        for k, m in enumerate(headers):
            header_end = close(masked, m.end() - 1) if m.group(2) else m.end()
            end = headers[k + 1].start() if k + 1 < len(headers) else len(masked)
            unit.defs.append(Def(unit, m.group(1), '', parameters(unit, m.end(), header_end) if m.group(2) else [], m.start(1), header_end, end))


def bind(unit, start, names, positional, switches):
    if unit.lang != 'ps':
        end = close(unit.masked, start)
        spans = split(unit.masked, start + 1, end, ',')
        named = [s for s in spans if re.match(r'\s*\w+\s*:(?!:)', unit.masked[s[0]:s[1]])]
        for s in named:
            label = re.match(r'\s*(\w+)\s*:', unit.masked[s[0]:s[1]])
            if unit.word(label.group(1)) in names:
                return (s[0] + label.end(), s[1])
        return spans[positional] if positional is not None and positional < len(spans) else None
    parts = tokens(unit.masked, start, statement_end(unit.masked, start, ';\n|'))
    loose, k = [], 0
    while k < len(parts):
        word = unit.masked[parts[k][0]:parts[k][1]]
        flag = re.fullmatch(r'-(\w+)(:)?.*', word, re.S)
        if flag and not re.fullmatch(r'-\d.*', word):
            given = flag.group(1).lower()
            value = (parts[k][0] + word.index(':') + 1, parts[k][1]) if flag.group(2) else None
            if value is None and given not in switches and k + 1 < len(parts):
                k += 1
                value = parts[k]
            if value and any(n.lower().startswith(given) for n in names):
                return value
        else:
            loose.append(parts[k])
        k += 1
    return loose[positional] if positional is not None and positional < len(loose) else None


def primitives(unit):
    found, masked = [], unit.masked
    for pattern, label, dest, modes in CALLS[unit.lang]:
        for m in pattern.finditer(masked):
            api = m.group(1)
            key = api if unit.lang == 'cs' else api.lower()
            opener = m.end() - 1
            mode = modes.get(key) or modes.get('*')
            if mode and not mode.search(unit.text[opener:close(masked, opener)]):
                continue
            found.append((m.start(), label.format(api), bind(unit, opener, (), dest.get(key, 0), set())))
    if unit.lang == 'ps':
        for name, (names, positional) in CMDLETS.items():
            for m in re.finditer(r'(?<![\w$.-])' + name + r'(?![\w-])', masked, re.I):
                if name == 'New-Item' and re.search(r'-(?:ItemType|Type)\s+\W*(?:Directory|Junction|SymbolicLink|HardLink)', masked[m.end():statement_end(masked, m.end(), ';\n|')] + unit.text[m.end():statement_end(masked, m.end(), ';\n|')], re.I):
                    continue
                span = bind(unit, m.end(), names, positional, SWITCHES)
                if span or positional is not None:
                    found.append((m.start(), name, span))
        for m in re.finditer(r'(?<![>=<])(?:[1-6*](?=>))?>>?(?![>&=])', masked):
            span = (tokens(masked, m.end(), statement_end(masked, m.end(), ';\n|')) or [None])[0]
            if span and not re.fullmatch(r'\$null', unit.text[span[0]:span[1]], re.I):
                found.append((m.start(), 'redirect ' + m.group(0).strip(), span))
        for here in HERE_STRING.finditer(unit.text):
            inner = Unit(unit.path, 'cs', here.group(2), mask(here.group(2), 'cs'))
            found += [(here.start(2) + at, label, span and (here.start(2) + span[0], here.start(2) + span[1])) for at, label, span in primitives(inner)]
    return found


def collect(root):
    if (root / '.git').exists():
        paths = subprocess.check_output(['git', 'ls-files', '-z'], cwd=root).decode().split('\0')
    else:
        paths = [p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()]
    units = []
    for relative in sorted(paths):
        if relative and SCOPE.match(relative) and not EXCLUDED.search(relative) and (root / relative).is_file():
            text = (root / relative).read_text(encoding='utf-8-sig', errors='replace')
            lang = {'ps1': 'ps'}.get(relative.rsplit('.', 1)[1], relative.rsplit('.', 1)[1])
            unit = Unit(relative, lang, text, mask(text, lang))
            definitions(unit)
            units.append(unit)
    return units


def call_sites(units, d):
    name, sites = re.escape(d.name), []
    for unit in units:
        if unit.lang != d.unit.lang:
            continue
        if unit.lang == 'ps':
            if unit is not d.unit and any(o.name.lower() == d.name.lower() for o in unit.defs):
                continue
            pattern = r'(?<![\w$.-])' + name + r'(?![\w-])'
        elif unit.lang == 'iss':
            pattern = r'(?<!\w)' + name + r'\s*\('
        elif d.name == d.owner:
            pattern = r'\bnew\s+(?:\w+\.)*' + name + r'\s*\('
        elif unit is d.unit:
            pattern = r'(?<![\w.])(?:' + re.escape(d.owner) + r'\.)?' + name + r'\s*(?:<[^<>()]*>)?\s*\('
        else:
            pattern = r'(?<![\w.])' + re.escape(d.owner) + r'\.' + name + r'\s*(?:<[^<>()]*>)?\s*\('
        for m in re.finditer(pattern, unit.masked, re.I if unit.lang != 'cs' else 0):
            if not any(o.at == m.end() - len(m.group(0).lstrip()) or o.at == m.start() for o in unit.defs):
                sites.append((unit, m.start(), m.end() - 1 if unit.lang != 'ps' else m.end()))
    return sites


def sinks(units):
    direct = [(unit, at, label, span) for unit in units for at, label, span in primitives(unit)]
    found, writers, sites = direct, {}, {}
    while True:
        for unit, at, label, span in found:
            d = unit.enclosing(at)
            index = d and d.destination(span)
            if index is not None and d is not None:
                writers.setdefault(d, set()).add(index)
        calls = []
        for d, indexes in writers.items():
            if d not in sites:
                sites[d] = call_sites(units, d)
            for unit, at, opener in sites[d]:
                for index in sorted(indexes):
                    calls.append((unit, at, d.name, bind(unit, opener, (d.params[index],), index, d.switches)))
        if len(direct) + len(calls) == len(found):
            break
        found = direct + calls
    listed = []
    for unit, at, label, span in found:
        d = unit.enclosing(at)
        if d is not None and d.destination(span) is not None and sites.get(d):
            continue
        listed.append({'file': unit.path, 'line': unit.text.count('\n', 0, at) + 1, 'function': d.name if d else '', 'sink': label,
                       'target': ' '.join(unit.text[span[0]:span[1]].split()) if span else ''})
    return listed


def check(root):
    failures, entries = [], []
    manifest = root / INVENTORY
    if manifest.exists():
        entries = json.loads(manifest.read_text(encoding='utf-8-sig'))
    for e in entries:
        need = {'report': 'route', 'not-report': 'reason'}.get(e.get('kind'))
        if not need or not str(e.get(need, '')).strip():
            failures.append(f'{INVENTORY}: {e.get("file")} {e.get("function")} {e.get("sink")} needs kind report with its route or not-report with its reason')
    key = lambda s: (s['file'], s['function'], s['sink'], s['target'])
    listed, used = {key(e) for e in entries}, set()
    for s in sinks(collect(root)):
        used.add(key(s))
        if key(s) not in listed:
            failures.append(f'{s["file"]}:{s["line"]}: {s["function"] or "(top level)"} writes a file through {s["sink"]} to {s["target"] or "?"}; list it in {INVENTORY} as report or not-report')
    failures += sorted({f'{INVENTORY}: stale entry {k[0]} {k[1]} {k[2]} {k[3]}' for k in listed - used})
    return sorted(set(failures), key=failures.index)


def negative_controls():
    script = 'backend/scripts/Get-Example.ps1'
    direct = "param([string]$OutputPath)\nSet-Content -LiteralPath $OutputPath -Value 'x'\n"
    wrapped = "function Save-Example([string]$Path) { $full = [IO.Path]::GetFullPath($Path); Set-Content -LiteralPath $full -Value 'x' }\nSave-Example -Path $OutputPath\n"
    entry = {'file': script, 'function': '', 'sink': 'Set-Content', 'target': '$OutputPath', 'kind': 'report', 'route': 'example'}
    cases = {
        'unlisted direct write': (direct, [], f'{script}:2:'),
        'unlisted write behind a wrapper': (wrapped, [], f'{script}:2: (top level) writes a file through Save-Example'),
        'listed write': (direct, [entry], None),
        'stale entry': ("Get-Item .\n", [entry], f'{INVENTORY}: stale'),
        'entry without a route': (direct, [dict(entry, route=' ')], f'{INVENTORY}: {script}'),
    }
    results = {}
    for label, (source, inventory, expected) in cases.items():
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / script).parent.mkdir(parents=True)
            (root / script).write_text(source, encoding='utf-8')
            (root / INVENTORY).parent.mkdir(parents=True)
            (root / INVENTORY).write_text(json.dumps(inventory), encoding='utf-8')
            failures = check(root)
            results[label] = not failures if expected is None else len(failures) == 1 and failures[0].startswith(expected)
    return results


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    problems = check(parser.parse_args().root)
    for problem in problems:
        print(problem)
    if not problems:
        print('File writer check passed')
    raise SystemExit(bool(problems))
