import base64
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INVENTORIES = {
    'tools/validation/WindowsTweaksUi/windows-inventory-server.jsonl': {'server'},
    'tools/validation/WindowsTweaksUi/windows-inventory-client.jsonl': {'client above 26200'},
}
BANDS = {'server', 'client above 26200', 'client at or below 26200'}
CLIENT_BAND = 26200
FEATURES = {'kind': 'windows-features', 'target': 'system', 'property': 'features'}
CAPTURED_KINDS = {'service', 'scheduled-task', 'file-acl'}
NUMBER = r'(0|[1-9][0-9]{0,9})'
BUILD = re.compile(NUMBER + r'\.' + NUMBER)
WIN32 = re.compile(r'(.+) failed \(Win32 (0|-?[1-9][0-9]{0,9})\)\.')
ACCOUNT = 'S-1-5-21-0-0-0-'
CONTROL_BITS = 0xBF3F
ACE_FLAGS = 0x1F
ACCESS_MASK = 0xF01F01FF
FEATURE_STATES = {'Enabled', 'Disabled', 'DisabledWithPayloadRemoved'}
HYPER_V = {'Microsoft-Hyper-V', 'Microsoft-Hyper-V-Hypervisor', 'Microsoft-Hyper-V-Management-Clients',
           'Microsoft-Hyper-V-Management-PowerShell', 'Microsoft-Hyper-V-Services', 'Microsoft-Hyper-V-Tools-All'}
SIDS = {'S-1-1-0', 'S-1-3-0', 'S-1-3-1', 'S-1-3-4', 'S-1-5-4', 'S-1-5-6', 'S-1-5-11', 'S-1-5-18', 'S-1-5-19', 'S-1-5-20',
        'S-1-5-32-544', 'S-1-5-32-545', 'S-1-5-32-547', 'S-1-15-2-1', 'S-1-15-2-2', 'S-1-5-80-0',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'}
FILES = {'store-search': 'store.db', 'telemetry-consent': 'wsqmcons.exe', 'compatibility-telemetry': 'compattelrunner.exe',
         'diagnostic-runner': 'DiagTrackRunner.exe', 'application-telemetry': 'aitagent.exe', 'device-census': 'devicecensus.exe'}
FILE_ERRORS = {'Hard-linked file permissions require a separate review.', 'File permission controls currently require NTFS.',
               'A complete, non-null file DACL is required.'}
TASK_ERRORS = {'The system cannot find the file specified. (0x80070002)', 'The system cannot find the path specified. (0x80070003)'}
STARTUP_CHOICES = ([2, 3, 4], [0, 1, 2, 3, 4])
READ_FIELDS = ['address', 'identity', 'binding', 'value', 'displayName', 'allowedValues', 'parents', 'restartPending', 'lostLease', 'evidenceHash']


class Refused(ValueError):
    pass


def unique(pairs):
    if len({key for key, _ in pairs}) != len(pairs):
        raise Refused('a repeated key')
    return dict(pairs)


def refuse_constant(name):
    raise Refused(name)


def parse(line):
    value = json.loads(line, object_pairs_hook=unique, parse_constant=refuse_constant)
    if json.dumps(value, separators=(',', ':')) != line:
        raise Refused('not compact JSON')
    return value


def key(address):
    return '|'.join(address[part].upper() for part in ('kind', 'target', 'property'))


def is_int(value, low, high):
    return type(value) is int and low <= value <= high


def server(edition):
    return edition.lower().startswith('server') and edition.lower() != 'serverrdsh'


def band(edition, build):
    return 'server' if server(edition) else ('client above ' if build > CLIENT_BAND else 'client at or below ') + str(CLIENT_BAND)


def sid_text(data, start):
    count = data[start + 1]
    if data[start] != 1 or not 1 <= count <= 15 or start + 8 + 4 * count > len(data):
        raise Refused('a SID')
    authority = int.from_bytes(data[start + 2:start + 8], 'big')
    subs = [int.from_bytes(data[start + 8 + 4 * index:start + 12 + 4 * index], 'little') for index in range(count)]
    return 'S-1-' + str(authority) + ''.join('-' + str(sub) for sub in subs), 8 + 4 * count


def acl_sids(text):
    data = base64.b64decode(text, validate=True)
    if base64.b64encode(data).decode() != text or len(data) < 8 or data[0] not in (2, 4) or data[1] != 0 \
            or int.from_bytes(data[2:4], 'little') != len(data) or data[6:8] != b'\0\0':
        raise Refused('an ACL header')
    sids, offset = [], 8
    for _ in range(int.from_bytes(data[4:6], 'little')):
        if offset + 8 > len(data) or data[offset] not in (0, 1) or data[offset + 1] & ~ACE_FLAGS \
                or int.from_bytes(data[offset + 4:offset + 8], 'little') & ~ACCESS_MASK:
            raise Refused('an access entry')
        sid, length = sid_text(data, offset + 8)
        if int.from_bytes(data[offset + 2:offset + 4], 'little') != 8 + length:
            raise Refused('an access entry size')
        sids.append(sid)
        offset += 8 + length
    if offset != len(data):
        raise Refused('bytes after the last access entry')
    return sids


def permissions(value):
    if not isinstance(value, dict) or list(value) != ['owner', 'group', 'flags', 'dacl'] or not is_int(value['flags'], 0, CONTROL_BITS) \
            or value['flags'] & ~CONTROL_BITS or not value['flags'] & 4 or not isinstance(value['dacl'], str):
        return False
    accounts = list(dict.fromkeys(sid for sid in [value['owner'], value['group']] + acl_sids(value['dacl']) if sid not in SIDS))
    return accounts == [ACCOUNT + str(1000 + index) for index in range(len(accounts))]


def features(read, requested):
    value, parents = read['value'], read['parents']
    if not isinstance(value, dict) or not isinstance(parents, dict) or list(value) != sorted(value) or list(parents) != list(value):
        return False
    if any(state not in FEATURE_STATES for state in value.values()) or not set(value) <= set(requested) | HYPER_V:
        return False
    if any(not isinstance(items, list) or not all(isinstance(item, str) and item in parents for item in items) or items != sorted(set(items)) for items in parents.values()):
        return False
    reached, todo = set(), [name for name in requested if name in value]
    if 'Microsoft-Hyper-V-All' in todo:
        todo += [name for name in parents if name.startswith('Microsoft-Hyper-V')]
    while todo:
        name = todo.pop()
        if name not in reached:
            reached.add(name)
            todo += parents[name]
    left = {name: set(items) for name, items in parents.items()}
    while any(not items for items in left.values()):
        done = {name for name, items in left.items() if not items}
        left = {name: items - done for name, items in left.items() if name not in done}
    return reached == set(value) and not left


def control_value(kind, prop, read, requested):
    if kind == 'service' and prop == 'startup':
        return is_int(read['value'], 0, 4) and read['value'] in read['allowedValues']
    if kind in ('service', 'scheduled-task'):
        return type(read['value']) is bool
    return permissions(read['value']) if kind == 'file-acl' else features(read, requested)


def read_failures(address, read, requested):
    if not isinstance(read, dict) or list(read) != READ_FIELDS:
        return ['read']
    kind, target, prop = address['kind'], address['target'], address['property']
    identity = {'service': f'service:{target.upper()}:{prop}', 'scheduled-task': f'scheduled-task:{target.upper()}',
                'file-acl': f'file-acl:{target}', 'windows-features': key(address)}[kind]
    checks = {
        'address': lambda: read['address'] == address and list(read['address']) == ['kind', 'target', 'property'],
        'identity': lambda: read['identity'] == identity,
        'binding': lambda: read['binding'] == 'captured',
        'allowedValues': lambda: read['allowedValues'] in STARTUP_CHOICES and all(type(item) is int for item in read['allowedValues'])
        if kind == 'service' and prop == 'startup' else read['allowedValues'] is None,
        'value': lambda: control_value(kind, prop, read, requested),
        'displayName': lambda: read['displayName'] is None,
        'parents': lambda: (read['parents'] is None) == (kind != 'windows-features'),
        'restartPending': lambda: type(read['restartPending']) is bool if kind == 'windows-features' else read['restartPending'] is False,
        'lostLease': lambda: read['lostLease'] is False,
        'evidenceHash': lambda: read['evidenceHash'] is None,
    }
    failed = []
    for field, check in checks.items():
        try:
            passed = check()
        except Exception:
            passed = False
        if not passed:
            failed.append('read.' + field)
    return failed


def known_error(address, error):
    kind, target, prop = address['kind'], address['target'], address['property']
    if kind == 'service':
        failed = WIN32.fullmatch(error)
        return error in {'This is a Windows driver. It cannot be started or stopped while Windows is running: ' + target,
                         "Windows doesn't let administrators change the " + prop.replace('-', ' ') + ' of this service: ' + target,
                         'The service is transitioning. Try again after it settles: ' + target,
                         'The service has a startup value that its service type cannot restore through Windows APIs.'} or bool(
            failed and failed.group(1) in {'OpenSCManager', f'OpenService({target})', 'QueryServiceConfig(size)', 'QueryServiceConfig',
                                           'QueryServiceConfig2(delayed start)', 'QueryServiceStatus'} and -2 ** 31 <= int(failed.group(2)) < 2 ** 31)
    if kind == 'scheduled-task':
        return error in TASK_ERRORS
    return kind == 'file-acl' and (error in FILE_ERRORS or target in FILES and error == FILES[target] + ' is not installed on this PC.')


def header_failures(line, bands, editions):
    try:
        header = parse(line)
    except (ValueError, RecursionError):
        return ['line 1 is not compact JSON with unique keys']
    if not isinstance(header, dict) or list(header) != ['band', 'edition', 'build']:
        return ['line 1 is not a band, edition and build header']
    build = BUILD.fullmatch(header['build']) if isinstance(header['build'], str) else None
    failures = []
    if not isinstance(header['edition'], str) or header['edition'] not in editions:
        failures.append('line 1 field edition is not an allowed value')
    if not build or int(build.group(1)) >= 2 ** 31 or int(build.group(2)) >= 2 ** 32:
        failures.append('line 1 field build is not an allowed value')
    if not isinstance(header['band'], str) or header['band'] not in bands or not failures and header['band'] != band(header['edition'], int(build.group(1))):
        failures.append('line 1 field band is not an allowed value')
    return failures


def shown(text):
    return ''.join(item if item.isprintable() else item.encode('unicode_escape').decode('ascii') for item in str(text))


def check_file(path, bands, expected, requested, editions):
    name = shown(path.name)
    try:
        lines = path.read_bytes().decode('utf-8').split('\n')
    except UnicodeDecodeError:
        return [f'{name} is not UTF-8']
    except OSError as error:
        return [f'{name} could not be read ({error.strerror or type(error).__name__})']
    if lines.pop():
        return [f'{name} does not end with a line feed']
    if not lines:
        return [f'{name} is empty']
    failures = [f'{name} {failure}' for failure in header_failures(lines[0], bands, editions)]
    if len(lines) - 1 != len(expected):
        failures.append(f'{name} has {len(lines) - 1} entries where the catalog asks for {len(expected)}')
    for number, line in enumerate(lines[1:], 1):
        where = f'{name} entry {number}'
        try:
            entry = parse(line)
        except (ValueError, RecursionError):
            failures.append(f'{where} is not compact JSON with unique keys')
            continue
        if not isinstance(entry, dict) or list(entry) not in (['address', 'read'], ['address', 'error']):
            failures.append(f'{where} is not an address with a read or an error')
            continue
        address = entry['address']
        if number > len(expected) or address != expected[number - 1] or list(address) != ['kind', 'target', 'property']:
            failures.append(f'{where} field address is not the catalog control at this position')
            continue
        bad = read_failures(address, entry['read'], requested) if 'read' in entry else [] if isinstance(entry['error'], str) and known_error(address, entry['error']) else ['error']
        failures.extend(f'{where} field {field} is not an allowed value' for field in bad)
    return failures


def check(root, paths=None):
    catalog = json.loads((root / 'backend/catalogs/windows-tweaks.json').read_text(encoding='utf-8'))
    controls = [control for setting in catalog['settings'] for option in setting['options'] for control in option.get('controls') or []]
    seen = {}
    for control in controls:
        if control['address']['kind'] in CAPTURED_KINDS:
            seen.setdefault(key(control['address']), {part: control['address'][part] for part in ('kind', 'target', 'property')})
    expected = [FEATURES] + [seen[name] for name in sorted(seen)]
    requested = list(dict.fromkeys(name for control in controls if key(control['address']) == key(FEATURES) for name in control['value']))
    editions = set(json.loads((root / 'backend/catalogs/windows-policy-editions.json').read_text(encoding='utf-8'))['knownEditions'])
    failures = []
    for relative, bands in INVENTORIES.items():
        path = root / relative
        if paths is not None and path.resolve() not in paths:
            continue
        if not path.exists():
            failures.append(f'{relative} is missing')
            continue
        failures.extend(check_file(path, bands, expected, requested, editions))
    for path in paths or []:
        if all(path != (root / relative).resolve() for relative in INVENTORIES):
            failures.extend(check_file(path, BANDS, expected, requested, editions))
    return failures


if __name__ == '__main__':
    try:
        failures = check(ROOT, {Path(os.path.realpath(item)) for item in sys.argv[1:]} or None)
    except Exception as error:
        failures = [f'The inventory check could not run ({shown(error)})']
    print('\n'.join(failures) or 'Every Windows inventory entry is a catalog control the offer reads, in the capture\'s canonical form.')
    sys.exit(bool(failures))
