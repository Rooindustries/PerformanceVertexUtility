import pathlib, subprocess, sys

arm = sys.argv[1]
old = '35d35e9469bf68cc61e94c296a72ccd9055c5af8'
claims = pathlib.Path('backend/native/Optimizer.Core/GovernorClaims.cs')
files = pathlib.Path('backend/native/Optimizer.Core/OperationFiles.cs')
sessions = pathlib.Path('backend/native/Optimizer.Core/ProtectedSessions.cs')
tasks = pathlib.Path('backend/native/Optimizer.Core/ScheduledTasks.cs')
uninstall = pathlib.Path('backend/scripts/Test-UninstallClosesApp.ps1')


def swap(path, before, after):
    text = path.read_text(encoding='utf-8')
    if text.count(before) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(before, after), encoding='utf-8')


paths = {
    'r5-claims': [claims.as_posix()],
    'r5-uninstall': [uninstall.as_posix()],
    'r5-share': [files.as_posix()],
    'r5-retry': ['backend/native', 'backend/scripts/Invoke-ProtectedGameSession.ps1', 'backend/scripts/OperationState.Common.ps1'],
}.get(arm)
if paths:
    subprocess.check_call(['git', 'checkout', old, '--', *paths])
if arm == 'fault-discard':
    swap(claims, '                if (!OperationFiles.WriteStarted<JsonElement>(path)) return null;\n                try { return JsonDocument.Parse(OperationFiles.ReadBytes<JsonElement>(path)); }',
         '                if (attempt > 0 || !OperationFiles.WriteStarted<JsonElement>(path)) return null;\n                try { OperationFiles.Read<JsonElement>(path); }')
if arm == 'fault-partial':
    swap(uninstall, "foreach($script in @(Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\\..\\tools\\release\\shipped-scripts.txt')|Where-Object {$_ -and -not $_.StartsWith('#')})){",
         "foreach($script in 'Invoke-ProtectedGameSession.ps1','BrandCompatibility.Common.ps1'){")
if arm == 'fault-share':
    swap(files, 'Complete(path, TimeSpan.FromSeconds(5), accept, ReadOnly, FileShare.Read | FileShare.Delete)', 'Complete(path, TimeSpan.FromSeconds(5), accept, ReadOnly, FileShare.ReadWrite | FileShare.Delete)')
if arm == 'fault-late':
    swap(sessions, 'if (request is not null && (!StartNamed(request, out var named) || named != start) || ', 'if (request is not null && !File.Exists(request) || ')
if arm == 'fault-stale':
    swap(sessions, ' => File.Exists(note) && (!StartNamed(note, out var ended) || !StartNamed(request, out var started) || ended == started);', ' => File.Exists(note);')
if arm == 'fault-naming':
    swap(tasks, '            if (start is not null && !(Get(task, "Xml") is string xml && xml.Contains(start, StringComparison.Ordinal))) return false;\n', '')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
