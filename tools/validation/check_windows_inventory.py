import base64
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INVENTORIES = {
    'tools/validation/WindowsTweaksUi/windows-inventory-server.jsonl': {'server'},
    'tools/validation/WindowsTweaksUi/windows-inventory-client.jsonl': {'client above 26200'},
}
HASH = re.compile(r'[0-9A-F]{64}')
BUILD = re.compile(r'\d+\.\d+')
WORD = r'\(?[A-Za-z]+(?:[-/][A-Za-z]+)*\)?'
DISPLAY_NAME = re.compile(rf'{WORD}(?: (?:{WORD}|-))*')
FEATURE = re.compile(r'[A-Za-z][A-Za-z0-9]*(?:[-_.][A-Za-z0-9]+)*')
FEATURE_STATES = {'Enabled', 'Disabled', 'DisabledWithPayloadRemoved'}
WELL_KNOWN_SID = re.compile(r'S-1-(?:[1-3]-\d|5-(?:\d|1\d|20|32-\d+|(?:80|83|84|87|90|96)(?:-\d+)+|21-0-0-0-\d+)|15-[23](?:-\d+)+|16-\d+)')
SERVICE_OPERATIONS = {'OpenSCManager', 'QueryServiceConfig(size)'}
TASK_ERRORS = {'The system cannot find the file specified. (0x80070002)'}
FILE_ERRORS = {'Hard-linked file permissions require a separate review.', 'File permission controls currently require NTFS.',
               'A complete, non-null file DACL is required.'}
MISSING_FILE = re.compile(r'[A-Za-z]+\.(?:exe|db) is not installed on this PC\.')
READ_FIELDS = {'address', 'identity', 'binding', 'value', 'displayName', 'allowedValues', 'parents', 'restartPending', 'lostLease', 'evidenceHash'}


def acl_sids(text):
    data = base64.b64decode(text, validate=True)
    sids, offset = [], 8
    for _ in range(int.from_bytes(data[4:6], 'little')):
        kind, size = data[offset], int.from_bytes(data[offset + 2:offset + 4], 'little')
        if kind > 3:
            raise ValueError('an access entry type the check cannot read')
        start = offset + 8
        count = data[start + 1]
        authority = int.from_bytes(data[start + 2:start + 8], 'big')
        subs = [int.from_bytes(data[start + 8 + 4 * index:start + 12 + 4 * index], 'little') for index in range(count)]
        sids.append('S-' + str(data[start]) + '-' + str(authority) + ''.join('-' + str(sub) for sub in subs))
        offset += size
    return sids


def text(value, pattern):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def permissions(value):
    if not isinstance(value, dict) or set(value) != {'owner', 'group', 'flags', 'dacl'} or type(value['flags']) is not int:
        return False
    try:
        sids = acl_sids(value['dacl'])
    except (TypeError, ValueError, IndexError):
        return False
    return all(text(sid, WELL_KNOWN_SID) for sid in sids + [value['owner'], value['group']])


def features(value):
    return isinstance(value, dict) and all(text(name, FEATURE) and state in FEATURE_STATES for name, state in value.items())


def control_value(kind, prop, value):
    if kind == 'service':
        return type(value) is int and 0 <= value <= 4 if prop == 'startup' else type(value) is bool
    return {'scheduled-task': type(value) is bool, 'file-acl': permissions(value), 'windows-features': features(value)}[kind]


def display_name(kind, target, prop, value):
    if kind == 'service':
        suffix = ': ' + prop.replace('-', ' ')
        return isinstance(value, str) and value.endswith(suffix) and (value[:-len(suffix)] == target or text(value[:-len(suffix)], DISPLAY_NAME))
    return value == 'Windows optional features' if kind == 'windows-features' else value is None


def parents(kind, value, read_value):
    if kind != 'windows-features':
        return value is None
    return value is None or isinstance(value, dict) and isinstance(read_value, dict) and all(
        name in read_value and isinstance(items, list) and all(isinstance(item, str) and item in read_value for item in items) for name, items in value.items())


def read_failures(address, read):
    if not isinstance(read, dict) or set(read) != READ_FIELDS:
        return ['read']
    kind, target, prop = address['kind'], address['target'], address['property']
    identity = {'service': f'service:{target.upper()}:{prop}', 'scheduled-task': f'scheduled-task:{target.upper()}',
                'file-acl': f'file-acl:{target}', 'windows-features': 'WINDOWS-FEATURES|SYSTEM|FEATURES'}[kind]
    checks = {
        'address': read['address'] == address,
        'identity': read['identity'] == identity,
        'binding': read['binding'] == 'captured' if kind == 'file-acl' else text(read['binding'], HASH),
        'value': control_value(kind, prop, read['value']),
        'displayName': display_name(kind, target, prop, read['displayName']),
        'allowedValues': read['allowedValues'] is None or isinstance(read['allowedValues'], list) and all(
            type(item) is int and 0 <= item <= 4 for item in read['allowedValues']),
        'parents': parents(kind, read['parents'], read['value']),
        'restartPending': type(read['restartPending']) is bool,
        'lostLease': type(read['lostLease']) is bool,
        'evidenceHash': read['evidenceHash'] is None or text(read['evidenceHash'], HASH),
    }
    return ['read.' + field for field, passed in checks.items() if not passed]


def known_error(address, error):
    kind, target, prop = address['kind'], address['target'], address['property']
    if not isinstance(error, str):
        return False
    if kind == 'service':
        failed = re.fullmatch(r'(.+) failed \(Win32 \d+\)\.', error)
        return bool(failed and failed.group(1) in SERVICE_OPERATIONS | {f'OpenService({target})'}) or error in {
            'This is a Windows driver. It cannot be started or stopped while Windows is running: ' + target,
            "Windows doesn't let administrators change the " + prop.replace('-', ' ') + ' of this service: ' + target}
    if kind == 'scheduled-task':
        return error in TASK_ERRORS
    return kind == 'file-acl' and (error in FILE_ERRORS or text(error, MISSING_FILE))


def check_file(path, bands, addresses, editions):
    failures = []
    lines = path.read_text(encoding='utf-8').splitlines()
    if not lines:
        return [f'{path.name} is empty']
    try:
        header = json.loads(lines[0])
    except json.JSONDecodeError:
        header = None
    if not isinstance(header, dict) or set(header) != {'band', 'edition', 'build'} or header['band'] not in bands \
            or header['edition'] not in editions or not text(header['build'], BUILD):
        failures.append(f'{path.name} line 1 is not a band, known edition and build header for {", ".join(sorted(bands))}')
    for number, line in enumerate(lines[1:], 1):
        where = f'{path.name} entry {number}'
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            entry = None
        address = entry.get('address') if isinstance(entry, dict) else None
        if not isinstance(address, dict) or set(address) != {'kind', 'target', 'property'} \
                or (address['kind'], address['target'], address['property']) not in addresses or set(entry) not in ({'address', 'read'}, {'address', 'error'}):
            failures.append(f'{where} is not a captured catalog control')
            continue
        bad = read_failures(address, entry['read']) if 'read' in entry else [] if known_error(address, entry['error']) else ['error']
        failures.extend(f'{where} field {field} is not an allowed value' for field in bad)
    return failures


def check(root, paths=None):
    catalog = json.loads((root / 'backend/catalogs/windows-tweaks.json').read_text(encoding='utf-8'))
    addresses = {(control['address']['kind'], control['address']['target'], control['address']['property'])
                 for setting in catalog['settings'] for option in setting['options'] for control in option.get('controls') or []}
    editions = set(json.loads((root / 'backend/catalogs/windows-policy-editions.json').read_text(encoding='utf-8'))['knownEditions'])
    failures = []
    for relative, bands in INVENTORIES.items():
        path = root / relative
        if paths is not None and path.resolve() not in paths:
            continue
        if not path.exists():
            failures.append(f'{relative} is missing')
            continue
        failures.extend(check_file(path, bands, addresses, editions))
    for path in paths or []:
        if all(path != (root / relative).resolve() for relative in INVENTORIES):
            failures.extend(check_file(path, {'server', 'client above 26200', 'client at or below 26200'}, addresses, editions))
    return failures


if __name__ == '__main__':
    files = {Path(item).resolve() for item in sys.argv[1:]} or None
    failures = check(ROOT, files)
    print('\n'.join(failures) or 'Every Windows inventory value has the shape of a Windows product value.')
    sys.exit(bool(failures))
