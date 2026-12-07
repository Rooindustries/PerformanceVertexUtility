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
reload_kind = 'public sealed record GovernorReloadFailed(GovernorFailure Failure) : GovernorRecord\n{\n    internal override bool Valid => Failure is { Valid: true };\n'
compare = 'last.Folder == record.Folder && last.Rules == record.Rules && last.Failures.SequenceEqual(record.Failures)'
if arm == 'before':
    head = policies.read_text(encoding='utf-8')
    start = head.index('#if GOVERNOR_TEST_HOOKS\n        var reloadPause')
    hook = head[start:head.index('#endif\n', start) + len('#endif\n')]
    subprocess.check_call(['git', 'checkout', '799100a6bde7355ece503df5025313f91874e0d6', '--', 'backend/native'])
    swap(policies, '        _state = Load();\n        using (var self', hook + '        _state = Load();\n        using (var self')
if arm == 'prior':
    subprocess.check_call(['git', 'checkout', '6fae0e7da667d4a4e2b5725fea50ac30f6d12a77', '--', 'backend/native'])
if arm == 'fault-dedup':
    swap(policies, compare, 'last.Rules == record.Rules')
if arm == 'fault-compare':
    swap(policies, compare, 'last.Folder == record.Folder && last.Rules == record.Rules && last.Failures.Select(failure => failure with { Reason = null }).SequenceEqual(record.Failures.Select(failure => failure with { Reason = null }))')
if arm == 'fault-reason':
    swap(policies, reload_log, reload_log.replace('GovernorFailure.Of(error)', 'GovernorFailure.Of(error) with { Reason = null }'))
if arm == 'fault-site':
    swap(policies, reload_log, '            _ = error;\n')
if arm == 'fault-path':
    swap(log, reload_kind, reload_kind.replace('(GovernorFailure Failure)', '(GovernorFailure Failure, string? State = null)'))
    swap(policies, reload_log, reload_log.replace('GovernorFailure.Of(error))', 'GovernorFailure.Of(error), _store.StatePath)'))
if arm == 'fault-valid':
    swap(log, reload_kind, reload_kind.replace('Failure is { Valid: true }', 'true'))
