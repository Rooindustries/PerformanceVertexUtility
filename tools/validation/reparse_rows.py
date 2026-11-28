import fnmatch
import json
import posixpath
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
TABLE = json.loads((HERE / 'reparse-walk-calls.json').read_text(encoding='utf-8'))
APPROVED, PROGRAMS = TABLE['approved'], TABLE['programs']
SCOPE = ('tools/validation/', 'tools/scripts/', 'backend/scripts/', '.github/', 'LeanClientOptimizer.ps1')
PRODUCT = ('backend/native/', 'docs/internal/frontend/')
HOLE, PATH, SELF, BLOCK, ROOT = '\0', '\1', '\2', '\3', '\4'
MARKERS = (HOLE, PATH, SELF, BLOCK, ROOT)
UNREADABLE_FILE = ('Python cannot read this file', 'PowerShell cannot read this:', 'bash cannot read this', 'MSBuild cannot read this project', 'MSBuild cannot give the compiler arguments',
                   'YAML cannot read this workflow', 'the compiler cannot read this', 'cmd reads this file in the console code page', 'cmd drops a carriage return', 'the check has no reader for the')


def fact(file, line, text, kind, name, args=None, **extra):
    return {'file': file, 'line': line, 'text': text, 'kind': kind, 'name': name, 'args': args, **extra}


def tagged(facts, language):
    return [dict(f, language=f.get('language', language)) for f in facts]


def lines_of(text):
    return re.split(r'\r\n|\r|\n', text)


def literal(pieces):
    return ''.join(pieces) if isinstance(pieces, list) and pieces and all(p not in MARKERS for p in pieces) else pieces if isinstance(pieces, str) and not any(m in pieces for m in MARKERS) else None


def split_command_line(pieces):
    tokens, current, quoted = [], None, False
    for piece in pieces:
        if piece in MARKERS:
            current = (current or []) + [piece]
            continue
        for letter in piece:
            if letter == '"':
                quoted = not quoted
                current = current or []
            elif letter.isspace() and not quoted:
                if current is not None:
                    tokens.append(current)
                current = None
            else:
                current = current or []
                if current and current[-1] not in MARKERS:
                    current[-1] += letter
                else:
                    current.append(letter)
    if current is not None:
        tokens.append(current)
    return tokens


def holds(condition, args):
    if args is None or any('splat' in a for a in args):
        return False
    found = [a for a in args if a.get('i') == condition['arg'] or a.get('name') == condition['arg']]
    if not found:
        return condition.get('absent', False)
    if 'callable' in condition:
        return bool(found[0].get('callable'))
    if condition.get('absent') and not condition.get('in') and 'value' not in condition:
        return False
    if 'listed in' in condition:
        return isinstance(found[0].get('value'), str) and found[0]['value'] in TABLE[condition['listed in']]
    if 'under' in condition:
        return isinstance(found[0].get('value'), str) and under(found[0]['value'], TABLE[condition['under']])
    if 'one folder' in condition:
        value = found[0].get('value')
        return isinstance(value, str) and '**' not in value and not any(re.search(r'[*?[]', part) for part in re.split(r'[\\/]', value)[:-1])
    if 'type' in condition and found[0].get('type') not in (None, condition['type']):
        return bool(found[0].get('created'))
    return 'value' in found[0] and found[0]['value'] in condition['in']


def under(value, prefixes):
    folded = value.replace('/', '\\').lower().rstrip('\\')
    return '\\..' not in folded + '\\' and any(folded == p.lower() or folded.startswith(p.lower() + '\\') for p in prefixes)


def file_path(value):
    if value is None or any(m in value for m in (HOLE, PATH, SELF, BLOCK)) or ROOT in value[1:]:
        return False
    text = value[1:] if value.startswith(ROOT) else value
    return '::' not in text and not re.match(r'\s*[^\\/:]{2,}:', text)


def registry_key(value):
    if value is None or any(m in value for m in MARKERS):
        return None
    found = re.fullmatch(r'(?i)(HKCU|HKLM):\\(.*)|Registry::(HKEY_CURRENT_USER|HKEY_LOCAL_MACHINE)\\(.*)', value.strip())
    if not found:
        return None
    hive = {'hkcu': 'HKEY_CURRENT_USER', 'hklm': 'HKEY_LOCAL_MACHINE'}.get((found.group(1) or '').lower(), found.group(3))
    return hive.upper() + '\\' + (found.group(2) if found.group(1) else found.group(4))


def fits(kind, value):
    if kind == 'any':
        return True
    if kind == 'file path':
        return file_path(value)
    if kind == 'plain file path':
        return file_path(value) and not re.search(r'[*?[`]', value)
    if kind == 'read path':
        return file_path(value) and not re.search(r'[*?[`]', value) or registry_key(value) is not None
    if kind == 'owned item':
        return fits('plain file path', value) or fits('owned key', value)
    if kind == 'owned key':
        return registry_key(value) is not None and under(registry_key(value), TABLE['registry keys'])
    if value is None or any(m in value for m in MARKERS):
        return False
    if kind == 'literal':
        return True
    if kind == 'plain':
        return not re.search(r'[*?[`]', value)
    if kind == 'environment':
        return value in TABLE['environment']
    if kind == 'cmd assignment':
        return '=' in value and value.partition('=')[0].lower() in (n.lower() for n in TABLE['environment'])
    if kind == 'shell name':
        return bool(re.fullmatch(r'[a-z_][a-z0-9_]*', value)) or value in TABLE['environment']
    return value.lower() in (v.lower() for v in kind)


def program_tokens(row, tokens):
    sensitive = row.get('case') == 'sensitive'
    options = {k if sensitive else k.lower(): v for k, v in row.get('options', {}).items()}
    operands, at, ended = row.get('operands'), 0, False
    if any(t is None or t[:1] in row.get('switch', '-') for t in tokens[:row.get('literal', 0)]):
        return False
    while at < len(tokens):
        token = tokens[at]
        if token == '--' and row.get('end') == '--' and not ended:
            ended = True
        elif ended:
            if not (operands and fits(operands, token)):
                return False
        elif token is None:
            return False
        elif token[:1] in row.get('switch', '-') and token not in ('-', '--'):
            key, _, attached = (token if sensitive else token.lower()).partition('=')
            if '=' not in token or key not in options:
                key, attached = token if sensitive else token.lower(), None
            if key not in options and len(key) > 2 and options.get(key[:2]) not in (None, 'flag') and not isinstance(options.get(key[:2]), int):
                key, attached = key[:2], token[2:]
            spec = options.get(key)
            if spec is None or attached is not None and (spec == 'flag' or isinstance(spec, int)):
                return False
            if isinstance(spec, int):
                at += spec
            elif spec != 'flag':
                value = attached if attached is not None else tokens[at + 1] if at + 1 < len(tokens) else None
                at += attached is None
                if not fits(spec, value):
                    return False
        elif not (operands and fits(operands, token)):
            return False
        else:
            ended = row.get('end') == 'operand'
        at += 1
    return at == len(tokens)


def program_row(path, tokens):
    if path is None or not re.fullmatch(r'[A-Za-z]:[\\/].*|/.*', path):
        return None
    base = re.sub(r'\.(exe|com)$', '', re.split(r'[\\/]', path.lower())[-1])
    row = PROGRAMS.get(base)
    if row is None or tokens is None:
        return None
    if 'subcommands' in row:
        first = tokens[0] if tokens else None
        sub = row['subcommands'].get(first if row.get('case') == 'sensitive' or first is None else first.lower())
        return f'{base} {first.lower()}' if sub is not None and program_tokens({'case': row.get('case'), **sub}, tokens[1:]) else None
    return base if program_tokens(row, tokens) else None


VARIABLES = ('outvariable', 'errorvariable', 'warningvariable', 'informationvariable', 'pipelinevariable')
COMMON = {'erroraction': 'any', 'warningaction': 'any', 'informationaction': 'any', 'outbuffer': 'any', 'verbose': 'switch', 'debug': 'switch', 'whatif': 'switch', 'confirm': 'switch'}


def element_values(element):
    return [v if isinstance(v, str) else None for v in (element['many'] if 'many' in element else [element.get('pieces')])]


def cmdlet_fits(row, args, piped):
    if isinstance(row, str):
        return True
    if piped and not row.get('pipeline'):
        return False
    params = {**COMMON, **{k.lower(): v for k, v in row.get('params', {}).items()}}
    named, bound, positional, at = set(), set(), 0, 0
    remaining = row.get('remaining', '').lower()
    args = list(args or [])
    while at < len(args):
        element = args[at]
        if 'splat' in element:
            return False
        if 'param' in element:
            name = element['param'].lower()
            kind = params.get(name)
            if kind is None:
                return False
            named.add(name)
            bound.add(name)
            if kind != 'switch':
                if 'value' in element:
                    values = [element['value'] if isinstance(element['value'], str) else None]
                elif at + 1 < len(args) and 'param' not in args[at + 1] and 'splat' not in args[at + 1]:
                    at += 1
                    if kind == 'block':
                        if 'block' not in args[at]:
                            return False
                        at += 1
                        continue
                    values = element_values(args[at])
                else:
                    return False
                if kind == 'block' or not all(fits(kind, v) for v in values):
                    return False
            at += 1
            continue
        names = [n.lower() for n in row.get('positional', []) if n.lower() not in named or n.lower() == remaining]
        if positional >= len(names) and not (names and names[-1] == remaining):
            return False
        bound.add(names[min(positional, len(names) - 1)])
        kind = params[names[min(positional, len(names) - 1)]]
        if kind == 'block' and 'block' not in element or kind != 'block' and ('block' in element or not all(fits(kind, v) for v in element_values(element))):
            return False
        positional += 1
        at += 1
    return not row.get('bound') or bool(bound & {n.lower() for n in row['bound']})


def call_fits(entry, args):
    return isinstance(entry, str) or all(holds(c, args) for c in entry.get('args', []))


class Classifier:
    def __init__(self, paths, defined, types=(), includes=None, read=()):
        self.files = set(paths)
        self.readable = set(read)
        self.defined = {file: [(n.lower(), plain, at, start, end, top) for n, plain, at, start, end, top in found] for file, found in defined['functions'].items()}
        self.starts = defined.get('starts', {})
        self.changed = {file: {n.lower() for n in names} for file, names in defined['aliases'].items()}
        self.includes = includes or {}
        self.includers = {}
        for file, found in self.includes.items():
            for target, kind, at in found:
                if kind in ('dot', 'call'):
                    self.includers.setdefault(target, []).append((file, at))
        self.types = {(file, name.lower()) for file, name in types}
        self.scopes = {}
        self.launchers = set()

    def down(self, file):
        found, pending = {file}, [file]
        while pending:
            for target, kind, _ in self.includes.get(pending.pop(), ()):
                if kind in ('dot', 'module') and target not in found:
                    found.add(target)
                    pending.append(target)
        return found

    def scope(self, file):
        if file not in self.scopes:
            up, pending = {file}, [file]
            while pending:
                for caller, _ in self.includers.get(pending.pop(), ()):
                    if caller not in up:
                        up.add(caller)
                        pending.append(caller)
            self.scopes[file] = set().union(*(self.down(f) for f in up))
        return self.scopes[file]

    def ready(self, file, offset, where, at, seen=frozenset()):
        if file == where:
            return at < offset or at < self.starts.get(file, 0)
        if file in seen:
            return False
        seen = seen | {file}
        if any(on < offset and where in self.down(target) for target, kind, on in self.includes.get(file, ()) if kind in ('dot', 'module')):
            return True
        return any(self.ready(caller, on, where, at, seen) for caller, on in self.includers.get(file, ()))

    def function(self, file, offset, name):
        scope = self.scope(file)
        found = [(f, plain, at, start, end, top) for f in scope for n, plain, at, start, end, top in self.defined.get(f, ()) if n == name]
        if not found:
            return None
        changed = set().union(*(self.changed.get(f, set()) for f in scope))
        return [] if name in changed or '*' in changed else [f for f, plain, at, start, end, top in found if plain and (self.ready(file, offset, f, at) if top else f == file and start <= offset < end and at < offset)]

    def scripts(self, file, pieces):
        if len(pieces) < 2 or pieces[0] != ROOT or any(p in MARKERS for p in pieces[1:]):
            return []
        rest = ''.join(pieces[1:]).replace('\\', '/').lstrip('/')
        folder, _, name = posixpath.normpath(posixpath.join(posixpath.dirname(file), rest)).rpartition('/')
        if not re.search(r'\.(ps1|psm1|psd1)$', name.lower()) or re.search(r'[*?\[]', folder):
            return []
        return [p for p in self.files if p.rpartition('/')[0] == folder and fnmatch.fnmatchcase(p.rpartition('/')[2].lower(), name.lower())]

    def call(self, section, name, args, what):
        entry = APPROVED[section].get(name)
        if entry is None:
            return [(f'{what}, which the safe table does not list', 'reason', '')]
        return [] if call_fits(entry, args) else [(f'{what} in a form its row does not allow', 'reason', '')]

    def launch(self, path, name, tokens):
        if not name:
            return [('this starts a program named by a value the check cannot read', 'reason', '')]
        row = program_row(path, tokens)
        if row:
            return [(f'this starts {name}', 'known', row)]
        return [(f'this starts {name}, which no program row allows in this form', 'reason', '')]

    def tokens(self, item):
        out = []
        for a in item['args'] or []:
            if a is None or isinstance(a, str):
                out.append(a)
            elif 'param' in a:
                out.append(None if 'value' in a and literal(a['value']) is None else '-' + a['param'] + (':' + a['value'] if 'value' in a else ''))
            elif 'line' in a:
                text = literal(a['line'])
                if text is None:
                    return None
                out += [literal(t) for t in split_command_line([text])]
            elif 'many' in a:
                out += [literal(v) for v in a['many']]
            elif 'pieces' in a:
                out.append(literal(a['pieces']))
            elif 'splat' in a or 'block' in a:
                return None
            else:
                out.append(None)
        return out

    def classify(self, item):
        kind, name, language = item['kind'], item['name'], item.get('language', '')
        if kind == 'unreadable':
            return [(name, 'file' if name.startswith(UNREADABLE_FILE) else 'reason', '')]
        if kind == 'native':
            return self.call('native', name.lower(), item['args'], f'this calls native code {name}')
        if kind == 'call' and name.startswith('com:'):
            return [(f'this uses the COM class {name[4:]}', 'reason', '')]
        if kind == 'call' and name.startswith(('glob:', 'msbuild:')):
            return [({'glob:wildcard folder': 'this glob has a wildcard folder, so it walks every folder it matches',
                      'msbuild:package': 'this brings in a NuGet package, whose build files and analyzers run when the project is built and the check does not read them',
                      'msbuild:item pattern': 'this MSBuild item or target names files by a wildcard or a property, which can walk every folder it matches when the project is evaluated',
                      'msbuild:sdk default items': 'the .NET SDK lists this project folder with recursive wildcards when the project is evaluated',
                      'msbuild:import': 'this imports MSBuild code the check does not read'}[name], 'reason', '')]
        if kind == 'call' and language == 'powershell' and (item['file'], re.sub(r'\.(\.ctor|[^.]+)$', '', name).lower()) in self.types:
            return []
        if kind == 'define':
            shadowed = TABLE['powershell aliases'].get(name.lower(), name.lower()) in APPROVED['powershell']
            return [(f'this defines a function named {name}, like a command the safe table approves, so it changes what that name runs wherever it is in effect', 'reason', '')] if shadowed else []
        if kind == 'call' and name.startswith('repo:'):
            return [(f'this runs a repo function that starts a program from what its caller passes: {name[5:]}', 'reason', '')] if (language, name[5:].lower()) in self.launchers else []
        if kind == 'method' and language == 'python' and any(entry[0] == 'python' and entry[-1].rsplit('.', 1)[-1] == name[1:] for entry in self.launchers):
            return [(f'this calls {name} on a value the check cannot type, and a repo function of that name starts a program from what its caller passes', 'reason', '')]
        if kind in ('call', 'method'):
            section = 'workflow' if name.startswith(('action:', 'msbuild:')) else f'{language} methods' if kind == 'method' else 'python' if language == 'python' else 'dotnet'
            return self.call(section, name.lower() if kind == 'method' else name, item['args'], f'this calls {name}')
        if kind != 'command':
            return [(f'the check does not know the kind {kind}', 'file', '')]
        if language == 'powershell':
            return self.powershell(item)
        if language in ('bash', 'cmd') and name in APPROVED[language]:
            row, tokens = APPROVED[language][name], self.tokens(item)
            return [] if isinstance(row, str) or tokens is not None and program_tokens(row, tokens) else [(f'{language} {name} in a form its row does not allow', 'reason', '')]
        return self.launch(item.get('path'), name, self.tokens(item))

    def powershell(self, item):
        name, file = item['name'], item['file']
        if not name:
            pieces = [p for p in re.split('([\0-\4])', item['pieces']) if p]
            targets = self.scripts(file, pieces) if item.get('operator') in ('Dot', 'Ampersand') else []
            if targets and any(t not in self.readable for t in targets):
                return [(f'this runs {", ".join(sorted(t for t in targets if t not in self.readable))}, a script the check does not read', 'file', '')]
            if targets and pieces[0] == ROOT and any(('powershell', t, '<script>') in self.launchers for t in targets):
                return [(f'this runs {targets[0]}, a repo script that starts a program from the parameters its caller passes', 'reason', '')]
            if targets:
                return [] if pieces[0] == ROOT else [(f'this runs {targets[0]} from a folder the check cannot read', 'reason', '')]
            if item.get('operator') in ('Dot', 'Ampersand') and len(pieces) == 1 and re.fullmatch(r'[A-Za-z]+-\w+', pieces[0]):
                return self.powershell(dict(item, name=pieces[0]))
            path = literal(pieces)
            return self.launch(path, path and re.split(r'[\\/]', path)[-1], self.tokens(item))
        lowered = name.lower()
        captured = [a['param'] for a in item['args'] or [] if 'param' in a and (a['param'].lower() in ('ov', 'ev', 'wv', 'iv', 'pv') or len(a['param']) >= 4 and any(v.startswith(a['param'].lower()) for v in VARIABLES))]
        if captured:
            return [(f'{name} -{captured[0]} stores its output in a variable, which the check does not follow', 'reason', '')]
        if re.search(r'[\\/]|\.\w+$', lowered):
            return self.launch(name, re.split(r'[\\/]', name)[-1], self.tokens(item))
        own = self.function(file, item.get('offset', 0), lowered)
        if own:
            return [(f'this runs a repo function that starts a program from what its caller passes: {name}', 'reason', '')] if any(('powershell', f, lowered) in self.launchers for f in own) else []
        changed = set().union(*(self.changed.get(f, set()) for f in self.scope(file)))
        if lowered in changed or '*' in changed:
            return [(f'{name} may be renamed by Set-Alias or the function: drive in this scope', 'reason', '')]
        if lowered in TABLE['powershell platform aliases']:
            return [(f'{name} is a PowerShell alias on Windows and a program elsewhere, so the check cannot tell what it runs', 'reason', '')]
        cmdlet = TABLE['powershell aliases'].get(lowered, lowered)
        row = APPROVED['powershell'].get(cmdlet)
        if row is not None:
            return [] if cmdlet_fits(row, item['args'], item.get('piped')) else [(f'{name} in a form its row does not allow', 'reason', '')]
        if own is not None:
            return [(f'this runs {name}, a function defined conditionally, nested, more than once or after this line, which runs a command no row allows where that definition is not in effect', 'reason', '')]
        if any(lowered == n for found in self.defined.values() for n, *_ in found):
            return [(f'this runs {name}, a function of another repo file that this file does not load where the check can see it', 'reason', '')]
        if re.fullmatch(r'[a-z]+-[a-z0-9]+', cmdlet):
            return [(f'this runs {name}, a command the safe table does not list', 'reason', '')]
        return self.launch(name, name, self.tokens(item))

    def run(self, facts):
        self.launchers, before = set(), None
        while before != len(self.launchers):
            before = len(self.launchers)
            for item in facts:
                if not item.get('fromParameter'):
                    continue
                found = [message for message, outcome, _ in self.classify(item) if outcome in ('reason', 'known')]
                named = 'invoke-expression' if item['kind'] == 'unreadable' and item['name'].startswith('Invoke-Expression') else item.get('path') or item.get('name') or ''
                runner = re.sub(r'\.(exe|com)$', '', re.split(r'[\\/]', named.lower())[-1]) in TABLE['runners']
                forwards = any(m.startswith(('this runs a repo function that starts', 'this runs a repo script that starts')) for m in found)
                if forwards or found and runner or any(m.startswith(('this starts', 'the program', 'arguments passed', 'a starred', 'Start-Process', 'New-ScheduledTaskAction')) for m in found) and item.get('programFromParameter'):
                    self.launchers.add(('powershell', item['file'], item['within'].lower()) if item.get('language') == 'powershell' else (item.get('language'), item['within'].lower()))
        findings = {}
        for item in facts:
            found = self.classify(item)
            if found:
                findings.setdefault((item['file'], item['line']), (item['text'], []))[1].extend(found)
        return findings
