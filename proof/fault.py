import pathlib, subprocess, sys

arm = sys.argv[1]
old = '2461c8c788526c609bbb34eb94ed7d7681a9fe25'
r7 = '56d65a4f9bb7bb65d36d71c7ce54e14198c3e2eb'
sessions = pathlib.Path('backend/native/Optimizer.Core/ProtectedSessions.cs')
tasks = pathlib.Path('backend/native/Optimizer.Core/ScheduledTasks.cs')
races = pathlib.Path('tools/validation/OptimizerCore/StartRaceChecks.cs')


def swap(path, before, after):
    text = path.read_text(encoding='utf-8')
    if text.count(before) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(before, after), encoding='utf-8')


if arm == 'r6-old':
    subprocess.check_call(['git', 'checkout', old, '--', sessions.as_posix(), tasks.as_posix()])
    swap(sessions, '            if (File.Exists(StatePath(root)) || !File.Exists(request)) return false;\n            if (!Ended() && Runnable(root, false, false)) return true;\n            StartNamed(request, out var start);',
         '            if (File.Exists(StatePath(root)) || !File.Exists(request)) return false;\n            Step("named");\n            if (!Ended() && Runnable(root, false, false)) return true;\n            Step("ended");\n            StartNamed(request, out var start);')
    swap(sessions, '        var current = ScheduledTasks.CanRunElseRemove(StartTaskName(root), remove, ended, start);\n',
         '        var current = ScheduledTasks.CanRunElseRemove(StartTaskName(root), remove, ended, start);\n        Step("tasks");\n')
    swap(sessions, '        if (request is not null && (!StartNamed(request, out var named) || named != start) || Ends(FailurePath(root), request ?? RequestPath(root)) || Ends(EndedPath(root), request ?? RequestPath(root)))',
         '        var refused = request is not null && (!StartNamed(request, out var named) || named != start);\n        Step("checked");\n        if (refused || Ends(FailurePath(root), request ?? RequestPath(root)) || Ends(EndedPath(root), request ?? RequestPath(root)))')
    swap(sessions, '    private static void Step(string step)', '    internal static void Step(string step)')
    swap(tasks, '            if (!remove) return false;\n            try { Call(folder, "DeleteTask", name, 0); }',
         '            if (!remove) return false;\n            ProtectedSessions.Step("deleting");\n            try { Call(folder, "DeleteTask", name, 0); }')
if arm == 'r7-old':
    subprocess.check_call(['git', 'checkout', r7, '--', sessions.as_posix()])
    swap(sessions, '            using var lease = RecoveryLease(Path.Combine(Path.GetFullPath(root), "worker"));\n            ScheduledTasks',
         '            using var lease = RecoveryLease(Path.Combine(Path.GetFullPath(root), "worker"));\n            Step("removal");\n            ScheduledTasks')
if arm == 'fault-no-wait':
    swap(sessions, 'using var lease = RecoveryLease(Path.Combine(root, "worker"), StatePath(root));', 'using var lease = OperationFiles.Lock(Path.Combine(root, "worker"));')
if arm == 'fault-unnamed':
    swap(tasks, 'xml is not null && NamedStart.IsMatch(xml)', 'xml is not null && NamedStart.IsMatch("")')
if arm in ('r6-old', 'fault-unlocked'):
    swap(races, 'Path.Combine(root, "worker.lock"), FileMode.OpenOrCreate', 'Path.Combine(root, "unlocked.lock"), FileMode.OpenOrCreate')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
