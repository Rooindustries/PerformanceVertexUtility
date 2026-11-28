import posixpath
import re
import xml.parsers.expat

from reparse_rows import APPROVED, TABLE, fact, lines_of

TOKEN = r'(?:"[^"]*"|[^\s"])+'
REDIRECT = r'(?<!\S)(?:[12]?>>?|<) ?(?:&[12]|[A-Za-z0-9_.:\\/-]+)(?!\S)'
CONDITIONS = ('equ', 'neq', 'lss', 'leq', 'gtr', 'geq')


def cmd_script(relative, source, offset=0, lines=None):
    try:
        text = source if isinstance(source, str) else source.decode('ascii')
    except UnicodeDecodeError:
        return [fact(relative, 1, '', 'unreadable', 'cmd reads this file in the console code page, so only ASCII is readable')]
    if re.search(r'\r(?!\n)', text):
        return [fact(relative, 1 + offset, '', 'unreadable', 'cmd drops a carriage return that does not end a line, so the check cannot see where its commands start')]
    lines = lines or lines_of(text)
    facts = []
    for number, line in enumerate(re.split(r'\r\n|\n', text), 1 + offset):
        stripped = line.strip(' \t')
        source = lines[number - 1] if number <= len(lines) else line
        if not stripped or re.fullmatch(r':[A-Za-z0-9_]+', stripped):
            continue
        if re.match(r'(?i)(rem\b|::)', stripped) and not re.search(r'[&|<>^%!()"]', stripped):
            continue
        if stripped.startswith(':') or re.match(r'(?i)rem\b', stripped):
            facts.append(fact(relative, number, source, 'unreadable', 'cmd reads this label or comment in a way the check does not', language='cmd'))
            continue
        facts += cmd_facts(relative, number, source, stripped)
    return facts


def cmd_parts(source):
    parts, current, quoted, at = [], '', False, 0
    while at < len(source):
        letter = source[at]
        if letter == '"':
            quoted = not quoted
        if not quoted and letter in '&|':
            parts.append(current)
            current = ''
            at += 2 if source[at + 1:at + 2] == letter else 1
            continue
        current += letter
        at += 1
    return parts + [current], quoted


def cmd_facts(relative, line, text, source):
    refuse = lambda why: [fact(relative, line, text, 'unreadable', why, language='cmd')]
    if re.search(r'[%!^`()\r\n,;]', source):
        return refuse('cmd expands %, ! or ^, groups with parentheses, splits at , or ;, or breaks at a new line in this command line, so the check cannot read it')
    parts, open_quote = cmd_parts(source)
    if open_quote:
        return refuse('cmd reads this line with a quote left open, which the check does not read')
    out = []
    for index, part in enumerate(parts):
        bare = re.sub(REDIRECT, ' ', part)
        if re.search(r'[<>]', bare):
            out += refuse('cmd redirects in a form the check does not read')
            continue
        words = re.findall(TOKEN, bare)
        while words and words[0].lower().lstrip('@') == 'if':
            words = words[1:]
            words = words[1:] if words[:1] and words[0].lower() == '/i' else words
            words = words[1:] if words[:1] and words[0].lower() == 'not' else words
            head = words[0].lower() if words else ''
            if head in ('exist', 'defined', 'errorlevel') and len(words) > 2:
                words = words[2:]
            elif len(words) > 1 and re.fullmatch(r'("[^"=]*"|[^"=]+)==("[^"=]*"|[^"=]+)', words[0]):
                words = words[1:]
            elif len(words) > 3 and words[1].lower() in CONDITIONS:
                words = words[3:]
            else:
                out += refuse('cmd runs a command after a condition the check cannot read')
                words = []
        if not words:
            continue
        if words[0].startswith('@') and (index or words[0] != text.strip(' \t').split()[0]):
            out += refuse('cmd reads @ here in a way the check does not read')
            continue
        words = [w[1:-1] if len(w) > 1 and w[0] == w[-1] == '"' and '"' not in w[1:-1] else w for w in words]
        name = words[0].lstrip('@').lower()
        if '"' in name:
            out += refuse('cmd runs a program named in a form the check cannot read')
            continue
        head = re.match(r'[^/]+', name)
        if head and head.group(0) in APPROVED['cmd'] and head.group(0) != name:
            words = [head.group(0), name[len(head.group(0)):]] + words[1:]
            name = head.group(0)
        out.append(fact(relative, line, text, 'command', name, words[1:], shell='cmd', language='cmd', path=words[0].lstrip('@')))
    return out


def msbuild_facts(relative, data, files=()):
    rules = TABLE['msbuild']
    facts, stack, texts = [], [], []
    lines = lines_of(data.decode('utf-8-sig', 'replace'))
    parser = xml.parsers.expat.ParserCreate()

    def add(line, kind, name):
        facts.append(fact(relative, line, lines[line - 1] if line <= len(lines) else '', kind, name, None))

    def functions(value, line):
        for named in re.finditer(r'\$\(\s*\[([\w.]+)\]::(\w+)|\$\(\s*\[', value):
            add(line, 'call', named.group(1) + '.' + named.group(2)) if named.group(1) else add(line, 'unreadable', 'an MSBuild property function is written in a form the check cannot read')

    def shaped(kind, value, line, what):
        if re.search(r'[@%]\(', value):
            return add(line, 'unreadable', f'{what} expands an item list or metadata, which the check does not follow')
        if kind == 'literal' and re.search(r'\$\(|[*?]', value):
            return add(line, 'unreadable', f'{what} must be a literal with no property or wildcard')
        if isinstance(kind, list) and value.lower() not in (v.lower() for v in kind):
            return add(line, 'unreadable', f'{what} has a value its row does not list')
        if kind == 'file' and any(re.search(r'[*?]', part) or any(p not in TABLE['msbuild path properties'] for p in re.findall(r'\$\((\w+)\)', part)) for part in value.split(';')):
            return add(line, 'call', 'msbuild:item pattern')
        if kind == 'project' and posixpath.normpath(posixpath.join(posixpath.dirname(relative), value.replace('\\', '/'))) not in files:
            return add(line, 'unreadable', f'{what} names a project the check does not read')
        if kind == 'package':
            return add(line, 'call', 'msbuild:package')
        if kind == 'properties':
            for pair in (p for p in value.split(';') if p.strip()):
                key, _, assigned = pair.partition('=')
                if key.strip() not in rules['properties']:
                    add(line, 'unreadable', f'{what} sets the MSBuild property {key.strip()}, which the check has no rule for')
                else:
                    shaped(rules['properties'][key.strip()]['shape'], assigned.strip(), line, what)
        if kind == 'sdk':
            return add(line, 'call', 'msbuild:sdk default items' if re.fullmatch(r'Microsoft\.NET\.Sdk(\.\w+)*', value) else 'msbuild:import')

    def start(name, attributes):
        line = parser.CurrentLineNumber
        parent = stack[-1] if stack else None
        texts.append([])
        stack.append(name)
        for value in attributes.values():
            functions(value, line)
        if parent == 'PropertyGroup':
            spec = {'Condition': 'condition'} if name in rules['properties'] else None
            what = f'the MSBuild property {name}'
        elif parent == 'ItemGroup':
            spec, what = rules['items'].get(name), f'the MSBuild item {name}'
        elif len(stack) > 2 and stack[-3] == 'ItemGroup':
            spec, what = ({} if name in rules['metadata'] else None), f'the item metadata {name}'
        elif parent == 'Target' and name not in ('PropertyGroup', 'ItemGroup'):
            spec, what = rules['tasks'].get(name), f'the MSBuild task {name}'
        else:
            element = rules['elements'].get(name)
            spec = element['attributes'] if element and (parent in element['parents'] or parent is None and not element['parents']) else None
            what = f'the MSBuild element {name}'
        if spec is None:
            return add(line, 'unreadable', f'{what} is not on the check\'s list of MSBuild elements, so it may run or import code the check does not read')
        for key, value in attributes.items():
            kind = {'Condition': 'condition', **spec}.get(key)
            if kind is None:
                add(line, 'unreadable', f'{what} has the attribute {key}, which the check has no rule for')
            elif kind != 'condition':
                shaped(kind, value, line, f'{what} {key}')

    def end(name):
        stack.pop()
        content = ''.join(texts.pop())
        line = parser.CurrentLineNumber
        functions(content, line)
        if stack and stack[-1] == 'PropertyGroup' and name in rules['properties']:
            shaped(rules['properties'][name]['shape'], content.strip(), line, f'the MSBuild property {name}')
        elif content.strip() and not (len(stack) > 1 and stack[-2] == 'ItemGroup' and name in rules['metadata']):
            add(line, 'unreadable', f'the MSBuild element {name} holds text the check has no rule for')

    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.CharacterDataHandler = lambda content: texts[-1].append(content)
    try:
        parser.Parse(data, True)
    except xml.parsers.expat.ExpatError as error:
        return [fact(relative, error.lineno, '', 'unreadable', f'MSBuild cannot read this project: {error}')]
    return facts
