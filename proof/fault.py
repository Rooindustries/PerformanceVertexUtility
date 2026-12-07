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
compare = 'last.Folder == folder && last.Rules.SequenceEqual(failed)'
if arm == 'before':
    head = policies.read_text(encoding='utf-8')
    start = head.index('#if GOVERNOR_TEST_HOOKS\n        var reloadPause')
    hook = head[start:head.index('#endif\n', start) + len('#endif\n')]
    subprocess.check_call(['git', 'checkout', '929e1068d3cc49b3bbdff009f0c6762bf212e935', '--', 'backend/native'])
    swap(policies, '        _state = Load();\n        using (var self', hook + '        _state = Load();\n        using (var self')
if arm == 'prior':
    subprocess.check_call(['git', 'checkout', 'cfb6f2347196c58d4279586415e1c71b9c936acf', '--', 'backend/native'])
if arm == 'fault-dedup':
    swap(policies, compare, 'last.Rules.Length == failed.Length')
if arm == 'fault-compare':
    swap(policies, compare, 'last.Folder == folder && last.Rules.Select(rule => (rule.Rule, rule.Failure with { Reason = null })).SequenceEqual(failed.Select(rule => (rule.Rule, rule.Failure with { Reason = null })))')
if arm == 'fault-reduced':
    swap(policies, compare, 'last.Folder == folder && last.Rules.Length == failed.Length && last.Rules.Select(rule => rule.Failure).Distinct().SequenceEqual(failed.Select(rule => rule.Failure).Distinct())')
if arm == 'fault-reason':
    swap(policies, reload_log, reload_log.replace('GovernorFailure.Of(error)', 'GovernorFailure.Of(error) with { Reason = null }'))
if arm == 'fault-site':
    swap(policies, reload_log, '            _ = error;\n')
if arm == 'fault-path':
    swap(log, reload_kind, reload_kind.replace('(GovernorFailure Failure)', '(GovernorFailure Failure, string? State = null)'))
    swap(policies, reload_log, reload_log.replace('GovernorFailure.Of(error))', 'GovernorFailure.Of(error), _store.StatePath)'))
if arm == 'fault-valid':
    swap(log, reload_kind, reload_kind.replace('Failure is { Valid: true }', 'true'))
