import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
sessions = pathlib.Path('backend/native/Optimizer.Core/ProtectedSessions.cs')
tasks = pathlib.Path('backend/native/Optimizer.Core/ScheduledTasks.cs')
files = pathlib.Path('backend/native/Optimizer.Core/OperationFiles.cs')
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
checks = pathlib.Path('tools/validation/ClientBoundary/LaunchProfileChecks.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


def cut(path, start, end):
    text = path.read_text(encoding='utf-8')
    a, b = text.index(start), text.index(end)
    path.write_text(text[:a] + text[b:], encoding='utf-8')


if arm.startswith('old-'):
    subprocess.check_call(['git', 'checkout', 'e1bd32a8', '--', 'backend/native'])
if arm in ('old-task', 'old-games'):
    cut(checks, '                var bare = Path.Combine(root, "bare");', '                var openParent = Path.Combine(operations, "open-"')
if arm == 'old-games':
    cut(checks, '                var exited = await App()', '                var raceReview = await App()')
if arm == 'fault-refused':
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (!recorded && root is not null) OperationFiles.Write(Path.Combine(root, "worker-error.json"), new { error = error.Message });\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'gov-fault-caller':
    text = policies.read_text(encoding='utf-8')
    a = text.index('            var folder = Path.Combine(policyRoot, "logs");\n')
    b = text.index('        catch (IOException) { }', a)
    policies.write_text(text[:a] + '            var path = Path.Combine(policyRoot, "logs", "governor.log");\n            Directory.CreateDirectory(Path.GetDirectoryName(path)!);\n            File.AppendAllText(path, DateTime.UtcNow.ToString("o") + " " + message + Environment.NewLine);\n        }\n' + text[b:], encoding='utf-8')
    swap(program, '        GovernorLog.Write(store.Root, ', '        if (PolicyRootSecurity.WriterOf(Path.Combine(store.Root, "logs")) is not null) return;\n        GovernorLog.Write(store.Root, ')
if arm == 'fault-lease-games':
    swap(sessions, '                        using var folderLease = OperationsFolder.LeaseFolder(folder);\n', '')
if arm == 'fault-secure':
    swap(program, '        var store = new ProcessPolicyStore(ProcessPolicyStore.RootFor(request));\n',
         '        var store = new ProcessPolicyStore(ProcessPolicyStore.RootFor(request));\n        if (!Directory.Exists(store.Root)) store.Secure();\n')
if arm == 'fault-keep-task':
    swap(tasks, '            try { Call(folder, "DeleteTask", name, 0); }\n            catch (Exception error) when (error is COMException or UnauthorizedAccessException) { }\n', '')
if arm == 'fault-delete':
    swap(tasks, '            try { Call(folder, "DeleteTask", name, 0); }\n            catch (Exception error) when (error is COMException or UnauthorizedAccessException) { }\n', '            Call(folder, "DeleteTask", name, 0);\n')
if arm == 'fault-temp':
    swap(files, 'private bool held = true, published;', 'private bool held = true, finished, published;')
    swap(files, '            if (!Ours()) throw new IOException("Another program replaced the temporary file " + name + ". It was left as it is.");\n',
         '            if (!Ours()) throw new IOException("Another program replaced the temporary file " + name + ". It was left as it is.");\n            finished = true;\n')
    swap(files, 'if (published) return;', 'if (published || finished && !File.Exists(target)) return;')
swap(checks, '                    var older = await RemoveAll();\n', '                    var older = await RemoveAll();\n                    Console.WriteLine("olderRemoveAll " + (older.Output + older.Error).Replace("\\r", "").Replace("\\n", " "));\n')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
