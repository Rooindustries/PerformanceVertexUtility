import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
log = pathlib.Path('backend/native/Optimizer.Core/GovernorLog.cs')
native = pathlib.Path('backend/native/Optimizer.Core/NativeFiles.cs')
ownership = pathlib.Path('backend/scripts/GovernorOwnership.Common.ps1')


def swap(path, before, after):
    text = path.read_text(encoding='utf-8')
    if text.count(before) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(before, after), encoding='utf-8')


save = 'ProtectedSessions.SaveFailure(Path.Combine(root, args[0] == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString(), startId }); recorded = true;'
if arm == 'fault-outside':
    swap(program, '    catch (Exception error)\n    {\n        try { ' + save + ' }\n        catch { }\n        throw;', '    catch\n    {\n        throw;')
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (root is not null) { try { ' + save.replace('args[0]', 'args.FirstOrDefault()') + ' } catch { } }\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'gov-fault-caller':
    swap(log, '            using var parent = NativeFiles.PinDirectory(policyRoot);\n            if (!PolicyRootSecurity.AdministratorOnlyEntry(parent, policyRoot, true)) return;\n            Directory.CreateDirectory(folder);\n            using var pinned = NativeFiles.PinDirectory(folder);\n            if (!PolicyRootSecurity.AdministratorOnlyEntry(pinned, folder, true)) return;\n',
         '            Directory.CreateDirectory(folder);\n')
    swap(log, '                    using var log = Open(path);\n                    if (log is null) return;\n',
         '                    using var log = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read | FileShare.Delete);\n')
    swap(program, '        GovernorLog.Write(store.Root, ', '        if (PolicyRootSecurity.WriterOf(Path.Combine(store.Root, "logs")) is not null) return;\n        GovernorLog.Write(store.Root, ')
if arm == 'fault-log-reader':
    swap(native, 'ReadData | 0x2 | 0x4 | ReadAttributes', 'ReadData | 0x2 | 0x4 | Delete | ReadAttributes')
if arm == 'fault-gate':
    line = "function Write-RooIndustriesGovernorOwnershipLog([string]$Kind,$Record) {\n    $root=Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules'\n"
    swap(ownership, line, line + "    if(-not (Test-Path -LiteralPath $root)){return}\n")
if arm == 'fault-archive':
    swap(log, '                if (NativeFiles.Info(archive).Links != 1 || !PolicyRootSecurity.AdministratorOnlyEntry(archive, path + ".1", false)) return false;\n', '')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
