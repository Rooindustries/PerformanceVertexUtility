import argparse
import ast
import builtins
import fnmatch
import io
import json
import os
import posixpath
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import tokenize

import yaml

HERE = Path(__file__).resolve().parent
local_tree = runpy.run_path(str(HERE / 'local_tree.py'))['entries']
ALLOWLIST = 'tools/validation/reparse-walk-allowlist.json'
sys.path.insert(0, str(HERE))
from reparse_rows import (HOLE, PATH, SELF, BLOCK, ROOT, MARKERS, split_command_line, TABLE, APPROVED, SCOPE, PRODUCT, fact, tagged, lines_of, literal, Classifier)
from reparse_syntax import cmd_script, msbuild_facts
PROJECTS = ('.csproj', '.props', '.targets')


def concat(left, right):
    if len(left) * len(right) > 16:
        return [[HOLE]]
    out = []
    for a in left:
        for b in right:
            merged = list(a)
            for piece in b:
                if merged and piece and merged[-1] and piece not in MARKERS and merged[-1] not in MARKERS:
                    merged[-1] += piece
                elif piece:
                    merged.append(piece)
            out.append(merged)
    return out


def union(*values):
    out = [v for value in values for v in value]
    return out if len(out) <= 16 else [[HOLE]]


def as_path(values):
    return [[PATH if piece == HOLE else piece for piece in value] for value in values]


def pieces_of(text):
    return [p for p in re.split('([\0-\4])', text) if p]


def anchored(file, pieces, files):
    if len(pieces) < 2 or pieces[0] != ROOT or any(p in MARKERS for p in pieces[1:]):
        return None
    path = posixpath.normpath(posixpath.join(posixpath.dirname(file), ''.join(pieces[1:]).replace('\\', '/').lstrip('/')))
    return path if path in files else None


def program_of(pieces):
    if pieces == [SELF]:
        return '<self>'
    if not pieces or pieces[-1] in MARKERS:
        return None
    last = pieces[-1]
    joined = re.search(r'[^\\/]+\.(exe|com)/[^\\/]+$', last, re.IGNORECASE)
    if joined:
        return joined.group(0)
    cut = max(last.rfind('\\'), last.rfind('/'))
    if cut < 0 and len(pieces) > 1:
        return None
    return last[cut + 1:] or None


def token_of(pieces):
    if all(p not in MARKERS for p in pieces):
        return ''.join(pieces)
    name = program_of(pieces)
    if pieces and pieces[0] == PATH:
        return {'path': True, 'name': name}
    if pieces and pieces[0] not in (HOLE, SELF, BLOCK):
        return {'prefix': pieces[0], 'name': name}
    return None


class PythonReader:
    LAUNCHERS = {'subprocess.run', 'subprocess.call', 'subprocess.check_call', 'subprocess.check_output', 'subprocess.Popen', 'os.system'}
    KINDS = set('Module FunctionDef AsyncFunctionDef ClassDef Return Delete Assign TypeAlias AugAssign AnnAssign For AsyncFor While If With AsyncWith Match Raise Try TryStar Assert Import ImportFrom '
                'Global Nonlocal Expr Pass Break Continue BoolOp NamedExpr BinOp UnaryOp Lambda IfExp Dict Set ListComp SetComp DictComp GeneratorExp Await Yield YieldFrom Compare Call FormattedValue '
                'JoinedStr Constant Attribute Subscript Starred Name List Tuple Slice Load Store Del And Or Add Sub Mult MatMult Div Mod Pow LShift RShift BitOr BitXor BitAnd FloorDiv Invert Not UAdd '
                'USub Eq NotEq Lt LtE Gt GtE Is IsNot In NotIn comprehension ExceptHandler arguments arg keyword alias withitem match_case MatchValue MatchSingleton MatchSequence MatchMapping '
                'MatchClass MatchStar MatchAs MatchOr TypeIgnore TypeVar ParamSpec TypeVarTuple'.split())
    SCOPES = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)
    DUNDERS = {'__name__', '__file__', '__doc__', '__init__'}
    FIXED = ('builtin', 'module', 'import', 'def', 'repo name', 'repo module')
    files, stems, methods, tops, root = set(), set(), set(), {}, None

    def __init__(self, relative, data):
        self.relative = relative
        self.stem = Path(relative).stem
        self.facts = []
        try:
            encoding, _ = tokenize.detect_encoding(io.BytesIO(data).readline)
            self.lines = lines_of(data.decode(encoding))
            self.tree = ast.parse(data, relative)
        except (SyntaxError, ValueError, UnicodeDecodeError) as error:
            self.facts.append(fact(relative, (error.lineno if isinstance(error, SyntaxError) else None) or 1, '', 'unreadable', f'Python cannot read this file: {error}'))
            return
        self.parent = {child: node for node in ast.walk(self.tree) for child in ast.iter_child_nodes(node)}
        self.scopes = {}
        self.read()

    def add(self, node, kind, name, args=None, varied=None, **extra):
        line = node.lineno if isinstance(node, (ast.stmt, ast.expr)) else 1
        function = self.parent.get(node)
        while function is not None and not isinstance(function, (ast.FunctionDef, ast.AsyncFunctionDef)):
            function = self.parent.get(function)
        if function is not None and varied is not None:
            extra.update(within=f'{self.stem}.{function.name}', fromParameter=self.varied(varied), programFromParameter=self.varied(varied[:1]))
        self.facts.append(fact(self.relative, line, self.lines[line - 1] if line <= len(self.lines) else '', kind, name, args, **extra))

    def varied(self, nodes):
        return any(isinstance(n, ast.Name) and self.binding(n.id, n)[0] not in self.FIXED for node in nodes if node is not None for n in ast.walk(node))

    def scope_of(self, node):
        node = self.parent.get(node)
        while node is not None and not isinstance(node, self.SCOPES + (ast.Module, ast.ClassDef)):
            node = self.parent.get(node)
        return node

    def own(self, scope):
        pending = list(ast.iter_child_nodes(scope))
        while pending:
            node = pending.pop()
            yield node
            if not isinstance(node, self.SCOPES + (ast.ClassDef,)):
                pending += list(ast.iter_child_nodes(node))

    def module_file(self, dotted):
        parts = dotted.split('.')
        for candidate in (posixpath.join(posixpath.dirname(self.relative), *parts) + '.py', posixpath.join(posixpath.dirname(self.relative), *parts, '__init__.py')):
            if candidate in self.files:
                return candidate
        return 'ambiguous' if parts[0] in self.stems else None

    def binds(self, scope):
        if scope in self.scopes:
            return self.scopes[scope]
        found = {}
        bind = lambda name, value: found.setdefault(name, []).append(value)
        if isinstance(scope, self.SCOPES) and not isinstance(scope, (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)):
            arguments = scope.args
            for argument in arguments.posonlyargs + arguments.args + arguments.kwonlyargs + [a for a in (arguments.vararg, arguments.kwarg) if a]:
                bind(argument.arg, ('param', scope))
        for node in self.own(scope):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    module = alias.name if alias.asname else alias.name.split('.')[0]
                    place = self.module_file(module)
                    if place == 'ambiguous':
                        self.add(node, 'unreadable', f'{module} names a repo module outside this folder, so the check cannot tell which file Python imports')
                    bind(alias.asname or alias.name.split('.')[0], ('ambiguous', module) if place == 'ambiguous' else ('repo module', place) if place else ('module', module))
            elif isinstance(node, ast.ImportFrom):
                for alias in node.names:
                    if alias.name == '*' or node.level:
                        self.add(node, 'unreadable', 'a star or relative import binds names the check cannot list')
                        continue
                    place = self.module_file(node.module)
                    if place == 'ambiguous' and alias is node.names[0]:
                        self.add(node, 'unreadable', f'{node.module} names a repo module outside this folder, so the check cannot tell which file Python imports')
                    bind(alias.asname or alias.name, ('ambiguous', node.module) if place == 'ambiguous' else ('repo name', place, alias.name) if place else ('import', f'{node.module}.{alias.name}'))
            elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                bind(node.name, ('def', node) if not node.decorator_list and self.parent.get(node) is scope else ('changed', node))
            elif isinstance(node, (ast.Assign, ast.AnnAssign, ast.AugAssign, ast.NamedExpr, ast.For, ast.AsyncFor, ast.With, ast.AsyncWith, ast.ExceptHandler, ast.Delete)):
                targets = node.targets if isinstance(node, (ast.Assign, ast.Delete)) else [node.target] if hasattr(node, 'target') else [i.optional_vars for i in node.items if i.optional_vars] if hasattr(node, 'items') else []
                for name in (n for t in targets for n in ast.walk(t) if isinstance(n, ast.Name) and isinstance(n.ctx, (ast.Store, ast.Del))):
                    bind(name.id, ('value', node.value) if isinstance(node, (ast.Assign, ast.AnnAssign, ast.NamedExpr)) and name is (node.targets[0] if isinstance(node, ast.Assign) else node.target) and getattr(node, 'value', None) is not None else ('unknown',))
                if isinstance(node, ast.ExceptHandler) and node.name:
                    bind(node.name, ('unknown',))
            elif isinstance(node, ast.comprehension):
                for name in (n for n in ast.walk(node.target) if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Store)):
                    bind(name.id, ('unknown',))
            elif isinstance(node, (ast.Global, ast.Nonlocal)):
                for name in node.names:
                    found[name] = [('outer',)]
        self.scopes[scope] = found
        return found

    def lookup(self, name, node):
        scope, first = self.scope_of(node), True
        while scope is not None:
            if first or not isinstance(scope, ast.ClassDef):
                bindings = self.binds(scope).get(name)
                if bindings and bindings != [('outer',)]:
                    return bindings
            first = False
            scope = self.scope_of(scope) if not isinstance(scope, ast.Module) else None
        return None

    def binding(self, name, node):
        bindings = self.lookup(name, node)
        if bindings is None:
            return ('builtin', 'builtins.' + name) if hasattr(builtins, name) else ('none',)
        return bindings[0] if len(bindings) == 1 or all(b == bindings[0] and b[0] in ('module', 'import') for b in bindings) else ('many',)

    def top(self, path, name):
        if path not in self.tops:
            counted = {}
            for node in ast.parse((self.root / path).read_bytes(), path).body:
                if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    names = [node.name]
                elif isinstance(node, (ast.Import, ast.ImportFrom)):
                    names = [(a.asname or a.name).split('.')[0] for a in node.names]
                else:
                    names = [n.id for n in ast.walk(node) if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Store)]
                for each in names:
                    counted.setdefault(each, []).append(node)
            self.tops[path] = {n: v[0] for n, v in counted.items() if len(v) == 1 and isinstance(v[0], (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and not v[0].decorator_list}
        return name in self.tops[path]


    def method(self, receiver, attr):
        bound = self.lookup(receiver.id, receiver) or []
        function = bound[0][1] if len(bound) == 1 and bound[0][0] == 'param' else None
        owner = self.parent.get(function)
        if not isinstance(function, (ast.FunctionDef, ast.AsyncFunctionDef)) or function.decorator_list or not isinstance(owner, ast.ClassDef) or (function.args.posonlyargs + function.args.args)[:1] == [] \
                or (function.args.posonlyargs + function.args.args)[0].arg != receiver.id:
            return None
        defined = [n for n in owner.body if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name == attr]
        others = [n for n in owner.body if not isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and any(isinstance(x, ast.Name) and x.id == attr for x in ast.walk(n))]
        return owner if len(defined) == 1 and not defined[0].decorator_list and not others else None

    def qualified(self, node):
        if isinstance(node, ast.Name):
            found = self.binding(node.id, node)
            if found[0] in ('builtin', 'module', 'import'):
                return ('name', found[1])
            if found[0] == 'def':
                return ('repo', f'{self.stem}.{found[1].name}')
            if found[0] == 'repo name':
                return ('repo', f'{Path(found[1]).stem}.{found[2]}') if self.top(found[1], found[2]) else ('value', f'{node.id} is not a function or class defined once at the top of {found[1]}')
            if found[0] == 'many':
                return ('value', f'{node.id} is bound more than once here, so the check cannot tell what it calls')
            if found[0] == 'value' and isinstance(found[1], ast.Lambda):
                return ('repo', None)
            return ('value', f'{node.id} holds a value the check does not follow')
        if not isinstance(node, ast.Attribute):
            return ('value', 'this calls a value the check does not follow')
        attr, base = node.attr, node.value
        if attr.startswith('__') and attr.endswith('__') and attr not in self.DUNDERS:
            return ('refused', f'{attr} reaches Python internals, which can hold any function')
        if isinstance(base, ast.Call) and self.qualified(base.func) == ('name', 'builtins.type') and attr != '__name__':
            return ('refused', 'this reaches a class through type(), which can run its methods with any value as self')
        if isinstance(base, ast.Call) and base.args and isinstance(base.args[0], ast.Constant) and isinstance(base.args[0].value, str) \
                and self.qualified(base.func) in (('name', 'ctypes.WinDLL'), ('name', 'ctypes.CDLL'), ('name', 'ctypes.OleDLL')):
            return ('native', Path(base.args[0].value).stem.lower() + '!' + attr)
        if isinstance(base, ast.Name) and base.id in ('self', 'cls'):
            return ('repo', f'{self.stem}.{attr}') if self.method(base, attr) else ('method', '.' + attr)
        if isinstance(base, ast.Name):
            found = self.binding(base.id, base)
            if found[0] in ('builtin', 'module', 'import'):
                return ('name', f'{found[1]}.{attr}')
            if found[0] == 'repo module':
                return ('repo', f'{Path(found[1]).stem}.{attr}') if self.top(found[1], attr) else ('value', f'{attr} is not a function or class defined once at the top of {found[1]}')
            if found[0] == 'ambiguous':
                return ('value', f'{base.id}.{attr} is reached through a module the check cannot place')
            if found[0] == 'def' and isinstance(found[1], ast.ClassDef) and any(isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name == attr for n in found[1].body):
                return ('refused', f'{base.id}.{attr} reaches a method through its class, which can run it with any value as self')
            return ('method', '.' + attr)
        if isinstance(base, ast.Attribute):
            inner = self.qualified(base)
            return ('name', f'{inner[1]}.{attr}') if inner[0] == 'name' else inner if inner[0] == 'refused' else ('method', '.' + attr)
        return ('method', '.' + attr)

    def argument(self, value, **key):
        out = dict(key)
        if isinstance(value, ast.Constant) and isinstance(value.value, (str, bool, int, float, type(None))):
            out['value'] = value.value
        if isinstance(value, ast.Lambda) or isinstance(value, (ast.Name, ast.Attribute)) and self.qualified(value)[0] in ('name', 'repo', 'native'):
            out['callable'] = True
        return out

    def arguments(self, node):
        args = [self.argument(value, i=index) for index, value in enumerate(node.args) if not isinstance(value, ast.Starred)]
        args += [self.argument(keyword.value, name=keyword.arg) for keyword in node.keywords if keyword.arg]
        if any(isinstance(value, ast.Starred) for value in node.args) or any(keyword.arg is None for keyword in node.keywords):
            args.append({'splat': True})
        return args

    def repo_path(self, node):
        return all(anchored(self.relative, v, self.files) and ''.join(v).endswith('.py') for v in self.resolve(node))

    def resolve(self, node, depth=0):
        if node is None or depth > 12:
            return [[HOLE]]
        if isinstance(node, ast.Constant):
            value = node.value.decode('utf-8', 'replace') if isinstance(node.value, bytes) else node.value
            return [[value]] if isinstance(value, str) else [[HOLE]]
        if isinstance(node, ast.JoinedStr):
            out = [[]]
            for part in node.values:
                out = concat(out, (self.resolve(part.value, depth + 1) if part.format_spec is None and part.conversion == -1 else [[HOLE]]) if isinstance(part, ast.FormattedValue) else self.resolve(part, depth + 1))
            return out
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            return concat(self.resolve(node.left, depth + 1), self.resolve(node.right, depth + 1))
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            return concat(concat(as_path(self.resolve(node.left, depth + 1)), [['\\']]), self.resolve(node.right, depth + 1))
        if isinstance(node, ast.IfExp):
            return union(self.resolve(node.body, depth + 1), self.resolve(node.orelse, depth + 1))
        if isinstance(node, ast.Name) and node.id == '__file__' and self.binding('__file__', node)[0] in ('builtin', 'none'):
            return [[ROOT, '\\' + Path(self.relative).name]]
        if isinstance(node, ast.Attribute) and node.attr == 'parent':
            return self.up(self.resolve(node.value, depth + 1), 1)
        if isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute) and node.value.attr == 'parents':
            level = node.slice.value if isinstance(node.slice, ast.Constant) and isinstance(node.slice.value, int) else None
            return self.up(self.resolve(node.value.value, depth + 1), level + 1) if level is not None else [[PATH]]
        if isinstance(node, ast.Call):
            function = self.qualified(node.func) if isinstance(node.func, (ast.Name, ast.Attribute)) else None
            if function in (('name', 'builtins.str'), ('name', 'os.fspath'), ('name', 'pathlib.Path'), ('name', 'os.path.abspath'), ('name', 'os.path.realpath'), ('name', 'os.path.normpath')) and len(node.args) == 1:
                return self.resolve(node.args[0], depth + 1)
            if function == ('name', 'os.path.join') and node.args:
                out = as_path(self.resolve(node.args[0], depth + 1))
                for part in node.args[1:]:
                    out = concat(concat(out, [['\\']]), self.resolve(part, depth + 1))
                return out
            if isinstance(node.func, ast.Attribute) and node.func.attr in ('resolve', 'absolute') and not node.args:
                return as_path(self.resolve(node.func.value, depth + 1))
            if function == ('name', 'os.path.dirname') and len(node.args) == 1:
                return self.up(self.resolve(node.args[0], depth + 1), 1)
            if isinstance(node.func, ast.Attribute) and node.func.attr in ('with_name', 'joinpath') and node.args:
                head = self.up(self.resolve(node.func.value, depth + 1), 1) if node.func.attr == 'with_name' else as_path(self.resolve(node.func.value, depth + 1))
                return concat(concat(head, [['\\']]), self.resolve(node.args[-1], depth + 1))
        return [[HOLE]]

    def up(self, values, levels):
        return [v + ['\\..'] * levels if v and v[0] == ROOT else [PATH] for v in values]

    def environ(self, node):
        holder = self.parent.get(node)
        if isinstance(holder, ast.Subscript) and holder.value is node:
            if isinstance(holder.ctx, ast.Load) or isinstance(holder.slice, ast.Constant) and holder.slice.value in TABLE['environment']:
                return
            return self.add(node, 'unreadable', 'this changes an environment variable that is not on the safe list of names, or one named by a value')
        if isinstance(holder, ast.Attribute) or isinstance(holder, ast.Dict) and None in holder.keys and holder.values[holder.keys.index(None)] is node \
                or isinstance(holder, ast.Call) and holder.args[:1] == [node] and self.qualified(holder.func) == ('name', 'builtins.dict'):
            return
        self.add(node, 'unreadable', 'this reaches os.environ as a value, so the check cannot see which variables it changes')

    def environment(self, node):
        if isinstance(node, ast.Dict):
            return all(isinstance(v, (ast.Name, ast.Attribute)) and self.qualified(v) == ('name', 'os.environ') if k is None else isinstance(k, ast.Constant) and k.value in TABLE['environment'] for k, v in zip(node.keys, node.values))
        return isinstance(node, ast.Call) and self.qualified(node.func) == ('name', 'builtins.dict') and len(node.args) == 1 and isinstance(node.args[0], (ast.Name, ast.Attribute)) \
            and self.qualified(node.args[0]) == ('name', 'os.environ') and all(k.arg in TABLE['environment'] for k in node.keywords)

    def read(self):
        skipped = set()
        for node in ast.walk(self.tree):
            if type(node).__name__ not in self.KINDS:
                self.add(node, 'unreadable', f'the check has no rule for the Python construct {type(node).__name__}')
            if isinstance(node, ast.Attribute):
                skipped.add(id(node.value))
                if isinstance(node.ctx, (ast.Store, ast.Del)) and node.attr in self.methods:
                    self.add(node, 'unreadable', f'this sets an attribute named {node.attr}, like a method of a repo class, which changes what a call of that method runs')
            if isinstance(node, (ast.Name, ast.Attribute)) and isinstance(node.ctx, ast.Load) and self.qualified(node) == ('name', 'os.environ'):
                self.environ(node)
            if not isinstance(node, ast.Call):
                continue
            skipped.add(id(node.func))
            kind, name = self.qualified(node.func) if isinstance(node.func, (ast.Name, ast.Attribute)) else ('repo', None) if isinstance(node.func, ast.Lambda) else ('value', 'this calls a value the check does not follow')
            if kind in ('value', 'refused'):
                self.add(node, 'unreadable', name, varied=[node.func])
            elif kind == 'repo':
                name and self.add(node, 'call', 'repo:' + name, None, varied=[node.func] + node.args + [k.value for k in node.keywords])
            elif kind == 'native':
                self.add(node, 'native', name, self.arguments(node))
            elif kind == 'method':
                self.add(node, 'method', name, self.arguments(node))
            elif name in self.LAUNCHERS:
                self.launch(node, name)
            elif not (name == 'runpy.run_path' and node.args and self.repo_path(node.args[0])):
                self.add(node, 'call', name, self.arguments(node))
        for node in ast.walk(self.tree):
            if isinstance(node, (ast.Name, ast.Attribute)) and id(node) not in skipped and isinstance(node.ctx, ast.Load):
                kind, name = self.qualified(node)
                if kind == 'refused' or kind == 'native':
                    self.add(node, 'unreadable' if kind == 'refused' else 'native', name, None)
                elif kind == 'repo' and name:
                    self.add(node, 'call', 'repo:' + name, None, reference=True)
                elif kind == 'name' and not (isinstance(node, ast.Name) and self.binding(node.id, node)[0] == 'module'):
                    self.add(node, 'call', name, None, reference=True)

    def launch(self, node, name):
        first = node.args[0] if node.args else next((k.value for k in node.keywords if k.arg in ('args', 'command')), None)
        listed = isinstance(first, (ast.List, ast.Tuple))
        varied = ([first.elts[0]] + first.elts[1:] if listed and first.elts else [first])
        refuse = lambda why: self.add(node, 'unreadable', why, varied=varied)
        if any(k.arg is None for k in node.keywords) or any(isinstance(a, ast.Starred) for a in node.args) or listed and any(isinstance(e, ast.Starred) for e in first.elts):
            return refuse('arguments passed with * or ** hide the program this starts')
        if name == 'os.system' or any(k.arg == 'shell' and not (isinstance(k.value, ast.Constant) and k.value.value is False) for k in node.keywords):
            return self.add(node, 'command', '<shell>', [], varied=varied, raw=None, path=None)
        environment = next((k.value for k in node.keywords if k.arg == 'env'), None)
        if environment is not None and not self.environment(environment):
            return refuse('this starts a program with an environment built where the check does not follow it, or with a variable that is not on the safe list of names')
        executable = next((k.value for k in node.keywords if k.arg == 'executable'), None)
        if executable is not None and not (isinstance(executable, ast.Constant) and isinstance(executable.value, str)):
            return refuse('the program this starts is a value the check does not follow')
        literal_text = lambda value: value.value if isinstance(value, ast.Constant) and isinstance(value.value, str) else None
        if listed and first.elts:
            tokens = [literal_text(e) for e in first.elts]
        elif literal_text(first) is not None:
            tokens = [''.join(t) for t in split_command_line([first.value])]
        else:
            return refuse('the program list this starts is built where the check does not follow it')
        program = executable.value if executable is not None else tokens[0] if tokens else None
        if program is None:
            return refuse('the program this starts is a value the check does not follow')
        self.add(node, 'command', program_of([program]), tokens[1:], varied=varied, raw=None, path=program)


def methods_of(path):
    try:
        tree = ast.parse(path.read_bytes())
    except (SyntaxError, ValueError):
        return []
    return [n for c in ast.walk(tree) if isinstance(c, ast.ClassDef) for n in c.body if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef))]


def git(root, *arguments):
    return subprocess.check_output(['git', *arguments], cwd=root).decode('utf-8')


def read_powershell(root, files, texts, definitions=()):
    with tempfile.TemporaryDirectory() as folder:
        request = Path(folder, 'request.json')
        request.write_text(json.dumps({'root': str(root), 'files': files, 'texts': texts, 'definitions': list(definitions),
                                       'types': [t.lower() for t in TABLE['powershell types']], 'environment': list(TABLE['environment'])}), encoding='utf-8')
        output = subprocess.run(['pwsh', '-NoProfile', '-NonInteractive', '-File', str(HERE / 'read_powershell.ps1'), str(request)], capture_output=True, text=True, encoding='utf-8')
    if output.returncode:
        raise SystemExit('The PowerShell reader failed: ' + output.stdout + output.stderr)
    return json.loads(output.stdout)


def compiler_arguments(root, project, properties):
    output = subprocess.run(['dotnet', 'msbuild', project, '-restore', '-t:Compile', '-nologo', '-p:Configuration=Release', '-p:EnableWindowsTargeting=true',
                             '-p:SkipCompilerExecution=true', '-p:ProvideCommandLineArgs=true', '-p:NonExistentFile=__reader_missing__', '-p:BuildProjectReferences=false', '-getItem:CscCommandLineArgs', *properties],
                            cwd=root, capture_output=True, text=True)
    if output.returncode:
        return None, output.stdout + output.stderr
    return [item['Identity'] for item in json.loads(output.stdout)['Items']['CscCommandLineArgs']], None


def read_csharp(root, paths, sources):
    facts, units, compiled = [], [], set()
    with tempfile.TemporaryDirectory() as folder:
        stand_in = Path(folder, 'binding.cs')
        stand_in.write_text('namespace Roo70Fixture; public static class BuildBinding { public const string SourceCommit = "", AppLogSha256 = "", RedactorSha256 = "", MainWindowSha256 = ""; }',
                            encoding='utf-8')
        declared = {}
        for path in (p for p in paths if p.endswith('.cs')):
            for name in re.findall(r'\b(?:class|struct|record|interface|enum)\s+(\w+)', (root / path).read_text(encoding='utf-8-sig', errors='replace')):
                declared.setdefault(name, set()).add(path)
        template, _ = compiler_arguments(HERE.parents[1], 'tools/validation/OptimizerCore/OptimizerCore.csproj', [])
        for project in sorted(p for p in paths if p.endswith('.csproj')):
            if not project.startswith(SCOPE + PRODUCT):
                continue
            arguments, error = compiler_arguments(root, project, [f'-p:RooIndustriesBindingFile={stand_in}'])
            if arguments is None:
                facts.append(fact(project, 1, '', 'unreadable', 'MSBuild cannot give the compiler arguments for this project: ' + error[-400:]))
                continue
            directory = (root / project).parent
            files = {str((directory / a).resolve()) for a in arguments if not a.startswith('/')}
            report = {path: {'file': Path(path).relative_to(root).as_posix(), 'offset': 0} for path in files
                      if Path(path).is_relative_to(root) and Path(path).relative_to(root).as_posix() in sources and Path(path).relative_to(root).as_posix() not in compiled}
            compiled |= {item['file'] for item in report.values()}
            units.append({'args': arguments, 'dir': str(directory), 'report': report})
        loose = [s for s in sources if s not in compiled]
        for item in [{'file': s, 'line': 1} for s in loose]:
            path = str(root / item['file'])
            text = (root / item['file']).read_text(encoding='utf-8-sig', errors='replace')
            own = set(re.findall(r'\b(?:class|struct|record|interface|enum)\s+(\w+)', text))
            providers = sorted({str(root / f) for name in set(re.findall(r'\b([A-Z]\w+)\s*[.(<]', text)) - own for f in declared.get(name, ()) if f != item['file']})
            options = [a for a in template if a.startswith('/') and not a.startswith(('/target:', '/out:', '/refout:', '/embed', '/doc', '/sourcelink', '/warnaserror', '/nullable', '/analyzer'))]
            usings = [str((HERE / 'OptimizerCore' / a).resolve()) for a in template if a.endswith('GlobalUsings.g.cs')]
            units.append({'args': options + ['/target:library', path, *providers, *usings], 'dir': str(HERE / 'OptimizerCore'), 'report': {path: {'file': item['file'], 'offset': item['line'] - 1}},
                          'framework': [a for a in options if not a.startswith(('/reference', '/define', '/langversion'))] + ['/target:library', '/unsafe+', path, *providers]})
        request = Path(folder, 'request.json')
        request.write_text(json.dumps({'root': str(root), 'units': units, 'environment': list(TABLE['environment'])}), encoding='utf-8')
        output = subprocess.run(['dotnet', 'run', '--project', str(HERE / 'CallReader'), '-c', 'Release', '--', str(request)], capture_output=True, text=True, encoding='utf-8')
    if output.returncode:
        raise SystemExit('The C# reader failed: ' + output.stdout + output.stderr)
    found = json.loads(output.stdout)
    texts = {}
    for item in found:
        if item['file'] not in texts:
            texts[item['file']] = lines_of((root / item['file']).read_bytes().decode('utf-8-sig', 'replace'))
        lines = texts[item['file']]
        item['text'] = lines[item['line'] - 1] if item['line'] <= len(lines) else ''
    return facts + found


BASH_KINDS = {'File', 'CallExpr', 'BinaryCmd', 'Block', 'Subshell', 'IfClause', 'WhileClause', 'ForClause', 'WordIter', 'CStyleLoop', 'CaseClause', 'FuncDecl', 'ArithmCmd', 'TestClause',
              'DeclClause', 'LetClause', 'TimeClause', 'CoprocClause', 'Word', 'Lit', 'SglQuoted', 'DblQuoted', 'CmdSubst', 'ParamExp', 'ArithmExp', 'ProcSubst', 'ExtGlob', 'BraceExp',
              'ArrayExpr', 'BinaryArithm', 'UnaryArithm', 'ParenArithm', 'BinaryTest', 'UnaryTest', 'ParenTest'}


def bash_facts(relative, text, offset=0, lines=None):
    shfmt = os.environ.get('SHFMT', 'shfmt')
    output = subprocess.run([shfmt, '--to-json', '--filename', relative], input=text, capture_output=True, text=True, encoding='utf-8')
    if output.returncode:
        return [fact(relative, 1 + offset, '', 'unreadable', 'bash cannot read this: ' + output.stderr.strip()[:200])]
    tree = json.loads(output.stdout)
    lines = lines or lines_of(text)
    facts, functions, changed, calls, spans = [], {}, set(), [], []
    top = {id(stmt.get('Cmd')) for stmt in tree.get('Stmts') or []}
    data = text.encode('utf-8')

    def operator(node):
        if 'OpPos' in node:
            return data[node['OpPos']['Offset']:].split(None, 1)[0].decode('utf-8', 'replace')
        word = (node.get('Exp') or {}).get('Word')
        return data[node['Param']['End']['Offset']:word['Pos']['Offset']].decode('utf-8', 'replace') if word and node.get('Param') else ''

    def refuse(node, why):
        line = node['Pos']['Line'] + offset
        facts.append(fact(relative, line, lines[line - 1] if line <= len(lines) else '', 'unreadable', why))

    def variables(node):
        found, pending = False, [node]
        while pending and not found:
            item = pending.pop()
            if isinstance(item, list):
                pending += item
            elif isinstance(item, dict):
                found = item.get('Type') in ('CmdSubst', 'ProcSubst') or item.get('Type') == 'ParamExp' and (item.get('Param') or {}).get('Value') not in ('#', '?', '$', '!') \
                    or item.get('Type') == 'Lit' and not re.fullmatch(r'\d+|0[xX][\da-fA-F]+|\d+#[\w@]+|[@*]', item.get('Value', ''))
                pending += [v for k, v in item.items() if k not in ('Pos', 'End')]
        return found

    def word_text(word):
        out = ''
        for part in (word or {}).get('Parts', []):
            if part.get('Type') in ('Lit', 'SglQuoted'):
                out += part.get('Value', '')
            elif part.get('Type') == 'DblQuoted' and all(q.get('Type') == 'Lit' for q in part.get('Parts', [])):
                out += ''.join(q.get('Value', '') for q in part.get('Parts', []))
            else:
                return None
        return out

    named = lambda name: bool(re.fullmatch(r'[a-z_][a-z0-9_]*', name or '')) or name in TABLE['environment']
    pending = [(tree, True)]
    while pending:
        node, globbed = pending.pop()
        if isinstance(node, list):
            pending += [(n, globbed) for n in node]
            continue
        if not isinstance(node, dict):
            continue
        kind = node.get('Type')
        if kind is not None and kind not in BASH_KINDS:
            refuse(node, f'the check has no rule for the bash construct {kind}')
        if kind == 'FuncDecl':
            functions.setdefault(node['Name'].get('Value', ''), []).append((node['Pos']['Offset'], id(node) in top))
            spans.append((node['Name'].get('Value', ''), node['Pos']['Offset'], node['End']['Offset']))
        if kind == 'FuncDecl' and node['Name'].get('Value', '') in APPROVED['bash']:
            refuse(node, f'this defines a function named {node["Name"].get("Value")}, like a builtin the safe table approves, so it changes what that name runs')
        if kind == 'CallExpr':
            for assign in node.get('Assigns') or []:
                if not named((assign.get('Name') or {}).get('Value')):
                    refuse(assign, f'bash assigns {(assign.get("Name") or {}).get("Value")}, an upper-case name off the environment list; bash and the programs it starts read such names as settings')
            for word in (node.get('Args') or [])[1:]:
                if any(part.get('Type') == 'CmdSubst' or part.get('Type') == 'ParamExp' and (part.get('Param') or {}).get('Value') not in ('#', '?', '$', '!') for part in word.get('Parts', [])):
                    refuse(word, 'bash splits and globs this unquoted expansion, so its words can be options or wildcard paths')
        if kind == 'WordIter':
            for word in node.get('Items') or []:
                if any(part.get('Type') in ('CmdSubst', 'ParamExp') for part in word.get('Parts', [])):
                    refuse(word, 'bash splits and globs this unquoted expansion, so its words can be wildcard paths')
        if kind == 'ParamExp' and (node.get('Param') or {}).get('Value') in ('GITHUB_ENV', 'GITHUB_PATH'):
            refuse(node, f'this reaches {node["Param"]["Value"]}, a file whose lines set the environment or program search path of later workflow steps')
        if kind == 'DeclClause':
            variant = (node.get('Variant') or {}).get('Value', '')
            row = APPROVED['bash'].get(variant)
            for assign in node.get('Args') or []:
                text = word_text(assign.get('Value')) if assign.get('Naked') and not assign.get('Name') else None
                if assign.get('Name') and not named(assign['Name'].get('Value')):
                    refuse(assign, f'bash {variant} names {assign["Name"].get("Value")}, an upper-case name off the environment list')
                elif assign.get('Naked') and not assign.get('Name') and (text is None or not isinstance(row, dict) or text not in row.get('options', {})):
                    refuse(assign, f'bash {variant} is given an option or name its row does not list')
            if row is None:
                refuse(node, f'bash {variant} has no row in the safe table')
        if kind == 'CallExpr' and node.get('Args'):
            calls.append(node)
            first = node['Args'][0].get('Parts', [{}])
            if len(first) == 1 and first[0].get('Value') in ('unset', 'alias'):
                for word in node['Args'][1:]:
                    value = ''.join(p.get('Value', '') for p in word.get('Parts', []) if p.get('Type') == 'Lit') if all(p.get('Type') == 'Lit' for p in word.get('Parts', [])) else '*'
                    if not value.startswith('-'):
                        changed.add(value.split('=')[0])
        if kind in ('ArithmExp', 'ArithmCmd', 'LetClause', 'CStyleLoop') and variables(node) or kind == 'BinaryTest' and operator(node) in ('-eq', '-ne', '-lt', '-le', '-gt', '-ge') and variables([node.get('X'), node.get('Y')]) \
                or kind == 'UnaryTest' and operator(node) == '-v' or kind == 'ParamExp' and (variables([node.get('Index'), node.get('Slice')]) or operator(node) == '@' and 'P' in ''.join(p.get('Value', '') for p in (node['Exp'].get('Word') or {}).get('Parts', []))
                                                                                         or node.get('Excl') and not node.get('Names') and (node.get('Index') is None or variables(node.get('Index')))) \
                or kind == 'DeclClause' and (node.get('Variant', {}).get('Value') == 'nameref' or any(a.get('Naked') and re.fullmatch(r'[-+]\w*[in]\w*', ''.join(p.get('Value', '') for p in (a.get('Value') or {}).get('Parts', []))) for a in node.get('Args') or [])):
            refuse(node, 'bash evaluates this as arithmetic or a variable name, so a value in it can hold text that bash runs as code')
        if 'Index' in node and kind is None and variables(node.get('Index')):
            refuse(node, 'bash evaluates this array index as arithmetic, so a value in it can hold text that bash runs as code')
        if globbed and 'Parts' in node and kind not in ('DblQuoted', 'SglQuoted'):
            text = ''.join(part.get('Value', '') if part.get('Type') == 'Lit' else re.sub(r'[*?\[]', '', part.get('Value', '') or ''.join(q.get('Value', '') for q in part.get('Parts', []) if q.get('Type') == 'Lit')) if part.get('Type') in ('SglQuoted', 'DblQuoted') else '*' if part.get('Type') == 'ExtGlob' else 'x' for part in node['Parts'])
            if re.search(r'[*?\[][^/]*/', text):
                line = node['Pos']['Line'] + offset
                facts.append(fact(relative, line, lines[line - 1] if line <= len(lines) else '', 'call', 'glob:wildcard folder', None, language='bash'))
        pending += [(v, globbed and k not in ('Hdoc', 'Patterns') and kind not in ('ParamExp', 'TestClause', 'ArithmExp', 'ArithmCmd', 'LetClause', 'CStyleLoop')) for k, v in node.items() if k not in ('Pos', 'End')]

    def pieces(word):
        out = [[]]
        for part in word.get('Parts', []):
            kind = part.get('Type')
            value = [[part.get('Value', '')]] if kind in ('Lit', 'SglQuoted') else pieces(part) if kind == 'DblQuoted' else [[HOLE]]
            out = concat(out, value)
        return out[0] if len(out) == 1 else [HOLE]

    positional = lambda words: any(part.get('Type') == 'ParamExp' and re.fullmatch(r'[0-9@*]', (part.get('Param') or {}).get('Value', '')) for word in words for part in json_parts(word))
    launchers, before = set(), None
    while launchers != before:
        before = set(launchers)
        launchers |= {name for call in calls for name, start, end in spans if start <= call['Pos']['Offset'] < end and literal(pieces(call['Args'][0])) not in APPROVED['bash']
                      and (positional(call['Args'][:1]) or (literal(pieces(call['Args'][0])) or '') in {*TABLE['runners'], *launchers} and positional(call['Args'][1:]))}
    for call in calls:
        line = call['Pos']['Line'] + offset
        words = [pieces(word) for word in call['Args']]
        program = program_of(words[0]) if words[0] and all(p not in (HOLE, PATH) for p in words[0]) else None
        source = lines[line - 1] if line <= len(lines) else ''
        defined = functions.get(program, [])
        if program is None:
            facts.append(fact(relative, line, source, 'unreadable', 'bash runs a command built from values the check cannot read'))
        elif not any(top and at < call['Pos']['Offset'] for at, top in defined) or program in changed or '*' in changed:
            facts.append(fact(relative, line, source, 'command', program, [token_of(w) for w in words[1:]], shell='bash', language='bash', path=literal(words[0])))
        elif program in launchers:
            facts.append(fact(relative, line, source, 'unreadable', f'bash runs {program}, a function that starts a program from the arguments it is given'))
    return facts


def json_parts(node):
    pending, found = [node], []
    while pending:
        item = pending.pop()
        if isinstance(item, list):
            pending += item
        elif isinstance(item, dict):
            found.append(item)
            pending += [v for k, v in item.items() if k not in ('Pos', 'End')]
    return found


WORKFLOW_KEYS = {'workflow': {'name', 'run-name', 'on', 'permissions', 'concurrency', 'env', 'defaults', 'jobs'},
                 'job': {'name', 'permissions', 'needs', 'if', 'runs-on', 'environment', 'concurrency', 'outputs', 'env', 'defaults', 'steps', 'timeout-minutes', 'strategy', 'continue-on-error'},
                 'step': {'id', 'if', 'name', 'uses', 'run', 'working-directory', 'shell', 'with', 'env', 'continue-on-error', 'timeout-minutes'}, 'defaults': {'run'}, 'run': {'shell', 'working-directory'}}
SHELLS = ('bash', 'sh', 'pwsh', 'powershell', 'python', 'cmd')


def yaml_scalars(node):
    if isinstance(node, yaml.ScalarNode):
        return [node]
    if isinstance(node, yaml.SequenceNode):
        return [n for item in node.value for n in yaml_scalars(item)]
    if isinstance(node, yaml.MappingNode):
        return [n for key, value in node.value for n in yaml_scalars(value)]
    return []


def workflow_facts(relative, data, texts):
    source = data.decode('utf-8')
    lines = lines_of(source)
    try:
        document = yaml.compose(source)
    except yaml.YAMLError as error:
        return [fact(relative, 1, '', 'unreadable', f'YAML cannot read this workflow: {error}')]
    facts = []
    mapping = lambda node: {k.value: v for k, v in node.value} if isinstance(node, yaml.MappingNode) else {}
    jobs = mapping(document).get('jobs')
    if not isinstance(jobs, yaml.MappingNode) or any(not isinstance(job, yaml.MappingNode) for _, job in jobs.value):
        return [fact(relative, 1, '', 'unreadable', 'YAML cannot read this workflow: it has no jobs mapping the check can read')]
    for job in mapping(jobs).values():
        fields = mapping(job)
        if 'steps' in fields and (not isinstance(fields['steps'], yaml.SequenceNode) or any(not isinstance(step, yaml.MappingNode) for step in fields['steps'].value)):
            return [fact(relative, fields['steps'].start_mark.line + 1, '', 'unreadable', 'YAML cannot read this workflow: a job has steps the check cannot read')]
        runner = ' '.join(n.value for n in yaml_scalars(fields.get('runs-on')))
        default = mapping(mapping(fields.get('defaults')).get('run')).get('shell') or mapping(mapping(mapping(document).get('defaults')).get('run')).get('shell')
        steps = fields.get('steps').value if isinstance(fields.get('steps'), yaml.SequenceNode) else []
        defaults = [mapping(job).get('defaults'), mapping(mapping(job).get('defaults')).get('run')] + ([document, mapping(document).get('defaults'), mapping(mapping(document).get('defaults')).get('run')] if job is jobs.value[0][1] else [])
        for owner, known in [(job, WORKFLOW_KEYS['job'])] + [(step, WORKFLOW_KEYS['step']) for step in steps] + [(d, WORKFLOW_KEYS[k]) for d, k in zip(defaults, ['defaults', 'run', 'workflow', 'defaults', 'run'])]:
            for key, value in owner.value if isinstance(owner, yaml.MappingNode) else []:
                if key.value not in known:
                    facts.append(fact(relative, key.start_mark.line + 1, lines[key.start_mark.line], 'unreadable', f'the check has no rule for the workflow key {key.value}'))
                if key.value == 'env':
                    for name, _ in value.value if isinstance(value, yaml.MappingNode) else [(value, None)]:
                        if not isinstance(value, yaml.MappingNode) or name.value not in TABLE['environment']:
                            facts.append(fact(relative, name.start_mark.line + 1, lines[name.start_mark.line], 'unreadable', f'the workflow sets the environment variable {name.value}, which is not on the safe list of names'))
        for step in [fields] + [mapping(step) for step in steps]:
            if 'uses' in step:
                line = step['uses'].start_mark.line + 1
                given = [{'name': k, 'value': v.value if isinstance(v, yaml.ScalarNode) and '${{' not in v.value else {'unknown': True}} for k, v in mapping(step.get('with')).items()]
                facts.append(fact(relative, line, lines[line - 1], 'call', 'action:' + step['uses'].value.split('@')[0], given, language='workflow'))
        for step in steps:
            step = mapping(step)
            if 'run' not in step:
                continue
            node = step['run']
            offset = node.start_mark.line + (1 if node.style in ('|', '>') else 0)
            shell = (step.get('shell') or default).value if (step.get('shell') or default) else ('pwsh' if 'windows' in runner else 'bash')
            shell = shell if shell in SHELLS else repr(shell)
            matrix = mapping(mapping(fields.get('strategy')).get('matrix'))
            variants = [{}]
            if re.search(r'\$\{\{\s*matrix\.', node.value):
                rows = [mapping(row) for row in matrix['include'].value] if isinstance(matrix.get('include'), yaml.SequenceNode) else []
                variants = [{k: v.value for k, v in row.items() if isinstance(v, yaml.ScalarNode)} for row in rows] or [{}]
            for variant in variants:
                text = re.sub(r'\$\{\{\s*matrix\.([\w-]+)\s*\}\}', lambda m: variant.get(m.group(1), m.group(0)), node.value)
                for number, piece in enumerate(lines_of(text)):
                    if '${{' in piece:
                        facts.append(fact(relative, offset + 1 + number, lines[offset + number] if offset + number < len(lines) else '', 'unreadable', 'the workflow puts an expression into this run step before the shell reads it, so the check cannot read the command'))
                text = re.sub(r'\$\{\{.*?\}\}', 'GITHUB_EXPRESSION', text)
                if shell == 'cmd':
                    facts += tagged(cmd_script(relative, text, offset, lines), 'cmd')
                elif shell in ('bash', 'sh'):
                    facts += tagged(bash_facts(relative, text, offset, lines), 'bash')
                elif shell in ('pwsh', 'powershell'):
                    texts.append({'file': relative, 'line': offset + 1, 'source': text})
                elif shell == 'python':
                    facts += [dict(f, line=f['line'] + offset, text=lines[f['line'] + offset - 1]) for f in tagged(PythonReader(relative, text.encode('utf-8')).facts, 'python')]
                else:
                    facts.append(fact(relative, offset + 1, lines[offset], 'unreadable', f'the check has no reader for the {shell} shell'))
    return facts


def check(root):
    root = Path(root).resolve()
    failures = []
    if (root / '.git').exists():
        staged = git(root, 'ls-files', '-s', '-z').split('\0')
        failures += [f'{row.split(chr(9))[1]}: a tracked link lets a copy of the repo reach outside it' for row in staged if row.startswith('120000 ')]
        paths = sorted(row.split('\t', 1)[1] for row in staged if row and not row.startswith('120000 '))
    else:
        entries = [p for p in local_tree(root, links=True) if p.is_symlink() or p.is_file()]
        failures += [f'{p.relative_to(root).as_posix()}: a link lets a copy of the repo reach outside it' for p in entries if p.is_symlink()]
        paths = sorted(p.relative_to(root).as_posix() for p in entries if not p.is_symlink())
    PythonReader.root, PythonReader.tops = root, {}
    PythonReader.files = {p for p in paths if p.startswith(SCOPE + PRODUCT)}
    PythonReader.stems = {Path(p).stem for p in PythonReader.files if p.endswith('.py')} | {p.split('/')[-2] for p in PythonReader.files if p.endswith('/__init__.py')}
    PythonReader.methods = {n.name for p in PythonReader.files if p.endswith('.py') for n in methods_of(root / p)}
    projects = [f for p in paths if p.lower().endswith(PROJECTS) for f in tagged(msbuild_facts(p, (root / p).read_bytes(), set(paths)), 'msbuild')]
    findings = Classifier(paths, {'functions': {}, 'aliases': {}}).run(projects)
    allowed = {(e.get('file'), e.get('line')) for e in sum(lists(root), [])}
    if any((file, text.strip()) not in allowed for (file, _), (text, _) in findings.items()):
        failures.append('the check stopped before evaluating any project, because a project file runs something no list clears')
        return failures, findings, False
    facts, powershell, csharp, texts = [], [], [], []
    for relative in paths:
        if relative.lower().endswith(PROJECTS):
            continue
        if relative.startswith('.github/workflows/') and relative.endswith(('.yml', '.yaml')):
            facts += workflow_facts(relative, (root / relative).read_bytes(), texts)
            continue
        if not relative.startswith(SCOPE + PRODUCT):
            continue
        extension = relative.rsplit('.', 1)[-1].lower() if '.' in relative.rsplit('/', 1)[-1] else ''
        data = (root / relative).read_bytes()
        if b'\x00' in data and extension not in TABLE['data'] and not data.startswith((b'\xff\xfe', b'\xfe\xff')):
            failures.append(f'{relative}: this file holds NUL bytes and no byte order mark, so no reader reads it the way its shell does')
            continue
        if extension == 'py':
            facts += tagged(PythonReader(relative, data).facts, 'python')
        elif extension in ('ps1', 'psm1', 'psd1'):
            powershell.append(relative)
        elif extension == 'cs':
            csharp.append(relative)
        elif extension == 'sh':
            facts += tagged(bash_facts(relative, data.decode('utf-8')), 'bash')
        elif extension in ('cmd', 'bat'):
            facts += tagged(cmd_script(relative, data), 'cmd')
        elif extension not in TABLE['data']:
            failures.append(f'{relative}: no reader reads this file type, so the check cannot see what it runs')
    read = read_powershell(root, powershell, texts, [p for p in paths if p.lower().endswith(('.ps1', '.psm1')) and p not in powershell])
    facts += tagged(read['facts'], 'powershell')
    facts += tagged(read_csharp(root, paths, set(csharp)), 'csharp')
    workflow_lines = {}
    for item in facts:
        if item['file'].startswith('.github/workflows/'):
            lines = workflow_lines.setdefault(item['file'], lines_of((root / item['file']).read_text(encoding='utf-8')))
            item['text'] = lines[item['line'] - 1] if item['line'] <= len(lines) else ''
    classifier = Classifier(paths, read)
    includes = {}
    for item in facts:
        if item['kind'] != 'command' or item.get('language') != 'powershell':
            continue
        if not item['name'] and item.get('operator') in ('Dot', 'Ampersand'):
            for target in classifier.scripts(item['file'], pieces_of(item['pieces'])):
                includes.setdefault(item['file'], []).append((target, 'dot' if item['operator'] == 'Dot' else 'call', item['offset']))
        if (item['name'] or '').lower() in ('import-module', 'ipmo'):
            for element in item['args'] or []:
                for target in classifier.scripts(item['file'], pieces_of(element['pieces'])) if 'pieces' in element else []:
                    includes.setdefault(item['file'], []).append((target, 'module', item['offset']))
    classifier = Classifier(paths, read, {(f['file'], f['name']) for f in facts if f['kind'] == 'type' and f.get('language') == 'powershell'}, includes, powershell)
    findings.update(classifier.run([f for f in facts if f['kind'] != 'type']))
    return failures, findings, True


def lists(root):
    data = json.loads((root / ALLOWLIST).read_text(encoding='utf-8-sig')) if (root / ALLOWLIST).exists() else {}
    return data.get('reasoned exceptions', []), data.get('known', [])


def report(root, failures, findings, complete=True, cleared=None):
    reasoned, known = lists(root)
    failures += [f'{ALLOWLIST}: {e.get("file")} {e.get("line")!r} needs the reason it is safe, written for that line' for e in reasoned if not str(e.get('reason', '')).strip()]
    used = {'reasoned': set(), 'known': set()}
    for (file, number), (text, found) in sorted(findings.items()):
        messages = list(dict.fromkeys(m for m, _, _ in found))
        where = f'{file}:{number}: {"; ".join(messages)}: {(text or "").strip()[:160]}'
        if any(outcome == 'file' for _, outcome, _ in found):
            failures.append(f'{where}; no list can clear a file the check cannot read')
            continue
        hits = {}
        for name, entries in (('reasoned', reasoned), ('known', known)):
            hits[name] = next((i for i, e in enumerate(entries) if i not in used[name] and e.get('file') == file and e.get('line') == (text or '').strip()), None)
            if hits[name] is not None:
                used[name].add(hits[name])
        rows = ', '.join(sorted({row for _, _, row in found if row}))
        if hits['reasoned'] is not None:
            cleared is not None and cleared.append(f'{file}:{number}: cleared by a reasoned exception')
        elif any(outcome == 'reason' for _, outcome, _ in found):
            failures.append(f'{where}; no row of the safe table allows this, so only a reasoned exception in {ALLOWLIST} that is true of this line, or a fix (LocalTree.Entries, local_tree, TestFixtures), clears it')
        elif hits['known'] is not None and known[hits['known']].get('row') == rows:
            cleared is not None and cleared.append(f'{file}:{number}: cleared by the known list ({rows})')
        elif hits['known'] is not None:
            failures.append(f'{where}; its known entry names the row {known[hits["known"]].get("row")!r}, but the line matches {rows!r}')
        else:
            failures.append(f'{where}; list it in {ALLOWLIST} as known with the row {rows!r}, or give it a reasoned exception')
    if complete:
        failures += [f'{ALLOWLIST}: stale entry in {name}: {e.get("file")} {e.get("line")!r}' for name, entries in (('reasoned', reasoned), ('known', known))
                     for i, e in enumerate(entries) if i not in used[name]]
    return failures


def verify(root, cleared=None):
    failures, findings, complete = check(root)
    return report(Path(root).resolve(), failures, findings, complete, cleared)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, default=HERE.parents[1])
    arguments = parser.parse_args()
    cleared = []
    problems = verify(arguments.root, cleared)
    for line in cleared + problems:
        print(line)
    if not problems:
        print(f'Reparse walk check passed: {sum("reasoned" in c for c in cleared)} lines cleared by reasoned exceptions, {sum("known list" in c for c in cleared)} by the known list')
    raise SystemExit(bool(problems))
