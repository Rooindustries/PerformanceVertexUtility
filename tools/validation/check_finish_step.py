import importlib.util


def attempt(windows, failure, steps):
    try:
        windows.finish(failure, steps)
    except BaseException as error:
        return error
    return None


def check(root):
    spec = importlib.util.spec_from_file_location('windows_ssh', root / 'tools/validation/windows_ssh.py')
    windows = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(windows)
    if not hasattr(windows, 'finish'):
        return ['tools/validation/windows_ssh.py: define finish(failure, steps), the shared step that keeps the first error and appends later ones']
    ran = []

    def step(name, error=None):
        def run(current):
            ran.append((name, current))
            if error is not None:
                raise error
        return run

    failures = []

    def expect(case, raised, wanted, notes, names, seen):
        observed = (raised, getattr(raised, '__notes__', []), [name for name, _ in ran], [current for _, current in ran])
        if raised is not wanted or observed[1] != notes or observed[2] != names or any(current is not expected for current, expected in zip(observed[3], seen)):
            failures.append(f'tools/validation/windows_ssh.py: finish {case}: expected {wanted!r} with notes {notes} after steps {names}; observed {observed[0]!r} with notes {observed[1]} after steps {observed[2]}')
        ran.clear()

    first = RuntimeError('first failed')
    raised = attempt(windows, first, [(step('clear', RuntimeError('clear failed')), True), (step('receipt', OSError('receipt failed')), False), (step('record'), False)])
    expect('first error with failing cleanup and receipt', raised, first, ['Later error: RuntimeError: clear failed', 'Later error: OSError: receipt failed'], ['clear', 'receipt', 'record'], [first] * 3)

    receipt = OSError('receipt failed')
    raised = attempt(windows, None, [(step('clear'), True), (step('receipt', receipt), False), (step('record', ValueError('record failed')), False)])
    expect('no first error and a failing step', raised, receipt, ['Later error: ValueError: record failed'], ['clear', 'receipt', 'record'], [None, None, receipt])

    raised = attempt(windows, None, [(step('clear'), True), (step('receipt'), False)])
    expect('clean finish', raised, None, [], ['clear', 'receipt'], [None, None])

    unreachable = windows.HostUnreachable('host', 'gone')
    raised = attempt(windows, unreachable, [(step('clear'), True), (step('log'), False), (step('fetch'), True)])
    unchanged = type(raised) is windows.HostUnreachable and raised.returncode == 255 and raised.stderr == 'host unreachable: host. gone'
    expect('transport error first' + ('' if unchanged else ' (changed)'), raised if unchanged else None, unreachable, [], ['log'], [unreachable])

    timeout = windows.RemoteTimeout('host', 'late')
    raised = attempt(windows, None, [(step('clear', timeout), True), (step('fetch'), True), (step('log', OSError('log failed')), False)])
    expect('transport error in a remote step', raised, timeout, ['Later error: OSError: log failed'], ['clear', 'log'], [None, timeout])
    return failures
