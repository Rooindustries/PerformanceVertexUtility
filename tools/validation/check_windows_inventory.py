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
PATTERNS = {
    'an account SID': re.compile(r'S-1-5-21-(?!0-0-0-\d+\b)\d|S-1-12-\d'),
    'a MAC address': re.compile(r'\b(?:[0-9A-F]{2}[:-]){5}[0-9A-F]{2}\b', re.I),
    'a GUID': re.compile(r'[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}', re.I),
    'a user profile path': re.compile(r'(?:^|[\\/:])Users[\\/]', re.I),
    'a serial number': re.compile(r'(?<![0-9A-F])[0-9A-F]{12,}(?![0-9A-F])', re.I),
}
HASH = re.compile(r'[0-9A-F]{64}')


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


def strings(value, catalog_text, where, failures):
    if isinstance(value, dict):
        for key, item in value.items():
            strings(key, catalog_text, where, failures)
            strings(item, catalog_text, where, failures)
    elif isinstance(value, list):
        for item in value:
            strings(item, catalog_text, where, failures)
    elif isinstance(value, str):
        for label, pattern in PATTERNS.items():
            for match in pattern.finditer(value):
                if label == 'a GUID' and match.group(0).lower() in catalog_text:
                    continue
                failures.append(f'{where} contains {label}')


def check_file(path, bands, catalog_text):
    failures = []
    lines = path.read_text(encoding='utf-8').splitlines()
    if not lines:
        return [f'{path.name} is empty']
    header = json.loads(lines[0])
    if set(header) != {'band', 'edition', 'build'} or header['band'] not in bands or not re.fullmatch(r'[A-Za-z]+', header['edition']) \
            or not re.fullmatch(r'\d+\.\d+', header['build']):
        failures.append(f'{path.name} line 1 is not a band, edition and build header for {", ".join(sorted(bands))}')
    for number, line in enumerate(lines[1:], 2):
        where = f'{path.name} line {number}'
        entry = json.loads(line)
        address = entry.get('address') or {}
        kind, target, prop = address.get('kind'), address.get('target'), address.get('property')
        if set(entry) not in ({'address', 'read'}, {'address', 'error'}) or kind not in ('service', 'scheduled-task', 'file-acl', 'windows-features'):
            failures.append(f'{where} is not a captured control')
            continue
        read = entry.get('read')
        if read is not None:
            identity = {'service': f'service:{str(target).upper()}:{prop}', 'scheduled-task': f'scheduled-task:{str(target).upper()}',
                        'file-acl': f'file-acl:{target}', 'windows-features': 'WINDOWS-FEATURES|SYSTEM|FEATURES'}[kind]
            if read.get('identity') != identity:
                failures.append(f'{where} has an identity other than its address')
            binding = read.get('binding')
            if not (binding == 'captured' if kind == 'file-acl' else isinstance(binding, str) and HASH.fullmatch(binding)):
                failures.append(f'{where} has a binding other than a hash')
            if kind == 'file-acl':
                try:
                    sids = acl_sids(read['value']['dacl']) + [read['value']['owner'], read['value']['group']]
                except (KeyError, TypeError, ValueError) as error:
                    failures.append(f'{where} has a file permission list the check cannot read: {error}')
                    sids = []
                if any(PATTERNS['an account SID'].search(sid) for sid in sids):
                    failures.append(f'{where} contains an account SID')
            strings({key: item for key, item in read.items() if key not in ('binding', 'evidenceHash') and not (key == 'value' and kind == 'file-acl')},
                    catalog_text, where, failures)
        else:
            strings(entry['error'], catalog_text, where, failures)
        strings(address, catalog_text, where, failures)
    return failures


def check(root, paths=None):
    catalog_text = (root / 'backend/catalogs/windows-tweaks.json').read_text(encoding='utf-8').lower()
    failures = []
    for relative, bands in INVENTORIES.items():
        path = root / relative
        if paths is not None and path.resolve() not in paths:
            continue
        if not path.exists():
            failures.append(f'{relative} is missing')
            continue
        failures.extend(check_file(path, bands, catalog_text))
    for path in paths or []:
        if all(path != (root / relative).resolve() for relative in INVENTORIES):
            failures.extend(check_file(path, {'server', 'client above 26200', 'client at or below 26200'}, catalog_text))
    return failures


if __name__ == '__main__':
    files = {Path(item).resolve() for item in sys.argv[1:]} or None
    failures = check(ROOT, files)
    print('\n'.join(failures) or 'The Windows inventories name no PC, account or hardware.')
    sys.exit(bool(failures))
