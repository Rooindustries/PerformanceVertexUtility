import pathlib, subprocess, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
log = pathlib.Path('backend/native/Optimizer.Core/GovernorLog.cs')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


reload_log = '            GovernorLog.Write(_store.Root, error.Data[nameof(GovernorStateProblem)] is GovernorStateProblem problem ? new GovernorReloadFailed(problem) : new GovernorReloadFailed(Failure: GovernorFailure.Of(error)));\n'
if arm == 'before':
    head = policies.read_text(encoding='utf-8')
    start = head.index('#if GOVERNOR_TEST_HOOKS\n        var reloadPause')
    hook = head[start:head.index('#endif\n', start) + len('#endif\n')]
    subprocess.check_call(['git', 'checkout', 'f82d08b895f2d6b5f6ac51f08d1b75f9ab860cfb', '--', 'backend/native'])
    swap(policies, '        _state = Load();\n        using (var self', hook + '        _state = Load();\n        using (var self')
if arm == 'prior':
    subprocess.check_call(['git', 'checkout', '34959517ef5efb725bf14b0244e85dca9680b09f', '--', 'backend/native'])
if arm == 'fault-dedup':
    swap(policies, 'last.Folder == record.Folder && last.Rules == record.Rules && last.Failures.SequenceEqual(record.Failures)', 'last.Rules == record.Rules')
if arm == 'fault-reason':
    swap(policies, reload_log, '            GovernorLog.Write(_store.Root, new GovernorReloadFailed(Failure: GovernorFailure.Of(error)));\n')
if arm == 'fault-site':
    swap(policies, reload_log, '            _ = error;\n')
if arm == 'fault-path':
    swap(log, 'public sealed record GovernorReloadFailed(GovernorStateProblem? Reason = null, GovernorFailure? Failure = null) : GovernorRecord\n', 'public sealed record GovernorReloadFailed(GovernorStateProblem? Reason = null, GovernorFailure? Failure = null, string? State = null) : GovernorRecord\n')
    swap(policies, reload_log, reload_log.replace('new GovernorReloadFailed(Failure: GovernorFailure.Of(error))', 'new GovernorReloadFailed(Failure: GovernorFailure.Of(error), State: _store.StatePath)'))
if arm == 'fault-valid':
    swap(log, 'public sealed record GovernorReloadFailed(GovernorStateProblem? Reason = null, GovernorFailure? Failure = null) : GovernorRecord\n{\n    internal override bool Valid => Reason is null ? Failure is { Valid: true } : Failure is null;\n', 'public sealed record GovernorReloadFailed(GovernorStateProblem? Reason = null, GovernorFailure? Failure = null) : GovernorRecord\n{\n    internal override bool Valid => true;\n')
