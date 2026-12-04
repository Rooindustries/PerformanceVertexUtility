from __future__ import annotations

from pathlib import Path
import re

CANONICAL = 'backend/native/ProcessGovernor/RooIndustriesFileReplace.cs'
COPIES = ('backend/scripts/BrandCompatibility.Common.ps1',)
ROOTS = ('backend/native', 'backend/scripts', 'docs/internal/frontend', 'LeanClientOptimizer.ps1', 'modules')
SKIP = re.compile(r'(^|/)(bin|obj|GovernorScenarios)/|/Test-[^/]*\.ps1$')
HELPER = 'public static class RooIndustriesFileReplace'
RUN = re.compile(r'\bRooIndustriesFileReplace\s*(?:\.|\]\s*::)\s*Run\s*\(')
WRAPPERS = {
    ('backend/native/Optimizer.Core/OperationFiles.cs', 'OperationFiles', 'Rename'),
    ('backend/native/ProcessGovernor/RooIndustriesProcessGovernor.cs', 'RooIndustriesProcessGovernor', 'Renamed'),
    ('backend/scripts/BrandCompatibility.Common.ps1', 'RooIndustriesTemporaryFile', 'Renamed'),
}
EXEMPT = {
    ('backend/native/Optimizer.Core/OperationFiles.cs', 'OperationFiles', 'Recover'): 'renames a finished temporary file onto a missing name, never over a file',
    ('backend/native/Optimizer.Core/FileLease.cs', 'FileLease', 'RenameToSibling'): 'renames onto a fresh sibling name, never over a file',
    ('backend/native/Optimizer.Core/ProcessPolicies.cs', 'GovernorLog', 'Write'): 'log rotation, not a saved file',
    ('backend/scripts/GovernorOwnership.Common.ps1', '', 'Write-RooIndustriesGovernorOwnershipLog'): 'log rotation, not a saved file',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/AppLog.cs', 'AppLog', 'Write'): 'log rotation, not a saved file',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/UpdateService.cs', 'UpdateService', 'DownloadCoreAsync'): 'a finished update download, unchanged on purpose',
    ('backend/scripts/Invoke-GovernorSetup.ps1', '', 'Save-SetupFileByMove'): 'ConstrainedLanguage setup, where no helper can load',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/BugRedactor.cs', 'BugRedactor', 'Redact'): 'text replace',
    ('backend/native/Optimizer.Core/FirmwareScript.cs', 'FirmwareScript', 'Layout'): 'text replace',
    ('backend/native/Optimizer.Core/RuntimeEnvironment.cs', 'RuntimeEnvironment', 'PowerShellLiteral'): 'text replace',
}
FILE_CALL = re.compile(r'(?:\bFile|\[\s*(?:System\s*\.\s*)?IO\s*\.\s*File\s*\])\s*(?:\.|::)\s*(Replace|Move)\s*\(', re.IGNORECASE)
MOVE_TO = re.compile(r'\.\s*MoveTo\s*\(', re.IGNORECASE)
REPLACE = re.compile(r'\.\s*Replace\s*\(', re.IGNORECASE)
NATIVE = re.compile(r'\b(?:MoveFile\w*|ReplaceFile\w*|NtSetInformationFile|ZwSetInformationFile)\s*\(', re.IGNORECASE)
SET_INFO = 'SetFileInformationByHandle'
ENTRY = re.compile(r'EntryPoint\s*=\s*"(SetFileInformationByHandle|MoveFile\w*|ReplaceFile\w*|NtSetInformationFile|ZwSetInformationFile)"[^\]]*\]\s*(?:\w+\s+)*?extern\s+\w+\s+(\w+)\s*\(', re.IGNORECASE)
NOT_RENAME = {'0', '4', '21', 'dispositioninfo', 'dispositioninfoex', 'basicinfo'}
ALIAS = re.compile(r'\busing\s+static\s+(?:global::)?System\.IO\.File\b|\busing\s+\w+\s*=\s*(?:global::)?System\.IO\.(?:File|FileInfo)\s*;|\[\s*(?:System\s*\.\s*)?IO\s*\.\s*File\s*\](?!\s*::)', re.IGNORECASE)
COMMAND = re.compile(r'(?<![\w$.-])(?:Move-Item|mv|mi|move)\b(?![-.(])[^\n;|]*', re.IGNORECASE)
FORCED = re.compile(r'(?<![\w-])(?:-fo(?:r(?:ce?)?)?\b|/y\b|@\w)', re.IGNORECASE)
LITERAL = re.compile(r'''^(?:\$?@?"|'|\$@")''')
KEYWORDS = {'if', 'for', 'foreach', 'while', 'switch', 'catch', 'using', 'lock', 'fixed', 'when', 'return', 'new', 'nameof', 'typeof', 'sizeof', 'default'}


def close(source: str, start: int) -> int:
    depth = 0
    for index in range(start, len(source)):
        if source[index] in '({[':
            depth += 1
        elif source[index] in ')}]':
            depth -= 1
            if depth == 0:
                return index
    return -1


def arguments(source: str, start: int) -> list[str]:
    end = close(source, start)
    parts, depth, current = [], 0, ''
    for character in source[start + 1:end]:
        depth += character in '([{'
        depth -= character in ')]}'
        if character == ',' and depth == 0:
            parts.append(current.strip())
            current = ''
        else:
            current += character
    return parts + ([current.strip()] if current.strip() else [])


CSHARP_TEXT = re.compile(r'//[^\n]*|/\*.*?\*/|@"(?:[^"]|"")*"|\$?"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)\'', re.DOTALL)
POWERSHELL_TEXT = re.compile(r'''@'\n.*?\n'@|@"\n.*?\n"@|<#.*?#>|#[^\n]*|'(?:[^']|'')*'|"(?:[^"`]|`.|"")*"''', re.DOTALL)


def blank(text: str) -> str:
    return re.sub(r'[^\n]', ' ', text)


def structure(source: str, csharp: bool) -> str:
    if csharp:
        return CSHARP_TEXT.sub(lambda match: blank(match.group(0)), source)
    return POWERSHELL_TEXT.sub(lambda match: match.group(0)[:3] + structure(match.group(0)[3:-3], True) + match.group(0)[-3:]
                               if match.group(0).startswith('@') else blank(match.group(0)), source)


def owner(source: str, shape: str, offset: int) -> tuple[str, str] | None:
    blocks, stack = [], []
    for index, character in enumerate(shape):
        if character == '{':
            stack.append(index)
        elif character == '}':
            if not stack:
                return None
            start = stack.pop()
            if start < offset < index:
                blocks.append(start)
    if stack:
        return None
    kind, method = '', ''
    for start in sorted(blocks, reverse=True):
        head = shape[max(shape.rfind(';', 0, start), shape.rfind('{', 0, start), shape.rfind('}', 0, start)) + 1:start]
        named = re.search(r'\b(?:class|struct|record|interface)\s+(\w+)', head)
        if named:
            kind = kind or named.group(1)
            continue
        function = re.search(r'\bfunction\s+([\w-]+)', head, re.IGNORECASE)
        member = re.search(r'(\w+)\s*(?:<[^<>()]*>)?\s*\([^()]*(?:\([^()]*\)[^()]*)*\)\s*(?:where\b[^{]*)?$', head.strip())
        if not method and function:
            method = function.group(1)
        elif not method and member and member.group(1).lower() not in KEYWORDS and not head.rstrip().endswith('=>'):
            method = member.group(1)
    if not method:
        statement = shape[max(shape.rfind(';', 0, offset), shape.rfind('{', 0, offset), shape.rfind('}', 0, offset)) + 1:offset]
        bodied = re.search(r'(\w+)\s*(?:<[^<>()]*>)?\s*\([^()]*\)\s*=>', statement)
        method = bodied.group(1) if bodied else ''
    return kind, method


def raw(source: str, shape: str, wrappers: set[str]) -> list[tuple[int, str]]:
    found = []
    for match in FILE_CALL.finditer(source):
        args = arguments(source, match.end() - 1)
        if match.group(1).lower() == 'replace' or len(args) >= 3 and args[2].lower() not in ('false', '$false'):
            found.append((match.start(), match.group(0)))
    for match in MOVE_TO.finditer(source):
        args = arguments(source, match.end() - 1)
        if len(args) >= 2 and args[1].lower() not in ('false', '$false'):
            found.append((match.start(), match.group(0)))
    for match in REPLACE.finditer(shape):
        before = shape[shape.rfind('\n', 0, match.start()) + 1:match.end()]
        if re.search(r'(?:\bFile|\]\s*)\s*(?:\.|::)\s*Replace\s*\($|\bRegex\s*\.\s*Replace\s*\($|\[regex\]\s*::\s*Replace\s*\($', before, re.IGNORECASE):
            continue
        args = arguments(source, match.end() - 1)
        if not args or LITERAL.match(args[0]) or any('=>' in arg for arg in args):
            continue
        found.append((match.start(), source[match.start():match.end()].strip()))
    found += [(match.start(), match.group(0)) for match in NATIVE.finditer(source) if not re.search(r'\bextern\s+\w+\s+$', source[:match.start()][-60:])]
    names = {SET_INFO.lower()} | {match.group(2).lower() for match in ENTRY.finditer(source) if match.group(1).lower() == SET_INFO.lower()}
    for match in re.finditer(r'\b(\w+)\s*\(', shape):
        if match.group(1).lower() not in names or re.search(r'\bextern\s+\w+\s+$', source[:match.start()][-60:]):
            continue
        args = arguments(source, match.end() - 1)
        if len(args) < 2 or args[1].lower() not in NOT_RENAME:
            found.append((match.start(), match.group(0)))
    for name in wrappers:
        for match in re.finditer(r'(?<![\w.])' + re.escape(name) + r'\b', source):
            if not re.search(r'\b(?:bool|void)\s+$', source[:match.start()][-40:]):
                found.append((match.start(), match.group(0)))
    found += [(match.start(), match.group(0)) for match in ALIAS.finditer(source)]
    for match in COMMAND.finditer(source):
        if FORCED.search(match.group(0)):
            found.append((match.start(), match.group(0).strip()))
    return found


def bypasses(relative: str, source: str, used: set | None = None) -> list[str]:
    source = source.replace('\r\n', '\n')
    if relative.endswith(('.ps1', '.psm1')):
        source = re.sub(r'`\n', ' ', source)
    shape = structure(source, relative.endswith('.cs'))
    runs = [(match.start(), close(source, match.end() - 1)) for match in RUN.finditer(source)]
    own = source.find(HELPER)
    if own >= 0:
        runs.append((own, close(source, source.index('{', own))))
    wrappers = {method for file, _, method in WRAPPERS if file == relative}
    failures = []
    for offset, text in raw(source, shape, wrappers):
        if any(start <= offset <= end for start, end in runs):
            continue
        line = source.count('\n', 0, offset) + 1
        where = owner(source, shape, offset)
        if where is None:
            failures.append(f'{relative}:{line} cannot be read for its methods, so its file replace is refused: {text}')
            continue
        key = (relative, *where)
        if key in EXEMPT or key in WRAPPERS:
            if used is not None:
                used.add(key)
            continue
        failures.append(f'{relative}:{line} replaces a file outside RooIndustriesFileReplace.Run in {where[0] or "script"}.{where[1] or "top level"}: {text}')
    return failures


def helper(source: str) -> str | None:
    source = source.replace('\r\n', '\n')
    start = source.find(HELPER)
    return None if start < 0 else source[start:close(source, source.index('{', start)) + 1]


def check(root: Path) -> list[str]:
    canonical = helper((root / CANONICAL).read_text(encoding='utf-8-sig'))
    if canonical is None:
        return [f'{CANONICAL} no longer defines RooIndustriesFileReplace']
    failures = [f'{copy} must carry the same RooIndustriesFileReplace as {CANONICAL}'
                for copy in COPIES if helper((root / copy).read_text(encoding='utf-8-sig')) != canonical]
    used: set = set()
    for base in ROOTS:
        path = root / base
        for file in [path] if path.is_file() else sorted(path.rglob('*')):
            relative = file.relative_to(root).as_posix()
            if file.suffix.lower() in {'.cs', '.ps1', '.psm1'} and not SKIP.search(relative):
                failures += bypasses(relative, file.read_text(encoding='utf-8-sig', errors='replace'), used)
    failures += [f'{file} no longer has {kind}.{method}, so its file replace exemption must go' for file, kind, method in sorted(set(EXEMPT) | WRAPPERS) if (file, kind, method) not in used]
    return failures


def negative_controls() -> dict[str, bool]:
    caught = {
        'File.Replace in any method': ('x.cs', 'class A { void Renamed() { File.Replace(a, b, null); } }'),
        'qualified File.Replace': ('x.cs', 'class A { void Save() { global::System.IO.File.Replace(a, b, null); } }'),
        'overwrite move': ('x.cs', 'class A { void Save() { File.Move(a,\n b, overwrite: true); } }'),
        'computed overwrite move': ('x.cs', 'class A { void Save() { File.Move(a, b, replace); } }'),
        'FileInfo overwrite move': ('x.cs', 'class A { void Save() { new FileInfo(a).MoveTo(b, true); } }'),
        'FileInfo replace': ('x.cs', 'class A { void Save() { var f = Pick(); f.Replace(target, backup); } }'),
        'File alias': ('x.cs', 'using F = System.IO.File;\nclass A { void Save() { F.Move(a, b); } }'),
        'static File import': ('x.cs', 'using static System.IO.File;\nclass A { }'),
        'MoveFileEx': ('x.cs', 'class A { void Save() { MoveFileExW(a, b, 1); } }'),
        'handle rename': ('x.cs', 'class A { void Save() { SetFileInformationByHandle(h, 22, buffer, size); } }'),
        'handle rename by variable kind': ('x.cs', 'class A { bool Go(int kind) { return SetFileInformationByHandle(h, kind, buffer, size); } }'),
        'renamed import': ('x.cs', 'class A {\n[DllImport("kernel32.dll", EntryPoint = "SetFileInformationByHandle", SetLastError = true)] private static extern bool Change(IntPtr h, int kind, IntPtr data, int size);\nvoid Save() { Change(h, 3, data, size); } }'),
        'wrapper called outside Run': ('backend/native/Optimizer.Core/OperationFiles.cs', 'public static class OperationFiles { static void Save() { Rename(h, t, 22, 3); } static bool Rename(SafeFileHandle f, string t, int kind, byte flags) { return true; } }'),
        'wrapper passed as a value': ('backend/native/Optimizer.Core/OperationFiles.cs', 'public static class OperationFiles { static void Save() { Func<bool> f = Rename; } static bool Rename() { return true; } }'),
        'PowerShell File.Replace': ('x.ps1', 'function Save-X { [IO.File]::Replace($a, $b, $null) }'),
        'PowerShell overwrite move': ('x.ps1', 'function Save-X { [System.IO.File]::Move($a,\n $b, $true) }'),
        'PowerShell File type as a value': ('x.ps1', 'function Save-X { $f = [IO.File]; $f::Replace($a, $b, $null) }'),
        'Move-Item -Force': ('x.ps1', 'function Save-X { Move-Item -LiteralPath $a -Destination $b -Force }'),
        'Move-Item -Fo': ('x.ps1', 'function Save-X { Move-Item $a $b -Fo }'),
        'continued Move-Item -Force': ('x.ps1', 'function Save-X {\n    Move-Item -LiteralPath $a `\n    -Destination $b `\n    -Force\n}'),
        'splatted Move-Item': ('x.ps1', 'function Save-X { Move-Item @moving }'),
        'mv -Force': ('x.ps1', 'function Save-X { mv -LiteralPath $a -Destination $b -Force }'),
        'cmd move /y': ('x.ps1', "function Save-X { cmd /c ('move /y ' + $a + ' ' + $b) }"),
        'exempt name in another class': ('backend/native/Optimizer.Core/OperationFiles.cs', 'class Other { static bool Recover() { File.Replace(a, b, null); return true; } }'),
    }
    controls = {label: bool(bypasses(file, text)) for label, (file, text) in caught.items()}
    passing = {
        'replace inside Run passes': ('x.cs', 'class A { void Save() { RooIndustriesFileReplace.Run(() => File.Replace(a, b, null)); } }'),
        'PowerShell replace inside Run passes': ('x.ps1', 'function Save-X { [RooIndustriesFileReplace]::Run({ [IO.File]::Replace($a, $b, $null) }) }'),
        'plain move passes': ('x.cs', 'class A { void Save() { File.Move(a, b); File.Move(a, b, false); } }'),
        'text and pattern replaces pass': ('x.cs', 'class A { string Clean(string t) { t = t.Replace("-", ""); return Pattern.Replace(t, m => m.Value) + Regex.Replace(t, "a", "b"); } }'),
        'basic and delete information passes': ('x.cs', 'class A { void Save() { SetFileInformationByHandle(h, 0, basic, 40); SetFileInformationByHandle(h, DispositionInfo, one, 1); } }'),
        'Move-Item without -Force passes': ('x.ps1', 'function Save-X { Move-Item -LiteralPath $a -Destination $b }'),
        'listed method passes': ('backend/native/Optimizer.Core/FileLease.cs', 'public sealed class FileLease { public void RenameToSibling(string name) { if (!SetRenameInformation(_handle, 3, buffer, size)) Fail(); } [DllImport("kernel32.dll", EntryPoint="SetFileInformationByHandle", SetLastError=true)] private static extern bool SetRenameInformation(SafeFileHandle handle, int kind, IntPtr data, int size); }'),
    }
    controls.update({label: not bypasses(file, text) for label, (file, text) in passing.items()})
    return controls
