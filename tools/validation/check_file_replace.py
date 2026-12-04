from __future__ import annotations

from pathlib import Path
import os
import re
import subprocess
import tempfile

CANONICAL = 'backend/native/ProcessGovernor/RooIndustriesFileReplace.cs'
COPIES = ('backend/scripts/BrandCompatibility.Common.ps1',)
ROOTS = ('backend/native', 'backend/scripts', 'docs/internal/frontend', 'LeanClientOptimizer.ps1', 'tools/scripts', 'tools/release')
TYPES = {'.ps1', '.psm1', '.iss', '.cmd', '.bat'}
SKIP = re.compile(r'(^|/)(bin|obj|GovernorScenarios)/|/Test-[^/]*\.ps1$')
BANS = 'backend/native/FileReplaceBans.props'
HELPER = 'public sealed class RooIndustriesFileReplace'
EXEMPT = {
    ('backend/scripts/BrandCompatibility.Common.ps1', 'static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);'): 'the handle rename of a PowerShell save, inside the helper',
    ('backend/scripts/GovernorOwnership.Common.ps1', "if((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -gt 262144){Move-Item -LiteralPath $path -Destination ($path+'.1') -Force}"): 'log rotation, not a saved file',
    ('backend/scripts/Invoke-GovernorSetup.ps1', '$env:RooIndustriesSetupMove=\'move /y "\'+$temporary+\'" "\'+$Path+\'"\''): 'ConstrainedLanguage setup, where no helper can load',
}
NATIVE = re.compile(r'^(?:MoveFile\w*|ReplaceFile\w*|SetFileInformationByHandle\w*|NtSetInformationFile|ZwSetInformationFile)$', re.IGNORECASE)
IMPORT = re.compile(r'\[\s*(?:System\s*\.\s*Runtime\s*\.\s*InteropServices\s*\.\s*)?(?:DllImport|LibraryImport)(?:Attribute)?\s*\(', re.IGNORECASE)
DECLARATION = re.compile(r'(?:\s*\[[^\]]*\])*[^(;{}\[]*?(\w+)\s*\(')
INNO_IMPORT = re.compile(r"\bexternal\s*'\s*(\w+)\s*@", re.IGNORECASE)
FILE_TYPE = r'(?:(?<![\w$])File\s*\.|(?i:\[\s*(?:System\s*\.\s*)?IO\s*\.\s*File\s*\]\s*::))\s*'
FILE_REPLACE = re.compile(FILE_TYPE + r'(?i:Replace)\b')
FILE_MOVE = re.compile(FILE_TYPE + r'(?i:Move)\b(\s*\()?')
MOVE_TO = re.compile(r'\.\s*MoveTo\b(\s*\()?', re.IGNORECASE)
REPLACE = re.compile(r'\.\s*Replace\s*\(', re.IGNORECASE)
CSHARP_ALIAS = re.compile(r'\busing\s+static\s+(?:global\s*::\s*)?System\s*\.\s*IO\s*\.\s*File(?:Info)?\b|\busing\s+\w+\s*=\s*(?:global\s*::\s*)?System\s*\.\s*IO\s*\.\s*File(?:Info)?\s*;')
TYPE_VALUE = re.compile(r'\[\s*(?:System\s*\.\s*)?IO\s*\.\s*File\s*\](?!\s*::)', re.IGNORECASE)
FILE_INFO = r'\[\s*(?:System\s*\.\s*)?IO\s*\.\s*FileInfo\s*\]'
TYPED = re.compile(FILE_INFO + r'\s*\$(\w+)', re.IGNORECASE)
VISIBLE_FILE = re.compile(r'^\(\s*(?:Get-Item|gi|Get-ChildItem|gci|ls|dir|New-Object\s+(?:-TypeName\s+)?(?:System\.)?IO\.FileInfo)\b|\|\s*(?:Get-Item|gi|Get-ChildItem|gci|ls|dir)\b[^|]*\)$|' + FILE_INFO, re.IGNORECASE)
COMMAND = re.compile(r'(?<![\w$.:\\/-])(?:Move-Item|mv|mi|move)(?![\w.:-])', re.IGNORECASE)
ALIAS = re.compile(r'(?<![\w$.-])(?:Set-Alias|New-Alias|sal|nal)(?![\w.-])|\balias\s*:', re.IGNORECASE)
CMD_AFTER = re.compile(r'(?:[&|(]|/[ck]\s)\s*@?move(?![\w.-])', re.IGNORECASE)
CMD_START = re.compile(r'^\s*@?move\s+[/"%$]', re.IGNORECASE | re.MULTILINE)
BATCH_MOVE = re.compile(r'(?:^|[&|(])\s*@?move(?![\w.-])', re.IGNORECASE | re.MULTILINE)
BATCH_REMARK = re.compile(r'^\s*(?:@?rem\b|::).*$', re.IGNORECASE | re.MULTILINE)
CSHARP_TEXT = re.compile(r'//[^\n]*|/\*.*?\*/|@"(?:[^"]|"")*"|\$?"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)\'', re.DOTALL)
CSHARP_COMMENT = re.compile(r'//[^\n]*|/\*.*?\*/', re.DOTALL)
POWERSHELL_TEXT = re.compile(r'''@'\n.*?\n'@|@"\n.*?\n"@|<#.*?#>|#[^\n]*|'(?:[^']|'')*'|"(?:[^"`]|`.|"")*"''', re.DOTALL)


def close(source: str, start: int) -> int:
    depth = 0
    for index in range(start, len(source)):
        if source[index] in '({[':
            depth += 1
        elif source[index] in ')}]':
            depth -= 1
            if depth == 0:
                return index
    return len(source) - 1


def arguments(source: str, start: int) -> list[str]:
    parts, depth, current = [], 0, ''
    for character in source[start + 1:close(source, start)]:
        depth += character in '([{'
        depth -= character in ')]}'
        if character == ',' and depth == 0:
            parts.append(current.strip())
            current = ''
        else:
            current += character
    return parts + ([current.strip()] if current.strip() else [])


def blank(text: str) -> str:
    return re.sub(r'[^\n]', ' ', text)


def powershell_shape(source: str) -> tuple[str, list[tuple[int, str]]]:
    strings = []

    def keep(match: re.Match) -> str:
        text = match.group(0)
        if text.startswith(('#', '<#')):
            return blank(text)
        strings.append((match.start(), text))
        if text.startswith('@'):
            return text[:3] + CSHARP_TEXT.sub(lambda inner: blank(inner.group(0)), text[3:-3]) + text[-3:]
        return text[0] + blank(text[1:-1]) + text[-1]
    return POWERSHELL_TEXT.sub(keep, source), strings


def receiver(shape: str, dot: int) -> str:
    index = dot
    while index > 0:
        if shape[index - 1] in ')]':
            depth, index = 0, index - 1
            while index > 0:
                depth += shape[index] in ')]'
                depth -= shape[index] in '(['
                if depth == 0:
                    break
                index -= 1
        elif re.match(r'[\w$:.?-]', shape[index - 1]):
            index -= 1
        else:
            break
    return shape[index:dot].strip()


def imports(source: str) -> list[tuple[int, str]]:
    found = []
    for match in IMPORT.finditer(source):
        end = close(source, match.start())
        declaration = DECLARATION.match(source, end + 1)
        entry = re.search(r'EntryPoint\s*=\s*\W*(\w+)', CSHARP_COMMENT.sub(' ', source[match.start():end + 1]))
        name = entry.group(1) if entry else declaration.group(1) if declaration else ''
        if not name or NATIVE.match(name):
            found.append((declaration.start(1) if declaration else match.start(), f'imports {name or "an unnamed function"}'))
    return found


def csharp_text(source: str, shape: str) -> list[tuple[int, str]]:
    found = [(match.start(), match.group(0)) for match in FILE_REPLACE.finditer(shape)]
    for match in FILE_MOVE.finditer(shape):
        if not match.group(1) or len(args := arguments(source, match.end() - 1)) >= 3 and args[2].lower() not in ('false', '$false'):
            found.append((match.start(), match.group(0)))
    for match in MOVE_TO.finditer(shape):
        if not match.group(1) or len(args := arguments(source, match.end() - 1)) >= 2 and args[1].lower() not in ('false', '$false'):
            found.append((match.start(), match.group(0)))
    return found + [(match.start(), match.group(0)) for match in CSHARP_ALIAS.finditer(shape)]


def powershell(source: str) -> list[tuple[int, str]]:
    shape, strings = powershell_shape(source)
    inside = [(start, start + len(text)) for start, text in strings]
    found = csharp_text(source, shape) + [(match.start(), match.group(0)) for match in TYPE_VALUE.finditer(shape)]
    typed = {name.lower() for name in TYPED.findall(shape)}
    for match in REPLACE.finditer(shape):
        args = arguments(source, match.end() - 1)
        if any(start < match.start() < end for start, end in inside):
            if args and not re.match(r'''^(?:\$?@?"|'|\$@")''', args[0]) and not any('=>' in arg for arg in args) \
                    and not re.search(r'\bRegex\s*\.\s*$', shape[max(0, match.start() - 20):match.start()]):
                found.append((match.start(), '.Replace('))
            continue
        owner = receiver(shape, match.start())
        if VISIBLE_FILE.search(owner) or owner.startswith('$') and owner[1:].lower() in typed or len(args) >= 2 and args[1].lower() == '$null':
            found.append((match.start(), owner + '.Replace('))
    code = shape
    for start, end in inside:
        code = code[:start] + blank(code[start:end]) + code[end:]
    found += [(match.start(), match.group(0)) for match in COMMAND.finditer(code)]
    found += [(match.start(), match.group(0)) for match in ALIAS.finditer(code)]
    for start, text in strings:
        content = text[1:-1] if text[0] in '\'"' else text[2:-2]
        found += [(start + 1 + match.start(), 'cmd move') for pattern in (CMD_AFTER, CMD_START) for match in pattern.finditer(content)]
    return found


def bypasses(relative: str, source: str, used: set | None = None) -> list[str]:
    source = source.replace('\r\n', '\n')
    suffix = Path(relative).suffix.lower()
    if suffix in ('.ps1', '.psm1'):
        found = powershell(source) + imports(source)
    elif suffix == '.iss':
        found = [(match.start(), 'imports ' + match.group(1)) for match in INNO_IMPORT.finditer(source) if NATIVE.match(match.group(1))]
        found += [(match.start(), 'cmd move') for match in CMD_AFTER.finditer(source)]
    else:
        found = [(match.start(), 'move') for match in BATCH_MOVE.finditer(BATCH_REMARK.sub(lambda line: blank(line.group(0)), source))]
    own = source.find(HELPER) if relative in (CANONICAL, *COPIES) else -1
    span = (own, close(source, source.index('{', own))) if own >= 0 else (-1, -1)
    lines = source.split('\n')
    failures = []
    for offset, text in sorted(set(found)):
        if span[0] <= offset <= span[1]:
            continue
        number = source.count('\n', 0, offset)
        key = (relative, lines[number].strip())
        if key in EXEMPT:
            if used is not None:
                used.add(key)
            continue
        failures.append(f'{relative}:{number + 1} swaps or moves a file outside RooIndustriesFileReplace: {text}')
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
            if file.suffix.lower() in TYPES and not SKIP.search(relative):
                failures += bypasses(relative, file.read_text(encoding='utf-8-sig', errors='replace'), used)
    failures += [f'{file} no longer has the exempt line {line!r}, so its exemption must go' for file, line in sorted(set(EXEMPT) - used)]
    return failures


COMPILED = {
    'File.Replace': 'class C { void M(string a, string b) { File.Replace(a, b, null); } }',
    'qualified File.Replace with the metadata flag': 'class C { void M(string a, string b) { global::System.IO.File.Replace(a, b, null, true); } }',
    'File.Move with overwrite': 'class C { void M(string a, string b, bool o) { File.Move(a,\n b, o); } }',
    'File.Move naming overwrite false': 'class C { void M(string a, string b) { File.Move(a, b, overwrite: false); } }',
    'FileInfo.Replace': 'class C { void M(FileInfo f, string b) { f.Replace(b, null); } }',
    'FileInfo.MoveTo with overwrite': 'class C { void M(string a, string b) { new FileInfo(a).MoveTo(b, true); } }',
    'File.Replace as a method group': 'class C { Action<string, string, string> swap = File.Replace; }',
    'FileInfo.Replace as a method group': 'class C { Func<string, string, FileInfo> M(FileInfo f) => f.Replace; }',
    'comments between tokens': 'class C { void M(string a, string b) { File /* x */ . // y\n Replace(a, b, null); } }',
    'File alias': 'using F = System.IO.File;\nclass C { void M(string a, string b) { F.Replace(a, b, null); } }',
    'static File import': 'using static System.IO.File;\nclass C { void M(string a, string b) { Replace(a, b, null); } }',
}
COMPILED_PASSING = 'class C { string M(string a, string b) { File.Move(a, b); new FileInfo(a).MoveTo(b); return a.Replace("x", "y"); } }'
IMPORTED = {
    'import by EntryPoint': 'class C { [DllImport("kernel32.dll", EntryPoint = "MoveFileExW", SetLastError = true)] static extern bool Go(string a, string b, int f); }',
    'import with a comment before EntryPoint': 'class C { [DllImport("kernel32.dll", /* x */ EntryPoint /* y */ = "SetFileInformationByHandle")] static extern bool Change(IntPtr h, int k, IntPtr d, int s); }',
    'import by name with a return attribute': 'class C { [DllImport("kernel32.dll")]\n[return: MarshalAs(UnmanagedType.Bool)]\nstatic extern bool ReplaceFileW(string a, string b, string c, int f, IntPtr x, IntPtr y); }',
    'LibraryImport': 'partial class C { [LibraryImport("kernel32.dll", EntryPoint = "MoveFileW", StringMarshalling = StringMarshalling.Utf16)] private static partial int Shift(string a, string b); }',
    'qualified attribute import': 'class C { [System.Runtime.InteropServices.DllImportAttribute("ntdll.dll")] static extern int NtSetInformationFile(IntPtr h); }',
    'import through global::': 'class C { [global::System.Runtime.InteropServices.DllImport("kernel32.dll", EntryPoint = "MoveFileExW")] static extern bool Go(string a, string b, int f); }',
    'import through a using alias of DllImportAttribute': 'using Native = System.Runtime.InteropServices.DllImportAttribute;\nclass C { [Native("kernel32.dll", EntryPoint = "MoveFileExW")] static extern bool Go(string a, string b, int f); }',
    'import as the second attribute in its list': 'class C { [System.Obsolete, System.Runtime.InteropServices.DllImport("kernel32.dll", EntryPoint = "MoveFileExW")] static extern bool Go(string a, string b, int f); }',
}
IMPORTED_PASSING = 'class C { [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetFileInformationByHandle(IntPtr h, byte[] i); }'
SCANNER = 'tools/validation/ImportScan/ImportScan.csproj'


def scan(root: Path, assemblies: list[str], every: bool = False) -> tuple[int, str]:
    result = subprocess.run([os.environ.get('DOTNET', 'dotnet'), 'run', '--project', str(root / SCANNER), '--configuration', 'Release', '--',
                             *(['--every'] if every else []), *assemblies], capture_output=True, text=True)
    return result.returncode, result.stdout + result.stderr


def compiled_controls(root: Path) -> dict[str, bool]:
    with tempfile.TemporaryDirectory(prefix='roo-industries-file-replace-') as work:
        folder = Path(work)
        (folder / 'Controls.csproj').write_text(
            '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net8.0</TargetFramework><ImplicitUsings>enable</ImplicitUsings>'
            '<OutputType>Library</OutputType><AllowUnsafeBlocks>true</AllowUnsafeBlocks><AssemblyName>Controls</AssemblyName></PropertyGroup>'
            f'<Import Project="{(root / BANS).resolve()}" /></Project>', encoding='utf-8')
        sources = [*COMPILED.values(), COMPILED_PASSING, *IMPORTED.values(), IMPORTED_PASSING]
        for index, text in enumerate(sources):
            text = text.replace('class C ', f'class C{index} ')
            (folder / f'Control{index}.cs').write_text(('using System.Runtime.InteropServices;\n' if index > len(COMPILED) else '') + text, encoding='utf-8')
        result = subprocess.run([os.environ.get('DOTNET', 'dotnet'), 'build', str(folder / 'Controls.csproj'), '-nologo', '-p:TreatWarningsAsErrors=false', '-o', str(folder / 'out')],
                                capture_output=True, text=True)
        output = result.stdout + result.stderr
        flagged = {int(number) for number in re.findall(r'Control(\d+)\.cs\(\d+,\d+\): (?:warning|error) RS0030', output)}
        compiled = 'error CS' not in output and ' error ' not in output.replace('error RS0030', '')
        controls = {f'compiled: {label}': compiled and index in flagged for index, label in enumerate(COMPILED)}
        controls['compiled: plain moves and text replaces pass'] = compiled and len(COMPILED) not in flagged
        _, read = scan(root, [str(folder / 'out' / 'Controls.dll')]) if compiled else (1, '')
        imported = {int(number) for number in re.findall(r': C(\d+)\.', read)}
        start = len(COMPILED) + 1
        controls.update({f'compiled: {label}': compiled and start + offset in imported for offset, label in enumerate(IMPORTED)})
        controls['compiled: other imports pass'] = compiled and 'assemblies read' in read and start + len(IMPORTED) not in imported
        return controls


def negative_controls(root: Path | None = None) -> dict[str, bool]:
    caught = {
        'import inside a PowerShell string': ('x.ps1', "Add-Type -MemberDefinition '[DllImport(\"kernel32.dll\", EntryPoint=\"MoveFileExW\")] public static extern bool Go(string a, string b, int f);' -Name N"),
        'import inside a double-quoted PowerShell string': ('x.ps1', 'Add-Type -MemberDefinition "[DllImport(""kernel32.dll"", EntryPoint=""MoveFileExW"")] public static extern bool Go(string a, string b, int f);" -Name N'),
        'Inno import': ('x.iss', "function Go(A, B: String; F: Cardinal): Boolean; external 'MoveFileExW@kernel32.dll stdcall';"),
        'PowerShell File.Replace': ('x.ps1', 'function Save-X { [IO.File]::Replace($a, $b, $null) }'),
        'PowerShell File.Replace with a comment between tokens': ('x.ps1', 'function Save-X { [System.IO.File] <# x #> ::Replace($a, $b, $null) }'),
        'PowerShell File.Replace as a method value': ('x.ps1', 'function Save-X { $swap = [IO.File]::Replace; $swap.Invoke($a, $b, $null) }'),
        'PowerShell overwrite move': ('x.ps1', 'function Save-X { [System.IO.File]::Move($a,\n $b, $true) }'),
        'PowerShell File type as a value': ('x.ps1', 'function Save-X { $f = [IO.File]; $f::Replace($a, $b, $null) }'),
        'PowerShell MoveTo with overwrite': ('x.ps1', 'function Save-X { $info.MoveTo($b, $true) }'),
        'Get-Item receiver Replace': ('x.ps1', 'function Save-X { (Get-Item -LiteralPath $a).Replace($b, $c) }'),
        'Get-Item at the end of a pipeline receiver Replace': ('x.ps1', 'function Save-X { ($a | Get-Item).Replace($b, $backup) }'),
        'gci at the end of a pipeline receiver Replace': ('x.ps1', 'function Save-X { ($a | Where-Object { $_ } | gci -Force).Replace($b, $backup) }'),
        'Get-ChildItem receiver Replace': ('x.ps1', 'function Save-X { (Get-ChildItem $a | Select-Object -First 1).Replace($b, $c) }'),
        'FileInfo cast receiver Replace': ('x.ps1', 'function Save-X { ([IO.FileInfo]$a).Replace($b, $c) }'),
        'FileInfo constructor receiver Replace': ('x.ps1', 'function Save-X { [System.IO.FileInfo]::new($a).Replace($b, $c) }'),
        'New-Object FileInfo receiver Replace': ('x.ps1', 'function Save-X { (New-Object System.IO.FileInfo $a).Replace($b, $c) }'),
        'typed FileInfo variable Replace': ('x.ps1', 'function Save-X { [IO.FileInfo]$info = $a\n $info.Replace($b, $c) }'),
        'Replace with a null backup': ('x.ps1', 'function Save-X { $x.Replace($b, $null) }'),
        'Move-Item without -Force': ('x.ps1', 'function Save-X { Move-Item -LiteralPath $a -Destination $b }'),
        'continued Move-Item': ('x.ps1', 'function Save-X {\n    Move-Item -LiteralPath $a `\n    -Destination $b `\n    -Force\n}'),
        'splatted Move-Item': ('x.ps1', 'function Save-X { Move-Item @moving }'),
        'mv': ('x.ps1', 'function Save-X { mv $a $b }'),
        'mv with a pipeline in a parenthesized destination': ('x.ps1', 'function Save-X { mv $a (Get-Item $b | Select-Object -ExpandProperty FullName) -Force }'),
        'Set-Alias': ('x.ps1', 'Set-Alias shift Move-Item\nfunction Save-X { shift $a $b }'),
        'New-Alias': ('x.ps1', 'New-Alias -Name shift -Value Rename-Item'),
        'alias drive': ('x.ps1', "Set-Item -Path alias:shift -Value 'Move-Item'"),
        'cmd move in a string': ('x.ps1', "function Save-X { cmd /c ('move /y ' + $a + ' ' + $b) }"),
        'cmd move after /c': ('x.ps1', 'function Save-X { & cmd.exe "/c move $a $b" }'),
        'batch move': ('x.cmd', '@echo off\r\nmove /y "%~1" "%~2"\r\n'),
        'batch move after &&': ('x.bat', 'cd /d %TEMP% && move a b\n'),
        'Inno cmd move': ('x.iss', "Exec('cmd.exe', '/c move /y a b', '', SW_HIDE, ewWaitUntilTerminated, Code);"),
        'embedded C# File.Replace': ('x.ps1', "Add-Type @'\npublic class A { void M() { System.IO.File.Replace(a, b, null); } }\n'@"),
        'embedded C# method group': ('x.ps1', "Add-Type @'\npublic class A { System.Action<string, string, string> swap = System.IO.File.Replace; }\n'@"),
        'embedded C# comment between tokens': ('x.ps1', "Add-Type @'\npublic class A { void M() { File /* x */ . Replace(a, b, null); } }\n'@"),
        'embedded C# FileInfo Replace': ('x.ps1', "Add-Type @'\npublic class A { void M(System.IO.FileInfo f) { f.Replace(b, null); } }\n'@"),
        'embedded C# alias': ('x.ps1', "Add-Type @'\nusing F = System.IO.File;\npublic class A { }\n'@"),
        'exemption covers only its exact line': ('backend/scripts/GovernorOwnership.Common.ps1', "function Write-RooIndustriesGovernorOwnershipLog { Move-Item -LiteralPath $path -Destination ($path+'.2') -Force }"),
    }
    controls = {label: bool(bypasses(file, text)) for label, (file, text) in caught.items()}
    passing = {
        'plain .NET and text work passes': ('x.ps1', "function Save-X { $t = $name.Replace('-', ''); $file.Replace('a', 'b'); [IO.File]::Move($a, $b); [IO.File]::Move($a, $b, $false); [IO.FileInfo]::new($a).Length; if ($x -is [IO.FileInfo]) { Write-Output 'Move the window' }; Rename-Item $a $b }"),
        'commented batch move passes': ('x.cmd', 'rem move /y a b\r\n:: move a b\r\necho done\r\n'),
        'exempt line passes': ('backend/scripts/GovernorOwnership.Common.ps1', "            if((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -gt 262144){Move-Item -LiteralPath $path -Destination ($path+'.1') -Force}"),
    }
    controls.update({label: not bypasses(file, text) for label, (file, text) in passing.items()})
    if root is not None:
        controls.update(compiled_controls(root))
    return controls
