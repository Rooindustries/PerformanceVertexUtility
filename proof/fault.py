import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
sessions = pathlib.Path('backend/native/Optimizer.Core/ProtectedSessions.cs')
checks = pathlib.Path('tools/validation/ClientBoundary/LaunchProfileChecks.cs')
core = pathlib.Path('tools/validation/OptimizerCore/Program.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


def cut(path, start, end):
    text = path.read_text(encoding='utf-8')
    a, b = text.index(start), text.index(end)
    path.write_text(text[:a] + text[b:], encoding='utf-8')


save = 'ProtectedSessions.SaveFailure(Path.Combine(root, args[0] == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true;'
if arm.startswith('old-'):
    subprocess.check_call(['git', 'checkout', '1e43b77e6b318a9ae9fc993c4948b45a7280aaaf', '--', 'backend/native'])
    swap(core, ' StartRaceChecks.Run(Check);', '')
    pathlib.Path('tools/validation/OptimizerCore/StartRaceChecks.cs').unlink()
if arm in ('old-ended', 'old-lease'):
    cut(checks, '                    var emptyAcl = new RawAcl(', '                    var live = await OpenLauncher();')
if arm == 'old-lease':
    cut(checks, '                var failed = await App().PreviewGameSessionAsync', '                string GovernorLogText()')
if arm == 'fault-outside':
    swap(program, '    catch (Exception error)\n    {\n        try { ' + save + ' }\n        catch { }\n        throw;', '    catch\n    {\n        throw;')
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (root is not null) { try { ' + save.replace('args[0]', 'args.FirstOrDefault()') + ' } catch { } }\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'fault-race':
    swap(sessions, '            return !File.Exists(StatePath(root)) && Runnable(root, true, ended);', '            return Runnable(root, true, ended);')
if arm == 'fault-lease':
    swap(program, 'using var protectedRoot = OperationsFolder.LeaseFolder(root);', 'using var protectedRoot = OperationsFolder.LeaseContaining(root);')
if arm == 'fault-ended':
    swap(sessions, '        if (!File.Exists(Path.Combine(Path.GetFullPath(root), "worker-request.json"))) return false;',
         '        if (!File.Exists(Path.Combine(Path.GetFullPath(root), "worker-request.json")) || File.Exists(FailurePath(root)) || File.Exists(CancelPath(root))) return false;')
if arm == 'fault-alive':
    swap(sessions, '''    private static bool Alive(RunningProcess identity) =>
        ProcessSnapshot.Take().TryGetValue(identity.ProcessId, out var live) && live.CreationTimeFileTimeUtc == identity.CreationTimeFileTimeUtc;
''', '''    private static bool Alive(RunningProcess identity)
    {
        try { using var process = new ProcessTarget(identity.ProcessId); var actual = ReadIdentity(process); if (actual.CreationTimeFileTimeUtc != identity.CreationTimeFileTimeUtc) return false; identity.Verify(actual); return true; }
        catch (ProcessEndedException) { return false; }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { return false; }
    }
''')
swap(checks, '                    var older = await RemoveAll();\n', '                    var older = await RemoveAll();\n                    Console.WriteLine("olderRemoveAll " + (older.Output + older.Error).Replace("\\r", "").Replace("\\n", " "));\n')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
