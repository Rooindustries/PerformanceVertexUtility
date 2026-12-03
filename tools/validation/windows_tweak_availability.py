import copy
import json
import re
import sys
from datetime import datetime
from itertools import combinations


WINDOWS_RELEASES = {'Win10': (10240, 21999), 'Win11': (22000, None)}
TOP = float('inf')
EDITION_GROUPS = {
    'Pro': [
        'Professional',
        'ProfessionalN',
        'ProfessionalEducation',
        'ProfessionalEducationN',
        'ProfessionalWorkstation',
        'ProfessionalWorkstationN',
    ],
    'Enterprise': ['Enterprise', 'EnterpriseS', 'EnterpriseN', 'EnterpriseSN'],
    'Education': ['Education', 'EducationN'],
    'IoT': ['IoTEnterprise', 'IoTEnterpriseS'],
    'Server': ['ServerStandard', 'ServerDatacenter'],
}
HIVES = {'HKLM': 'localmachine', 'HKCU': 'currentuser', 'HKU': 'users'}
OFFICE_PATH = '{office-major-version}'
READ_BY_APP = {
    'windowsTweakDefinition': {
        'minimumBuild': 'TweakEngine.Supported',
        'maximumBuild': 'TweakEngine.Supported',
        'editions': 'TweakEngine.Supported',
        'requirements': 'TweakEngine.Detect',
        'options': 'TweakCatalog.Validate',
    },
    'windowsTweakOption': {
        'availability': 'TweakEngine.Supported',
        'validUntilUtc': 'TweakEngine.Unexpired',
        'changes': 'RegistryTweaks.Read',
    },
    'windowsTweakAvailability': {
        'minimumBuild': 'TweakEngine.Supported',
        'maximumBuild': 'TweakEngine.Supported',
        'editions': 'TweakEngine.Supported',
        'requirements': 'TweakEngine.RequirementAvailable',
    },
}
NOT_READ_BY_APP = {
    'windowsTweakDefinition': {
        'id',
        'name',
        'category',
        'description',
        'refresh',
        'sources',
        'advanced',
        'alternatives',
    },
    'windowsTweakOption': {'id', 'name', 'controls', 'dataLoss', 'replaces', 'sameAs'},
    'windowsTweakAvailability': set(),
}
REQUIREMENTS = {
    'edge': 'TweakProducts.CheckEdge',
    'edge-profile': 'TweakProducts.CheckEdge',
    'legacy-edge': 'TweakProducts.CheckEdge',
    'local-session': 'TweakProducts.Check',
    'office16': 'TweakProducts.Check',
    'office': 'RegistryTweaks.CheckRequirement',
}
SWITCHES = ('local-session', 'office16', 'office')


def edition_allowed(edition, editions):
    return any(
        edition.casefold().startswith(item[:-1].casefold())
        if item.endswith('*')
        else edition.casefold() == item.casefold()
        for item in editions
    )


def policy_matches(change, policy):
    address = change['address']
    return (
        all(address.get(field, '').casefold() == policy[field].casefold() for field in ('hive', 'keyPath', 'valueName'))
        and any(change.get(field) is not None for field in ('dword', 'value', 'token', 'bits', 'formula'))
        and ('dword' not in policy or change.get('dword') == policy['dword'])
    )


def requirement(token):
    if token in ('legacy-edge',) + SWITCHES:
        return token, None
    found = re.fullmatch(r'(edge|edge-profile):([0-9]+):([0-9]+)', token)
    if found is None:
        return None
    low, high = int(found.group(2)), int(found.group(3))
    return (found.group(1), (low, high)) if 1 <= low <= high <= 2**31 - 1 else None


def gate_tuple(gate, needs=None):
    if needs is None:
        needs = gate.get('requirements', [])
    end = TOP if gate['maximumBuild'] is None else gate['maximumBuild']
    return (gate['minimumBuild'], end, tuple(gate['editions']), frozenset(needs))


def cut(gates, names):
    for name in sorted(names):
        low, high = WINDOWS_RELEASES[name]
        high = TOP if high is None else high
        pieces = []
        for start, end, editions, needs in gates:
            pieces.append((start, min(end, low - 1), editions, needs))
            if high < TOP:
                pieces.append((max(start, high + 1), end, editions, needs))
        gates = [piece for piece in pieces if piece[0] <= piece[1]]
    return gates


def record_needs(source, record):
    constraints = record.get('sourceConstraints', {})
    extra = constraints.get('additionalGate', {})
    low, high = constraints.get('minimumEdgeMajorVersion', 77), constraints.get('maximumEdgeMajorVersion', 999)
    found = [
        ('edge:' + str(low) + ':' + str(high), constraints.get('requiresInstalledProduct') == 'Microsoft Edge'),
        ('legacy-edge', constraints.get('excludedWhenChromiumEdgeInstalled')),
        ('local-session', constraints.get('excludedInRemoteSession')),
        ('edge-profile:' + str(extra.get('minimumMajorVersion')) + ':999', extra.get('minimumMajorVersion')),
        ('office16', extra.get('contains') == 'Office16'),
        ('office', source['product'] == 'O&O ShutUp10' and 'office' in record['category'].casefold()),
    ]
    return [token for token, present in found if present]


def record_expiry(record):
    ends = {}
    for note in record.get('notes', []):
        found = re.search(r'(\w+) announced its public DNS service ends on\s*(\d{4}-\d{2}-\d{2})', note)
        if found:
            ends[found.group(1)] = datetime.fromisoformat(found.group(2) + 'T00:00:00+00:00')
    return {
        direction: next((end for name, end in ends.items() if direction.startswith(name)), None)
        for direction in record['effects']
    }


def pinned_sources(root):
    sys.path.insert(0, str(root / 'tools/catalogs'))
    import extra_windows_tweaks

    files = [
        file
        for file in sorted((root / 'backend/catalogs/sources').glob('*.json'))
        if file.name != 'verified-settings.json'
    ]
    return [json.loads(file.read_text(encoding='utf-8')) for file in files] + [
        source for _, source in extra_windows_tweaks.sources(root)
    ]


def source_regions(root):
    regions, failures = {}, []
    for source in pinned_sources(root):
        for index, record in enumerate(source['records']):
            fields = [record.get(key) for key in ('sourceAvailability', 'sourceConstraints')]
            names = {name for field in fields if isinstance(field, dict) for name in field.get('excludedWindows', [])}
            unknown = sorted(names - set(WINDOWS_RELEASES))
            if unknown:
                failures.append('Unknown excluded Windows release ' + ', '.join(unknown) + ': ' + record['id'])
            raw = [gate_tuple(gate, record_needs(source, record)) for gate in record['availability']]
            names -= set(unknown)
            gates = cut([gate for gate in raw if gate[0] <= gate[1]], names)
            region = {'record': record, 'names': names, 'gates': gates, 'expiry': record_expiry(record)}
            regions[(source['product'], record['id'], index)] = region
    return regions, failures


def same_address(identity, address):
    return (
        HIVES.get(identity.get('hive')) == address.get('hive', '').casefold()
        and identity.get('path', '').casefold() == address.get('keyPath', '').casefold()
        and identity.get('name', '').casefold() == address.get('valueName', '').casefold()
    )


def contribution(region, option):
    gates = region['gates']
    for item in region['record'].get('effectConstraints', []):
        if 'All' in item['supportedEditions']:
            continue
        if not any(same_address(item['identity'], change['address']) for change in option['changes']):
            continue
        allowed = [edition for group in item['supportedEditions'] for edition in EDITION_GROUPS.get(group, [group])]
        limited = []
        for start, end, editions, needs in gates:
            kept = tuple(allowed) if '*' in editions else tuple(sorted(set(editions) & set(allowed)))
            limited.append((start, end, kept, needs))
        gates = [gate for gate in limited if gate[2]]
    return gates


def removes(option):
    values = ('dword', 'value', 'token', 'bits', 'formula', 'selector')
    return bool(
        not option.get('controls')
        and option['changes']
        and all(
            not any(change.get(key) is not None for key in values) and '{' not in change['address']['keyPath']
            for change in option['changes']
        )
    )


def writes_to(option, path, name):
    return any(
        change['address'].get('keyPath', '').casefold().endswith(path)
        and change['address'].get('valueName', '').casefold() == name
        for change in option['changes']
    )


def reads_office(option):
    return any(OFFICE_PATH in change['address'].get('keyPath', '') for change in option['changes'])


def policy_limited(gates, policy):
    limited = []
    for start, end, editions, needs in gates:
        if '*' in editions:
            kept = tuple(policy['editions'])
        else:
            kept = tuple(edition for edition in editions if edition_allowed(edition, policy['editions']))
        limited.append((max(start, policy.get('minimumBuild', 0)), end, kept, needs))
    return [gate for gate in limited if gate[2] and gate[0] <= gate[1]]


def needs_met(needs, machine):
    edge, profile, switches = machine
    for need in needs:
        parsed = requirement(need)
        if parsed is None:
            return False
        kind, bounds = parsed
        if bounds is not None:
            major = edge if kind == 'edge' else profile
            if major is None or not bounds[0] <= major <= bounds[1]:
                return False
        elif kind == 'legacy-edge':
            if edge is not None and edge >= 77:
                return False
        elif kind not in switches:
            return False
    return True


def admits(gates, point, project):
    build, edition, machine = point
    for start, end, editions, needs in gates:
        if not start <= build <= end:
            continue
        if project is None and '*' not in editions and not edition_allowed(edition, editions):
            continue
        if not needs_met(needs, machine):
            continue
        return True
    return False


def majors(needs, kind):
    found = {None}
    for parsed in filter(None, map(requirement, needs)):
        if parsed[0] == kind and parsed[1] is not None:
            found |= {parsed[1][0], parsed[1][1] + 1}
        if kind == 'edge' and parsed[0] == 'legacy-edge':
            found |= {76, 77}
    return sorted(found, key=lambda major: major or 0)


def points(gates):
    builds = {gate[0] for gate in gates} | {gate[1] + 1 for gate in gates if gate[1] < TOP}
    builds |= {low for low, _ in WINDOWS_RELEASES.values()}
    named = {edition for gate in gates for edition in gate[2]} - {'*'}
    editions = sorted({edition[:-1] + '~' if edition.endswith('*') else edition for edition in named} | {'~other'})
    needs = {need for gate in gates for need in gate[3]}
    present = [switch for switch in SWITCHES if switch in needs]
    switches = [frozenset(chosen) for size in range(len(present) + 1) for chosen in combinations(present, size)]
    machines = [
        (edge, profile, chosen)
        for edge in majors(needs, 'edge')
        for profile in majors(needs, 'edge-profile')
        for chosen in switches
    ]
    return ((build, edition, machine) for build in sorted(builds) for edition in editions for machine in machines)


def describe(point):
    build, edition, (edge, profile, switches) = point
    parts = ['build ' + str(build), edition, 'no Edge' if edge is None else 'Edge ' + str(edge)]
    if profile is not None:
        parts.append('Edge profile ' + str(profile))
    return '(' + ', '.join(parts + sorted(switches)) + ')'


def structure_failures(schema, catalog):
    failures = []
    for name, read in READ_BY_APP.items():
        listed = set(read) | NOT_READ_BY_APP[name]
        fields = set(schema['$defs'][name]['properties'])
        if fields != listed:
            failures.append(
                'Availability inventory and schema disagree for ' + name + ': ' + ', '.join(sorted(fields ^ listed))
            )
    known = {name: set(read) | NOT_READ_BY_APP[name] for name, read in READ_BY_APP.items()}

    def gate_failures(gate, where):
        found = []
        if set(gate) - known['windowsTweakAvailability']:
            found.append('A gate field the availability check does not know: ' + where)
        if (
            gate['minimumBuild'] < 10240
            or gate['maximumBuild'] is not None
            and gate['maximumBuild'] < gate['minimumBuild']
            or not gate['editions']
        ):
            found.append('A gate the app rejects: ' + where)
        found.extend(
            'A requirement the app rejects: ' + need + ' at ' + where
            for need in gate.get('requirements', [])
            if requirement(need) is None
        )
        return found

    for setting in catalog['settings']:
        where = setting['id']
        if set(setting) - known['windowsTweakDefinition']:
            failures.append('A row field the availability check does not know: ' + where)
        if not setting['options']:
            failures.append('A row has no choices: ' + where)
        row = {key: setting[key] for key in ('minimumBuild', 'maximumBuild', 'editions')}
        failures.extend(gate_failures(dict(row, requirements=setting.get('requirements', [])), where))
        for option in setting['options']:
            where = setting['id'] + '/' + option['id']
            if set(option) - known['windowsTweakOption']:
                failures.append('A choice field the availability check does not know: ' + where)
            if 'availability' in option and not option['availability']:
                failures.append('A choice has an empty gate list: ' + where)
            for gate in option.get('availability', []):
                failures.extend(gate_failures(gate, where))
            if 'validUntilUtc' in option:
                try:
                    datetime.fromisoformat(option['validUntilUtc'].replace('Z', '+00:00'))
                except ValueError:
                    failures.append('A choice expiry the app cannot read: ' + where)
    return failures


def source_gate_failures(root, catalog, coverage, policies, schema):
    regions, failures = source_regions(root)
    failures.extend(structure_failures(schema, catalog))
    path = root / 'backend/catalogs/sources/verified-settings.json'
    verified = {setting['id']: setting for setting in json.loads(path.read_text(encoding='utf-8'))['settings']}
    chosen, covered = {}, set()
    for record in coverage['records'] + coverage.get('additionalSettings', []):
        key = (record['product'], record['sourceId'], record['variant'])
        region = regions.get(key)
        covered.add(key)
        if region is None:
            failures.append('A covered record has no source record: ' + record['sourceId'])
            continue
        statuses = {option['status'] for option in record['options']}
        if not region['gates'] and (
            any(option.get('selections') for option in record['options'])
            or statuses - {'outside-supported-windows-range'}
        ):
            failures.append('A source with no supported build left still adds choices: ' + '/'.join(map(str, key)))
        for option in record['options']:
            for item in option.get('selections', []):
                chosen.setdefault((item['settingId'], item['optionId']), []).append((region, option['id']))
    failures.extend(
        'A source record has no coverage record: ' + '/'.join(map(str, key))
        for key in sorted(set(regions) - covered, key=str)
    )
    for setting in catalog['settings']:
        by_id = {option['id']: option for option in setting['options']}
        curated = verified.get(setting['id'], {'options': []})

        def contributors(option):
            twin = by_id.get(option.get('sameAs'), option)
            if any(item['id'] == twin['id'] for item in curated['options']):
                return [(set(), [gate_tuple(curated, [])], None)]
            found = [
                (region['names'], contribution(region, twin), region['expiry'].get(direction))
                for region, direction in chosen.get((setting['id'], twin['id']), [])
            ]
            return [item for item in found if item[1]]

        def widened(option):
            found = contributors(option)
            excluded = set().union(*(names for names, _, _ in found))
            every = [(WINDOWS_RELEASES['Win10'][0], TOP, ('*',), frozenset())]
            return own(option) + cut(every, excluded) if found else []

        def own(option):
            gates = [gate for _, found, _ in contributors(option) for gate in found]
            if writes_to(option, 'policies\\microsoft\\dsh', 'allownewsandinterests'):
                gates = [(22000, end, editions, needs) for _, end, editions, needs in gates if end >= 22000]
            edge = 'policies\\microsoft\\edge'
            reports = ('metricsreportingenabled', 'sendsiteinfotoimproveservices')
            if any(writes_to(option, edge, name) for name in reports):
                gates = [
                    (start, end, editions, frozenset(need.replace('edge:77:87', 'edge:77:88') for need in needs))
                    for start, end, editions, needs in gates
                ]
            if writes_to(option, edge, 'diagnosticdata'):
                gates = [
                    (start, end, editions, frozenset(need for need in needs if not need.startswith('edge:')))
                    for start, end, editions, needs in gates
                ]
                gates = [(start, end, editions, needs | {'edge:122:999'}) for start, end, editions, needs in gates]
            return gates

        def sourced(option):
            gates = own(option)
            for policy in policies:
                if any(policy_matches(change, policy) for change in option['changes']):
                    gates = policy_limited(gates, policy)
            return gates

        def offered(option, point, project):
            row = [gate_tuple(setting, setting.get('requirements', []))]
            gates = [gate_tuple(gate) for gate in option['availability']] if 'availability' in option else row
            return admits(row, point, project) and admits(gates, point, project)

        office = any(
            'office' in gate[3]
            for option in setting['options']
            for _, gates, _ in contributors(option)
            for gate in gates
        )
        readers = [option for option in setting['options'] if reads_office(option)]
        for option in setting['options']:
            where = setting['id'] + '/' + option['id']
            found = contributors(option)
            ends = [end for _, _, end in found]
            expiry = None if not ends or None in ends else max(ends)
            stated = option.get('validUntilUtc')
            if stated is not None:
                try:
                    stated = datetime.fromisoformat(stated.replace('Z', '+00:00'))
                except ValueError:
                    stated = 'unreadable'
            if stated != expiry:
                failures.append(
                    'A choice expires differently from its sources: '
                    + where
                    + ' (catalog '
                    + str(stated)
                    + ', sources '
                    + str(expiry)
                    + ')'
                )
            target = by_id.get(option.get('replaces'))
            if target is not None:
                project = 'editions'
                expected = widened(target) if removes(target) else own(target)
            elif removes(option):
                expected, project = widened(option), None
            else:
                expected, project = sourced(option), None
            if not expected:
                failures.append('A choice has no source that allows it anywhere: ' + where)
                continue
            limits = [[gate_tuple(curated, [])]] if 'minimumBuild' in curated and not removes(option) else []
            if office:
                limits.append([(WINDOWS_RELEASES['Win10'][0], TOP, ('*',), frozenset(['office']))])
            gates = [gate_tuple(gate) for item in [option] + readers for gate in item.get('availability', [])]
            gates += (
                [gate_tuple(setting, setting.get('requirements', []))]
                + expected
                + [gate for limit in limits for gate in limit]
            )
            office_needed = [(WINDOWS_RELEASES['Win10'][0], TOP, ('*',), frozenset(['office']))]
            for point in points(gates + office_needed):
                shown = offered(option, point, project)
                if shown and any(offered(reader, point, project) for reader in readers):
                    shown = admits(office_needed, point, project)
                allowed = admits(expected, point, project) and all(admits(limit, point, project) for limit in limits)
                if shown != allowed:
                    if shown:
                        failures.append(
                            'A choice is offered where none of its sources allows it: ' + where + ' ' + describe(point)
                        )
                    else:
                        failures.append(
                            'A choice leaves out builds its sources allow: ' + where + ' ' + describe(point)
                        )
                    break
    return failures


def availability_controls(catalog, schema):
    def plain(setting):
        return (
            setting['id'].startswith('windows.')
            and setting['minimumBuild'] == 10240
            and setting['maximumBuild'] is None
            and setting['editions'] == ['*']
            and not setting.get('requirements')
            and not removes(setting['options'][0])
            and setting['options'][0]['changes']
            and not reads_office(setting['options'][0])
            and setting['options'][0].get('availability')
            == [{'minimumBuild': 10240, 'maximumBuild': None, 'editions': ['*']}]
        )

    def gate_with(settings, kind):
        return next(
            gate
            for setting in settings
            for option in setting['options']
            for gate in option.get('availability', [])
            if any((requirement(need) or (None,))[0] == kind for need in gate.get('requirements', []))
        )

    def without(gate, kind):
        gate['requirements'] = [need for need in gate['requirements'] if requirement(need)[0] != kind]

    def raised(gate, kind):
        need = next(need for need in gate['requirements'] if requirement(need)[0] == kind)
        low, high = requirement(need)[1]
        gate['requirements'] = [
            kind + ':' + str(low + 1) + ':' + str(high) if item == need else item for item in gate['requirements']
        ]

    def limited(settings):
        return next(
            option
            for setting in settings
            if setting['editions'] == ['*']
            for option in setting['options']
            if option.get('availability') and all('*' not in gate['editions'] for gate in option['availability'])
        )

    def mutate(entry, change, changed_schema=None):
        mutated = copy.deepcopy(catalog)
        settings = mutated['settings']
        row = next(setting for setting in settings if plain(setting))
        change(settings, row, row['options'][0], row['options'][0]['availability'][0])
        return entry, mutated, changed_schema or schema

    extra = copy.deepcopy(schema)
    extra['$defs']['windowsTweakAvailability']['properties']['minimumRelease'] = {'type': 'string'}
    return [
        mutate('row minimumBuild', lambda settings, row, option, gate: row.update(minimumBuild=10241)),
        mutate('row maximumBuild', lambda settings, row, option, gate: row.update(maximumBuild=26200)),
        mutate('row editions', lambda settings, row, option, gate: row.update(editions=['Enterprise'])),
        mutate('row requirements', lambda settings, row, option, gate: row.update(requirements=['office'])),
        mutate('row options', lambda settings, row, option, gate: row.update(options=[])),
        mutate('choice availability', lambda settings, row, option, gate: limited(settings).pop('availability')),
        mutate(
            'choice validUntilUtc',
            lambda settings, row, option, gate: next(
                item for setting in settings for item in setting['options'] if 'validUntilUtc' in item
            ).pop('validUntilUtc'),
        ),
        mutate(
            'choice changes',
            lambda settings, row, option, gate: option['changes'][0]['address'].update(
                keyPath=option['changes'][0]['address']['keyPath'] + '\\' + OFFICE_PATH
            ),
        ),
        mutate('gate minimumBuild', lambda settings, row, option, gate: gate.update(minimumBuild=10241)),
        mutate('gate maximumBuild', lambda settings, row, option, gate: gate.update(maximumBuild=26200)),
        mutate('gate editions', lambda settings, row, option, gate: gate.update(editions=['Enterprise'])),
        mutate('gate requirements', lambda settings, row, option, gate: gate.update(requirements=['local-session'])),
        mutate('edge requirement', lambda settings, row, option, gate: raised(gate_with(settings, 'edge'), 'edge')),
        mutate(
            'edge-profile requirement',
            lambda settings, row, option, gate: raised(gate_with(settings, 'edge-profile'), 'edge-profile'),
        ),
        mutate(
            'legacy-edge requirement',
            lambda settings, row, option, gate: without(gate_with(settings, 'legacy-edge'), 'legacy-edge'),
        ),
        mutate(
            'local-session requirement',
            lambda settings, row, option, gate: without(gate_with(settings, 'local-session'), 'local-session'),
        ),
        mutate(
            'office16 requirement',
            lambda settings, row, option, gate: without(gate_with(settings, 'office16'), 'office16'),
        ),
        mutate(
            'office requirement',
            lambda settings, row, option, gate: gate_with(settings, 'office16')['requirements'].append('office'),
        ),
        mutate('unknown requirement', lambda settings, row, option, gate: gate.update(requirements=['office17'])),
        mutate(
            'requirement the app rejects',
            lambda settings, row, option, gate: gate_with(settings, 'edge')['requirements'].append('edge:0:999'),
        ),
        mutate('unknown choice field', lambda settings, row, option, gate: option.update(availabilityHint=[])),
        mutate('schema field', lambda settings, row, option, gate: None, extra),
        mutate(
            'excluded Windows release',
            lambda settings, row, option, gate: [
                item.update(maximumBuild=None)
                for setting in settings
                for item in [setting]
                + [found for choice in setting['options'] for found in choice.get('availability', [])]
            ],
        ),
    ]
