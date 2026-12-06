import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
sessions = pathlib.Path('backend/native/Optimizer.Core/ProtectedSessions.cs')
engine = pathlib.Path('backend/native/Optimizer.Core/ProcessControlEngine.cs')
files = pathlib.Path('backend/native/Optimizer.Core/OperationFiles.cs')
cleanup = pathlib.Path('backend/native/Optimizer.Core/ApplicationCleanup.cs')
ownership = pathlib.Path('backend/scripts/GovernorOwnership.Common.ps1')
native = pathlib.Path('backend/native/Optimizer.Core/NativeFiles.cs')
state = pathlib.Path('backend/scripts/OperationState.Common.ps1')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


save = 'ProtectedSessions.SaveFailure(Path.Combine(root, args[0] == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true;'
if arm.startswith('old-'):
    subprocess.check_call(['git', 'checkout', '5894a3bb8c24adc22e7ff4826586c74e5a86db3a', '--', {'old-race': sessions.as_posix(), 'old-read': files.as_posix()}.get(arm, 'backend/native')])
if arm.startswith('old-') and arm != 'old-race':
    swap(files, '    public static bool Recover(', '    public static void Delete<T>(string path, string? keepAt = null) { if (keepAt is null) File.Delete(path); else File.Move(path, keepAt); }\n\n    public static bool Recover(')
if arm.startswith('old-') and arm != 'old-read':
    text = sessions.read_text(encoding='utf-8').replace('StatusSteps', 'Steps').replace('StatusStep(', 'Step(').replace('private static bool LauncherMayHave(', 'internal static bool LauncherMayHave(')
    sessions.write_text(text, encoding='utf-8')
    refusal = '        if (File.Exists(FailurePath(root))) throw new InvalidOperationException("This start already stopped before it changed anything.");\n'
    swap(sessions, refusal, refusal + '        Step("run");\n')
    run = '    public ProtectedSessionState Run(string previewPath, string reviewHash, string root, Action<string, string> startWatch, CancellationToken cancellation, TimeSpan? duration = null)\n'
    swap(sessions, run, '    public ProtectedSessionState Run(string previewPath, string reviewHash, string root, string? request, Action<string, string> startWatch, CancellationToken cancellation, TimeSpan? duration = null) => Run(previewPath, reviewHash, root, startWatch, cancellation, duration);\n' + run)
if arm == 'main-discovery':
    subprocess.check_call(['git', 'checkout', 'fdb26845', '--', 'backend', 'docs', 'tools'])
    for added in subprocess.check_output(['git', 'diff', '--name-only', '--diff-filter=A', 'fdb26845', 'HEAD', '--', 'backend', 'docs', 'tools']).decode().splitlines():
        pathlib.Path(added).unlink()
if arm == 'fault-outside':
    swap(program, '    catch (Exception error)\n    {\n        try { ' + save + ' }\n        catch { }\n        throw;', '    catch\n    {\n        throw;')
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (root is not null) { try { ' + save.replace('args[0]', 'args.FirstOrDefault()') + ' } catch { } }\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'fault-race':
    swap(sessions, '            Step("locked");\n            if (File.Exists(StatePath(root))) return false;\n', '            Step("locked");\n')
if arm == 'fault-lease':
    swap(program, 'using var protectedRoot = OperationsFolder.LeaseFolder(root);', 'using var protectedRoot = OperationsFolder.LeaseContaining(root);')
if arm == 'fault-ended':
    swap(sessions, '        if (!File.Exists(Path.Combine(Path.GetFullPath(root), "worker-request.json"))) return false;',
         '        if (!File.Exists(Path.Combine(Path.GetFullPath(root), "worker-request.json")) || File.Exists(FailurePath(root)) || File.Exists(CancelPath(root))) return false;')
if arm == 'fault-alive':
    swap(sessions, '    private static bool Alive(RunningProcess identity) => ProcessSnapshot.Running(identity);\n', '''    private static bool Alive(RunningProcess identity)
    {
        try { using var process = new ProcessTarget(identity.ProcessId); var actual = ReadIdentity(process); if (actual.CreationTimeFileTimeUtc != identity.CreationTimeFileTimeUtc) return false; identity.Verify(actual); return true; }
        catch (ProcessEndedException) { return false; }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { return false; }
    }
''')
if arm == 'fault-unmarked':
    swap(sessions, '            try { if (!File.Exists(EndedPath(root))) OperationFiles.Write(EndedPath(root), new { atUtc = DateTime.UtcNow }); }\n            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }\n', '')
if arm == 'fault-unrefused':
    swap(sessions, 'if (File.Exists(FailurePath(root)) || File.Exists(EndedPath(root)) || request is not null && !File.Exists(request)) throw', 'if (File.Exists(FailurePath(root)) || request is not null && !File.Exists(request)) throw')
if arm == 'fault-reused':
    swap(engine, '        if (!ProcessSnapshot.Running(journal.Preview.Identity)) return Expired();\n', '')
if arm == 'fault-publish':
    swap(files, '            FileStream? staged = null;\n', '')
    swap(files, 'catch (FileNotFoundException) when (attempt < 41 && accept is not null && ((staged = Complete(path, TimeSpan.FromSeconds(5), accept, ReadOnly, FileShare.ReadWrite | FileShare.Delete).FirstOrDefault()) is not null || File.Exists(path))) { if (staged is not null) return staged; }',
         'catch (FileNotFoundException) when (attempt < 41 && accept is not null && (Recover(path, TimeSpan.FromSeconds(5), accept) || File.Exists(path))) { }')
if arm == 'fault-delete':
    swap(cleanup, 'try { OperationFiles.Delete<ApplicationCleanupRegistrations>(path); }', 'try { File.Delete(path); }')
if arm == 'fault-gate':
    line = "function Write-RooIndustriesGovernorOwnershipLog([string]$Message) {\n    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'\n"
    swap(ownership, line, line + "    if(-not (Test-Path -LiteralPath $root)){return}\n")
if arm == 'fault-ps-delete':
    swap(state, '        if (Test-RooIndustriesOperationComplete $staged.FullName) { [IO.File]::Delete($staged.FullName) }\n', '')
if arm == 'fault-launcher':
    swap(sessions, 'when (ProcessFailures.Refused(error)) { return ProcessSnapshot.Running(launcher); }', 'when (ProcessFailures.Refused(error)) { return true; }')
if arm == 'fault-log-reader':
    swap(native, '0x2 | 0x4 | (forDelete ? Delete : 0) |', '0x2 | 0x4 | Delete |')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
