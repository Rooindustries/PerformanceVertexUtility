import pathlib, shutil, subprocess, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}: {old[:60]!r}')
    path.write_text(text.replace(old, new), encoding='utf-8')


def trace():
    swap(policies, '    private void Progress() => Interlocked.Exchange(ref _progress, Now);\n',
         '    private void Progress() => Interlocked.Exchange(ref _progress, Now);\n'
         '    private void Trace(string what) { try { File.AppendAllText(Path.Combine(_store.Root, "trace.log"), DateTime.UtcNow.ToString("o") + " " + what + "\\n"); } catch (IOException) { } }\n')
    swap(policies, '                    Tick();\n                    failures = 0;',
         '                    Trace("tick-start");\n                    Tick();\n                    Trace("tick-end");\n                    failures = 0;')
    swap(policies, '        var enabled = rules.Where(pair => pair.Rule.Enabled).ToArray();\n        var processes = ProcessSnapshot.Take();\n',
         '        Trace("rules-read");\n        var enabled = rules.Where(pair => pair.Rule.Enabled).ToArray();\n        var processes = ProcessSnapshot.Take();\n        Trace("snapshot " + processes.Count);\n')
    swap(policies, '        CaptureRecords(enabled, processes);\n',
         '        Trace("maintained");\n        CaptureRecords(enabled, processes);\n        Trace("captured");\n')
    swap(policies, '        _hashAttempts++;\n', '        _hashAttempts++;\n        Trace("hash-check " + path);\n')
    swap(policies, '        hash = OperationFiles.HashFile(path, Progress);\n',
         '        Trace("hash-start");\n        hash = OperationFiles.HashFile(path, Progress);\n        Trace("hash-end");\n')
    swap(policies, '                instance.Status = "active";\n                done.Add(instance.Field!);\n',
         '                instance.Status = "active";\n                Trace("applied " + identity.ProcessId + " " + instance.Field);\n                done.Add(instance.Field!);\n')


if arm == 'main':
    subprocess.check_call(['git', 'checkout', 'fdb26845cc52183f1d27ee424f5446f6c564326e', '--', 'backend'])
    trace()
    shutil.copy('proof/Capture.ps1', 'backend/scripts/GovernorScenarios/Zz.Capture.ps1')

hit = '        if (_hashes.TryGetValue(key, out var hash)) return hash;\n'
if arm == 'fault-cache':
    swap(policies, hit, '        _hashes.Clear();\n' + hit)
if arm == 'fault-slowhit':
    swap(policies, hit, '        if (_hashes.TryGetValue(key, out var hash)) { OperationFiles.HashFile(path, Progress); return hash; }\n')
if arm == 'fault-gate':
    swap(policies, '        using var gate = paused ? null : Gate();\n', '        using var gate = Gate();\n')
