from __future__ import annotations

from pathlib import Path
import re

CANONICAL = 'backend/native/ProcessGovernor/RooIndustriesFileReplace.cs'
COPIES = ('backend/scripts/BrandCompatibility.Common.ps1',)
PRODUCT = ('backend/native', 'backend/scripts', 'docs/internal/frontend', 'modules', 'LeanClientOptimizer.ps1')
SKIP = re.compile(r'(^|/)(bin|obj|GovernorScenarios)/|/Test-[^/]*\.ps1$')
ALLOWED = {('backend/scripts/Invoke-GovernorSetup.ps1', 'move /y')}
RENAME_KINDS = {'3', '10', '22', '65', 'renameinfo', 'renameinfoex', 'kind'}
OWNERS = re.compile(r'RooIndustriesFileReplace(?:\s*\.\s*|\]::)Run\s*\(|\b(?:bool|void)\s+(?:Renamed|Rename|RenameToSibling)\s*\([^)]*\)\s*\{')
CALL = re.compile(r'\bFile\s*\.\s*(Replace|Move)\s*\(|\[(?:System\.)?IO\.File\]::(Replace|Move)\s*\(|\b(MoveFileExW?|MoveFileWithProgressW?|MoveFileTransactedW?|ReplaceFileW?)\s*\(|(?<!\bFile)(?<!\bRegex)(?<!::)\.\s*(MoveTo|Replace)\s*\(|\b(SetFileInformationByHandle|SetRenameInformation)\s*\(|(?<!bool )(?<!void )\b(Renamed|Rename)\s*\(', re.IGNORECASE)
APP = 'docs/internal/frontend/RooIndustries.OptimizationSuite.App/'
EXITS = re.compile(r'(?<![\w.])Exit\s*\(\s*\)|\.\s*Exit\s*\(\s*\)|\bEnvironment\s*\.\s*Exit\s*\(')
CLOSES = re.compile(r'\b(?:this|\w*Window)\s*\??\s*\.\s*Close\s*\(\s*\)|\b\w*AppWindow\s*\??\s*\.\s*Destroy\s*\(\s*\)')
BARE_CLOSE = re.compile(r'(?<![\w.])Close\s*\(\s*\)')
WINDOW_CLASS = re.compile(r'\bclass\s+\w+\s*:\s*(?:Microsoft\.UI\.Xaml\.)?Window\b')
EXIT_OWNER = re.compile(r'\bvoid\s+(?:ExitApp|CloseWindow)\s*\([^)]*\)\s*(?:=>[^;]*;|\{)')
FILE_INFOS = r'(?:GetFiles|EnumerateFiles|new\s+(?:System\.IO\.)?FileInfo)\b'
SHARING = re.compile(r'0x80070020|-2147024864|\bSharingViolation\b|HResult[^;\n]*?(?:\bis\s+32\b|==\s*32\b|-eq\s+32\b)', re.IGNORECASE)
MEMBER = re.compile(r'^\s*(?:(?:public|private|internal|protected|static|async|override|sealed)\s+)+[\w<>\[\]?,. ]+?\b(\w+)\s*(?:<[^>()]*>)?\s*\(|^\s*function\s+([\w-]+)', re.MULTILINE | re.IGNORECASE)
WAITS = {
    ('backend/native/Optimizer.Core/FirmwareWorkflow.cs', 'Lock'): 'names the BIOS operation lock as busy, no save',
    ('backend/native/Optimizer.Core/OperationFiles.cs', 'OpenShared'): 'retries a shared read, no save',
    ('backend/native/Optimizer.Core/ProtectedSessions.cs', 'CancelStart'): 'the worker lock is busy, no save',
    ('backend/native/Optimizer.Core/ProtectedSessions.cs', 'TryCommandLease'): 'the command lock is busy, no save',
    ('backend/native/Optimizer.Core/ProtectedSessions.cs', 'RecoveryLease'): 'waits for the recovery lock, no save',
    ('backend/native/Optimizer.Core/ProcessPolicies.cs', 'LockRules'): 'waits for the rule-change lock, no save',
    ('backend/native/Optimizer.Core/TimerControl.cs', 'ReadJson'): 'retries a shared read, no save',
    ('backend/scripts/OperationState.Common.ps1', 'Read-RooIndustriesOperationJson'): 'retries a shared read, no save',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/OptimizerService.LaunchProfiles.cs', 'HoldProfilesAsync'): 'waits for the launch settings lock, no save',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/LiveDataService.cs', 'TryOperationLease'): 'an operation lock is busy, no save',
    ('docs/internal/frontend/RooIndustries.OptimizationSuite.App/Services/LiveDataService.cs', 'ProcessApplyRunning'): 'a process rule apply holds its files, read waits, no save',
}
STARTUP_EXITS = {APP + 'Services/DataFolderGate.cs'}
COMMAND = re.compile(r'(?<![\w-])Move-Item\b[^\n]*?(?<![\w-])-Force\b|\bmove\s+/y\b', re.IGNORECASE)


def block(source: str, start: int) -> int:
    depth = 0
    for index in range(start, len(source)):
        if source[index] in '({':
            depth += 1
        elif source[index] in ')}':
            depth -= 1
            if depth == 0:
                return index
    return len(source)


def arguments(source: str, start: int) -> list[str]:
    end = block(source, start)
    parts, depth, current = [], 0, ''
    for character in source[start + 1:end]:
        if character in '([{':
            depth += 1
        elif character in ')]}':
            depth -= 1
        if character == ',' and depth == 0:
            parts.append(current.strip())
            current = ''
        else:
            current += character
    return parts + ([current.strip()] if current.strip() else [])


def helper(source: str) -> str | None:
    start = source.find('public static class RooIndustriesFileReplace')
    return None if start < 0 else source[start:block(source, source.index('{', start)) + 1]


def replaces(match: re.Match, source: str) -> bool:
    name = next(group for group in match.groups() if group).lower()
    args = arguments(source, match.end() - 1)
    if name == 'moveto':
        return len(args) >= 2 and args[1].lower() not in ('false', '$false')
    if name == 'replace' and not match.group(0).lower().startswith(('file', '[')):
        before = source[source.rfind('\n', 0, match.start()) + 1:match.start()]
        receiver = re.search(r'(\w+)\s*$', before)
        name = receiver.group(1) if receiver else None
        typed = name is not None and re.search(r'\bFileInfo\s+' + name + r'\b|\b' + name + r'\s*(?:=|\bin\b)[^;{]*?' + FILE_INFOS, source)
        return len(args) >= 2 and (bool(typed) or re.search(FILE_INFOS, before) is not None or args[1].lower() in ('null', '$null'))
    if name in ('replace', 'movefileex', 'movefileexw', 'movefilewithprogress', 'movefilewithprogressw', 'movefiletransacted', 'movefiletransactedw', 'replacefile', 'replacefilew', 'renamed'):
        return True
    if name == 'move':
        return len(args) >= 3 and args[2].lower() not in ('false', '$false')
    if name == 'rename':
        return not args or args[-1] not in ('0', '(byte)0')
    return len(args) > 1 and args[1].lower() in RENAME_KINDS


def bypasses(relative: str, source: str) -> list[str]:
    source = source.replace('\r\n', '\n')
    if relative.endswith(('.ps1', '.psm1')):
        source = re.sub(r'`\n', ' ', source)
    spans = [(match.start(), block(source, match.end() - 1)) for match in OWNERS.finditer(source)]
    own = source.find('public static class RooIndustriesFileReplace')
    if own >= 0:
        spans.append((own, block(source, source.index('{', own))))
    found = [match for match in CALL.finditer(source) if replaces(match, source)] + list(COMMAND.finditer(source))
    failures = []
    for match in found:
        text = re.sub(r'\s+', ' ', match.group(0)).lower()
        if (relative, text) in ALLOWED or any(start <= match.start() <= end for start, end in spans):
            continue
        line = source.count('\n', 0, match.start()) + 1
        failures.append(f'{relative}:{line} replaces a file without RooIndustriesFileReplace: {match.group(0)}')
    return failures


def exits(relative: str, source: str) -> list[str]:
    if not relative.startswith(APP) or relative in STARTUP_EXITS:
        return []
    spans = [(owner.start(), owner.end() if owner.group(0).endswith(';') else block(source, owner.end() - 1)) for owner in EXIT_OWNER.finditer(source)]
    found = list(EXITS.finditer(source)) + list(CLOSES.finditer(source))
    if WINDOW_CLASS.search(source):
        found += BARE_CLOSE.finditer(source)
    return [f'{relative}:{source.count(chr(10), 0, match.start()) + 1} exits the app or closes a window without App.ExitApp or App.CloseWindow: {match.group(0)}'
            for match in found if not any(start <= match.start() <= end for start, end in spans)]


def waits(relative: str, source: str) -> list[str]:
    if relative == CANONICAL:
        return []
    own = source.find('public static class RooIndustriesFileReplace')
    span = (own, block(source, source.index('{', own))) if own >= 0 else (-1, -1)
    failures = []
    for match in SHARING.finditer(source):
        line_start = source.rfind('\n', 0, match.start()) + 1
        if span[0] <= match.start() <= span[1] or re.match(r'\s*private\s+const\b', source[line_start:match.start()]):
            continue
        members = [member for member in MEMBER.finditer(source, 0, match.start())]
        member = next((name for name in members[-1].groups() if name), '') if members else ''
        if (relative, member) not in WAITS:
            line = source.count('\n', 0, match.start()) + 1
            failures.append(f'{relative}:{line} handles another program holding a file outside RooIndustriesFileReplace ({member}): {match.group(0)}')
    return failures


def check(root: Path) -> list[str]:
    failures = []
    canonical = helper((root / CANONICAL).read_text(encoding='utf-8-sig'))
    if canonical is None:
        return [f'{CANONICAL} no longer defines RooIndustriesFileReplace']
    for copy in COPIES:
        if helper((root / copy).read_text(encoding='utf-8-sig').replace('\r\n', '\n')) != canonical:
            failures.append(f'{copy} must carry the same RooIndustriesFileReplace as {CANONICAL}')
    for base in PRODUCT:
        path = root / base
        for file in [path] if path.is_file() else sorted(path.rglob('*')):
            relative = file.relative_to(root).as_posix()
            if file.suffix.lower() in {'.cs', '.ps1', '.psm1'} and not SKIP.search(relative):
                text = file.read_text(encoding='utf-8-sig', errors='replace')
                failures.extend(bypasses(relative, text) + exits(relative, text) + waits(relative, text.replace('\r\n', '\n')))
    return failures


def negative_controls() -> dict[str, bool]:
    caught = {
        'overwrite move': 'File.Move(a, b, overwrite: true);',
        'multiline overwrite move': 'File.Move(source,\n    target, overwrite: true);',
        'computed overwrite move': 'File.Move(source, target, replace);',
        'spaced File.Replace': 'if (x) File.Replace (a, b, null);',
        'handle rename call': 'published = Renamed(stream);',
        'raw handle rename': 'SetFileInformationByHandle(handle, 22, rename, rename.Length);',
        'raw rename by constant': 'SetFileInformationByHandle(file, RenameInfo, buffer, size);',
        'MoveFileEx': 'MoveFileEx(a, b, 1);',
        'Move-Item -Force': 'Move-Item -LiteralPath $a -Destination $b -Force',
        'multiline Move-Item -Force': 'Move-Item -LiteralPath $a `\n    -Destination $b `\n    -Force',
        'nested destination Move-Item -Force': "Move-Item -LiteralPath $a -Destination (Join-Path $b ('x' + $c)) -Force",
        'PowerShell File.Replace': '[IO.File]::Replace($a, $b, $null)',
        'PowerShell overwrite move': '[System.IO.File]::Move($a,\n $b, $true)',
        'FileInfo overwrite move': 'new FileInfo(FilePath).MoveTo(FilePath + ".old", overwrite: true);',
        'FileInfo replace': 'var file = new FileInfo(source);\nfile.Replace(target, backup);',
        'inline FileInfo replace': 'new FileInfo(source).Replace(target, null);',
        'ReplaceFile': 'ReplaceFileW(target, source, null, 0, IntPtr.Zero, IntPtr.Zero);',
        'listed FileInfo replace': 'directory.GetFiles()[0].Replace(target, backup);',
        'iterated FileInfo replace': 'foreach (var file in directory.EnumerateFiles())\n    file.Replace(target, backup);',
    }
    controls = {label: bool(bypasses('x.ps1' if 'Move-Item' in label or 'PowerShell' in label else 'x.cs', text)) for label, text in caught.items()}
    controls['replace inside the helper passes'] = not bypasses('x.cs', 'RooIndustriesFileReplace.Run(t, () => File.Replace(a, b, null));')
    controls['plain move passes'] = not bypasses('x.cs', 'File.Move(path, archive);')
    controls['string and regex replace pass'] = not bypasses('x.cs', 'var name = text.Replace("-", "");\ntext = pattern.Replace(text, replacement);')
    controls['exit without the settings drain'] = bool(exits(APP + 'Services/X.cs', 'Application.Current.Exit();'))
    controls['bare exit without the settings drain'] = bool(exits(APP + 'App.xaml.cs', 'if (x) { Exit(); return; }'))
    controls['exit through App passes'] = not exits(APP + 'App.xaml.cs', 'public static void ExitApp() => Current.Exit();')
    controls['close through App passes'] = not exits(APP + 'App.xaml.cs', 'public static void CloseWindow(Window? window) => window?.Close();')
    controls['window closed directly'] = bool(exits(APP + 'Services/X.cs', 'App.MainWindow?.Close();'))
    controls['window closes itself'] = bool(exits(APP + 'MainWindow.xaml.cs', 'public sealed partial class MainWindow : Window\n{\n    void Done() { Close(); }\n}'))
    controls['app window destroyed'] = bool(exits(APP + 'MainWindow.xaml.cs', 'AppWindow.Destroy();'))
    controls['stream close passes'] = not exits(APP + 'Services/HostOutput.cs', 'class HostOutput\n{\n    void Done() { input.Close(); }\n}')
    controls['save retry outside the helper'] = bool(waits('x.cs', 'private static void Save()\n{\n    catch (IOException error) when (error.HResult == unchecked((int)0x80070020)) { Thread.Sleep(25); }\n}'))
    controls['PowerShell save retry outside the helper'] = bool(waits('x.ps1', 'function Save-X {\n    if (($failure.HResult -band 0xffff) -eq 32) { Start-Sleep 1 }\n}'))
    controls['listed lock wait passes'] = not waits('backend/native/Optimizer.Core/ProcessPolicies.cs', 'private FileStream LockRules()\n{\n    catch (IOException error) when (error.HResult is SharingViolation) { }\n}')
    controls['non-replacing handle rename passes'] = not bypasses('x.cs', 'if (complete && Rename(file, full, RenameInfo, 0)) return true;')
    return controls
