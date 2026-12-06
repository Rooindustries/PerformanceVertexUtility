import pathlib, subprocess, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
log = pathlib.Path('backend/native/Optimizer.Core/GovernorLog.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


reload_log = '            GovernorLog.Write(_store.Root, new GovernorReloadFailed(GovernorFailure.Of(error)));\n'
if arm == 'before':
    head = policies.read_text(encoding='utf-8')
    start = head.index('#if GOVERNOR_TEST_HOOKS\n        var reloadPause')
    hook = head[start:head.index('#endif\n', start) + len('#endif\n')]
    subprocess.check_call(['git', 'checkout', 'ba712b875876b141096f7c3da23da009abda4ee7', '--', 'backend/native', 'tools/validation/AppSweepUi'])
    swap(policies, '        _state = Load();\n        using (var self', hook + '        _state = Load();\n        using (var self')
if arm == 'fault-site':
    swap(policies, reload_log, '            _ = error;\n')
if arm == 'fault-path':
    swap(log, 'public sealed record GovernorReloadFailed(GovernorFailure Failure) : GovernorRecord;', 'public sealed record GovernorReloadFailed(GovernorFailure Failure, string? State = null) : GovernorRecord;')
    swap(policies, reload_log, reload_log.replace('GovernorFailure.Of(error))', 'GovernorFailure.Of(error), _store.StatePath)'))
