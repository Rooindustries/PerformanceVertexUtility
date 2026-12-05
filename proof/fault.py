import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
checks = pathlib.Path('tools/validation/ClientBoundary/LaunchProfileChecks.cs')
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


main = subprocess.check_output(['git', 'show', 'fdb26845:' + program.as_posix()]).decode('utf-8')
write = 'try { OperationFiles.Write(Path.Combine(root, args[0] == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true; }\n        catch { }\n        throw;'
checked = '''            Directory.CreateDirectory(folder);
            using var pinned = NativeFiles.PinDirectory(folder);
            if (!PolicyRootSecurity.AdministratorOnlyEntry(pinned, folder, true)) return;
            var log = Open(path);
            if (log?.Length > Limit)
            {
                log.Dispose();
                File.Move(path, path + ".1", true);
                log = Open(path);
            }
            if (log is null) return;
            using (log)
            {
                log.Seek(0, SeekOrigin.End);
                log.Write(Encoding.UTF8.GetBytes(DateTime.UtcNow.ToString("o") + " " + message + Environment.NewLine));
            }
'''
unchecked = '''            Directory.CreateDirectory(folder);
            var file = new FileInfo(path);
            if (file.Exists && file.Length > Limit) File.Move(path, path + ".1", true);
            File.AppendAllText(path, DateTime.UtcNow.ToString("o") + " " + message + Environment.NewLine);
'''
if arm in ('main-open', 'main-unsaved'):
    program.write_text(main, encoding='utf-8')
if arm == 'main-unsaved':
    text = checks.read_text(encoding='utf-8')
    start = text.index('                int NetUser(')
    end = text.index('                var gaveUp = ')
    checks.write_text(text[:start] + text[end:], encoding='utf-8')
if arm == 'fault-outside':
    swap(program, '    catch (Exception error)\n    {\n        ' + write, '    catch\n    {\n        throw;')
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (root is not null) { try { OperationFiles.Write(Path.Combine(root, args.FirstOrDefault() == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true; } catch { } }\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'fault-refused':
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (!recorded && root is not null) OperationFiles.Write(Path.Combine(root, "worker-error.json"), new { error = error.Message });\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm in ('gov-main', 'gov-fault-caller'):
    swap(policies, checked, unchecked)
if arm == 'gov-fault-caller':
    swap(program, '        GovernorLog.Write(store.Root, ', '        if (PolicyRootSecurity.WriterOf(Path.Combine(store.Root, "logs")) is not null) return;\n        GovernorLog.Write(store.Root, ')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
