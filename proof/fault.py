import pathlib, subprocess, sys

arm = sys.argv[1]
program = pathlib.Path('backend/native/Optimizer.SessionHost/Program.cs')
checks = pathlib.Path('tools/validation/ClientBoundary/LaunchProfileChecks.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


main = subprocess.check_output(['git', 'show', 'fdb26845:' + program.as_posix()]).decode('utf-8')
write = 'try { OperationFiles.Write(Path.Combine(root, args[0] == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true; }\n        catch { }\n        throw;'
if arm in ('main-open', 'main-unsaved'):
    program.write_text(main, encoding='utf-8')
if arm == 'main-unsaved':
    text = checks.read_text(encoding='utf-8')
    start = text.index('                var openParent = ')
    end = text.index('                var gaveUp = ')
    checks.write_text(text[:start] + text[end:], encoding='utf-8')
if arm == 'fault-outside':
    swap(program, '    catch (Exception error)\n    {\n        ' + write, '    catch\n    {\n        throw;')
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (root is not null) { try { OperationFiles.Write(Path.Combine(root, args.FirstOrDefault() == "watch" ? "watch-error.json" : "worker-error.json"), new { error = error.Message, type = error.GetType().Name, hresult = $"0x{error.HResult:X8}", detail = error.ToString() }); recorded = true; } catch { } }\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
if arm == 'fault-refused':
    swap(program, '    if (!recorded) Console.Error.WriteLine(error.Message);\n',
         '    if (!recorded && root is not null) OperationFiles.Write(Path.Combine(root, "worker-error.json"), new { error = error.Message });\n    if (!recorded) Console.Error.WriteLine(error.Message);\n')
print(subprocess.check_output(['git', 'diff', '--stat']).decode())
