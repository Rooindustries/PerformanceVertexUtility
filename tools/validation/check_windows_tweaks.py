import copy
import json
import re
import sys
from pathlib import Path

from jsonschema import Draft202012Validator


NEVER_IN_FPS_PRESET = {'windows.6ae403065279ea14'}
WINDOWS_RELEASES = {'Win10': (10240, 21999), 'Win11': (22000, None)}


TOP = float('inf')
EDITION_GROUPS = {
    'Pro': ['Professional', 'ProfessionalN', 'ProfessionalEducation', 'ProfessionalEducationN',
            'ProfessionalWorkstation', 'ProfessionalWorkstationN'],
    'Enterprise': ['Enterprise', 'EnterpriseS', 'EnterpriseN', 'EnterpriseSN'],
    'Education': ['Education', 'EducationN'],
    'IoT': ['IoTEnterprise', 'IoTEnterpriseS'],
    'Server': ['ServerStandard', 'ServerDatacenter'],
}
HIVES = {'HKLM': 'localmachine', 'HKCU': 'currentuser', 'HKU': 'users'}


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


def record_needs(record):
    constraints = record.get('sourceConstraints', {})
    extra = constraints.get('additionalGate', {})
    low, high = constraints.get('minimumEdgeMajorVersion', 77), constraints.get('maximumEdgeMajorVersion', 999)
    edge = 'edge:' + str(low) + ':' + str(high)
    found = [
        (edge, constraints.get('requiresInstalledProduct') == 'Microsoft Edge'),
        ('legacy-edge', constraints.get('excludedWhenChromiumEdgeInstalled')),
        ('local-session', constraints.get('excludedInRemoteSession')),
        ('edge-profile:' + str(extra.get('minimumMajorVersion')) + ':999', extra.get('minimumMajorVersion')),
        ('office16', extra.get('contains') == 'Office16'),
    ]
    return [token for token, present in found if present]


def source_needs(source, record):
    office = source['product'] == 'O&O ShutUp10' and 'office' in record['category'].casefold()
    return record_needs(record) + (['office'] if office else [])


def source_regions(root):
    sys.path.insert(0, str(root / 'tools/catalogs'))
    from compile_windows_tweaks import source_inputs
    regions, failures = {}, []
    for _, source in source_inputs(root):
        for index, record in enumerate(source['records']):
            fields = [record.get(key) for key in ('sourceAvailability', 'sourceConstraints')]
            names = {name for field in fields if isinstance(field, dict) for name in field.get('excludedWindows', [])}
            unknown = sorted(names - set(WINDOWS_RELEASES))
            if unknown:
                failures.append('Unknown excluded Windows release ' + ', '.join(unknown) + ': ' + record['id'])
            raw = [gate_tuple(gate, source_needs(source, record)) for gate in record['availability']]
            names -= set(unknown)
            gates = cut([gate for gate in raw if gate[0] <= gate[1]], names)
            regions[(source['product'], record['id'], index)] = {'record': record, 'names': names, 'gates': gates}
    return regions, failures


def same_address(identity, address):
    return (HIVES.get(identity.get('hive')) == address.get('hive', '').casefold() and
            identity.get('path', '').casefold() == address.get('keyPath', '').casefold() and
            identity.get('name', '').casefold() == address.get('valueName', '').casefold())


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
    return bool(not option.get('controls') and option['changes'] and all(
        not any(change.get(key) is not None for key in values) and '{' not in change['address']['keyPath']
        for change in option['changes']))


def writes_to(option, path, name):
    return any(change['address'].get('keyPath', '').casefold().endswith(path) and
               change['address'].get('valueName', '').casefold() == name for change in option['changes'])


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
    edge, profile, tokens = machine
    for need in needs:
        kind, _, bounds = need.partition(':')
        if kind in ('edge', 'edge-profile'):
            low, high = (int(part) for part in bounds.split(':'))
            major = edge if kind == 'edge' else profile
            if major is None or not low <= major <= high:
                return False
        elif kind == 'legacy-edge':
            if edge is not None and edge >= 77:
                return False
        elif need not in tokens and not (need == 'office' and 'office16' in tokens):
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
    for need in needs:
        if need.startswith(kind + ':'):
            low, high = (int(part) for part in need.split(':')[1:])
            found |= {low, high + 1}
        if kind == 'edge' and need == 'legacy-edge':
            found |= {76, 77}
    return found


def first_difference(emitted, row, expected, limits, project):
    gates = emitted + row + expected + [gate for limit in limits for gate in limit]
    builds = {gate[0] for gate in gates} | {gate[1] + 1 for gate in gates if gate[1] < TOP}
    builds |= {low for low, _ in WINDOWS_RELEASES.values()}
    named = {edition for gate in gates for edition in gate[2]} - {'*'}
    editions = sorted({edition[:-1] + '~' if edition.endswith('*') else edition for edition in named} | {'~other'})
    needs = {need for gate in gates for need in gate[3]}
    tokens = {frozenset(need for need in gate[3] if ':' not in need and need != 'legacy-edge') for gate in gates}
    edges = sorted(majors(needs, 'edge'), key=lambda major: major or 0)
    profiles = sorted(majors(needs, 'edge-profile'), key=lambda major: major or 0)
    machines = [(edge, profile, token) for edge in edges for profile in profiles for token in tokens | {frozenset()}]
    points = ((build, edition, machine) for build in sorted(builds) for edition in editions for machine in machines)
    for point in points:
        offered = admits(emitted, point, project) and admits(row, point, project)
        allowed = admits(expected, point, project) and all(admits(limit, point, project) for limit in limits)
        if offered != allowed:
            return offered, point
    return None


def describe(point):
    build, edition, (edge, profile, tokens) = point
    parts = ['build ' + str(build), edition, 'no Edge' if edge is None else 'Edge ' + str(edge)]
    if profile is not None:
        parts.append('Edge profile ' + str(profile))
    return '(' + ', '.join(parts + sorted(tokens)) + ')'


def source_gate_failures(root, catalog, coverage, policies):
    regions, failures = source_regions(root)
    path = root / 'backend/catalogs/sources/verified-settings.json'
    verified = {setting['id']: setting for setting in json.loads(path.read_text(encoding='utf-8'))['settings']}
    chosen = {}
    for record in coverage['records'] + coverage.get('additionalSettings', []):
        region = regions.get((record['product'], record['sourceId'], record['variant']))
        if region is None:
            failures.append('A covered record has no source record: ' + record['sourceId'])
            continue
        selected = [item for option in record['options'] for item in option.get('selections', [])]
        statuses = {option['status'] for option in record['options']}
        if not region['gates'] and (selected or statuses - {'outside-supported-windows-range'}):
            name = record['product'] + '/' + record['sourceId'] + '/' + str(record['variant'])
            failures.append('A source with no supported build left still adds choices: ' + name)
        for item in selected:
            chosen.setdefault((item['settingId'], item['optionId']), []).append(region)
    for setting in catalog['settings']:
        by_id = {option['id']: option for option in setting['options']}
        curated = verified.get(setting['id'], {'options': []})

        def contributors(option):
            twin = by_id.get(option.get('sameAs'), option)
            if any(item['id'] == twin['id'] for item in curated['options']):
                return [(set(), [gate_tuple(curated, [])])]
            regions = chosen.get((setting['id'], twin['id']), [])
            found = [(region['names'], contribution(region, twin)) for region in regions]
            return [(names, gates) for names, gates in found if gates]

        def widened(option):
            found = contributors(option)
            excluded = set().union(*(names for names, _ in found))
            every = [(WINDOWS_RELEASES['Win10'][0], TOP, ('*',), frozenset())]
            return own(option) + cut(every, excluded) if found else []

        def own(option):
            gates = [gate for _, found in contributors(option) for gate in found]
            if writes_to(option, 'policies\\microsoft\\dsh', 'allownewsandinterests'):
                gates = [(22000, end, editions, needs) for _, end, editions, needs in gates if end >= 22000]
            edge = 'policies\\microsoft\\edge'
            reports = ('metricsreportingenabled', 'sendsiteinfotoimproveservices')
            if any(writes_to(option, edge, name) for name in reports):
                gates = [(start, end, editions, frozenset(need.replace('edge:77:87', 'edge:77:88') for need in needs))
                         for start, end, editions, needs in gates]
            if writes_to(option, edge, 'diagnosticdata'):
                gates = [(start, end, editions, frozenset(need for need in needs if not need.startswith('edge:')))
                         for start, end, editions, needs in gates]
                gates = [(start, end, editions, needs | {'edge:122:999'}) for start, end, editions, needs in gates]
            return gates

        def sourced(option):
            gates = own(option)
            for policy in policies:
                if any(policy_matches(change, policy) for change in option['changes']):
                    gates = policy_limited(gates, policy)
            return gates

        found = [gate for option in setting['options'] for _, gates in contributors(option) for gate in gates]
        office = any('office' in gate[3] for gate in found)
        for option in setting['options']:
            target = by_id.get(option.get('replaces'))
            if target is not None:
                project = 'editions'
                if removes(target):
                    expected = widened(target)
                else:
                    expected = own(target)
            elif removes(option):
                expected, project = widened(option), None
            else:
                expected, project = sourced(option), None
            if not expected:
                failures.append('A choice has no source that allows it anywhere: ' + setting['id'] + '/' + option['id'])
                continue
            row = [gate_tuple(setting, setting.get('requirements', []))]
            emitted = [gate_tuple(gate) for gate in option['availability']] if 'availability' in option else row
            limits = [[gate_tuple(curated, [])]] if 'minimumBuild' in curated and not removes(option) else []
            if office:
                limits.append([(WINDOWS_RELEASES['Win10'][0], TOP, ('*',), frozenset(['office']))])
            difference = first_difference(emitted, row, expected, limits, project)
            if difference is None:
                continue
            offered, point = difference
            where = setting['id'] + '/' + option['id'] + ' ' + describe(point)
            if offered:
                failures.append('A choice is offered where none of its sources allows it: ' + where)
            else:
                failures.append('A choice leaves out builds its sources allow: ' + where)
    return failures


def edition_overlap_failures(catalog, exceptions):
    failures = []
    for setting in catalog['settings']:
        for option in setting['options']:
            gates = option.get('availability', [])
            overlaps = any(
                '*' in wildcard['editions'] and '*' not in restricted['editions'] and
                max(setting['minimumBuild'], wildcard['minimumBuild'], restricted['minimumBuild']) <=
                min((build for build in (setting['maximumBuild'], wildcard['maximumBuild'], restricted['maximumBuild']) if build is not None), default=float('inf'))
                for wildcard in gates for restricted in gates
            )
            if overlaps and (setting['id'], option['id']) not in exceptions:
                failures.append('A wildcard overrides an edition restriction for overlapping builds: ' + setting['id'] + '/' + option['id'])
    return failures


def policy_matches(change, policy):
    address = change['address']
    return (all(address.get(field, '').casefold() == policy[field].casefold() for field in ('hive', 'keyPath', 'valueName')) and
            any(change.get(field) is not None for field in ('dword', 'value', 'token', 'bits', 'formula')) and
            ('dword' not in policy or change.get('dword') == policy['dword']))


def edition_allowed(edition, editions):
    return any(edition.casefold().startswith(item[:-1].casefold()) if item.endswith('*') else edition.casefold() == item.casefold() for item in editions)


def policy_gate_failures(catalog, policies):
    failures = []
    for setting in catalog['settings']:
        for option in setting['options']:
            gates = option.get('availability', [{'editions': setting['editions']}])
            for policy in policies:
                if not any(policy_matches(change, policy) for change in option['changes']):
                    continue
                if any(gate.get('minimumBuild', setting.get('minimumBuild', 0)) < policy.get('minimumBuild', 0) for gate in gates):
                    failures.append('A choice Windows ignores before build ' + str(policy['minimumBuild']) + ' is offered there: ' + setting['id'] + '/' + option['id'])
                if any(not edition_allowed(edition, policy['editions']) for gate in gates for edition in gate['editions']):
                    failures.append('A choice Windows ignores on some editions is offered there: ' + setting['id'] + '/' + option['id'])
                equivalent = policy.get('equivalentChoice')
                if not equivalent:
                    continue
                editions = sorted(equivalent.get('editions', ['*']))
                if not any(
                    (any('*' in gate['editions'] for gate in other.get('availability', [{'editions': setting['editions']}])) if editions == ['*']
                     else sorted({edition for gate in other.get('availability', [{'editions': setting['editions']}]) for edition in gate['editions']}) == editions)
                    for other in replacements(setting, option, policy)
                ):
                    failures.append('Editions without ' + option['name'] + ' need the documented equivalent choice: ' + setting['id'])
    return failures


def writes(address, dword):
    return tuple(address.get(field, '').casefold() for field in ('hive', 'keyPath', 'valueName')) + (dword,)


def replacements(setting, option, policy):
    equivalent = policy.get('equivalentChoice')
    if not equivalent:
        return []
    wanted = sorted(writes(item, item['dword']) for item in equivalent['changes']) if 'changes' in equivalent else [writes(option['changes'][0]['address'], equivalent['dword'])]
    return [other for other in setting['options']
            if other.get('replaces') == option['id'] and sorted(writes(change['address'], change.get('dword')) for change in other['changes']) == wanted]


def equivalent_edition_failures(policies, known):
    failures = []
    for policy in policies:
        editions = policy.get('equivalentChoice', {}).get('editions')
        if editions is not None:
            failures.extend('The policy or its equivalent choice must cover ' + edition + ' exactly once: ' + policy['valueName']
                            for edition in known if edition_allowed(edition, policy['editions']) == edition_allowed(edition, editions))
    return failures


def known_edition_failures(policies, known):
    failures = []
    for policy in policies:
        if ('equivalentChoice' in policy) == bool(policy.get('noEquivalent')):
            failures.append('A limited policy needs either the choice that works where Windows ignores it or the reason there is none: ' + policy['valueName'])
        for pattern in policy['editions'] + policy.get('equivalentChoice', {}).get('editions', []):
            if pattern != '*' and not any(edition_allowed(edition, [pattern]) for edition in known):
                failures.append('An edition pattern matches no known Windows edition: ' + pattern + ' in ' + policy['valueName'])
    return failures


def unlimited_failures(catalog, policies, unlimited):
    failures = []
    for item in unlimited:
        if not (item.get('reference') and item.get('quote') and item.get('reason')):
            failures.append('An audited policy that every edition keeps needs its reference, quote and reason: ' + item['valueName'])
        if any(all(item[field].casefold() == policy[field].casefold() for field in ('hive', 'keyPath', 'valueName')) for policy in policies):
            failures.append('A policy cannot be both edition-limited and kept on every edition: ' + item['valueName'])
        setting = next((setting for setting in catalog['settings'] if setting['id'] == item['settingId']), None)
        options = [option for option in (setting or {}).get('options', []) if any(policy_matches(change, dict(item, editions=['*'])) for change in option['changes'])]
        if not options:
            failures.append('An audited policy names no catalog choice that sets it: ' + item['settingId'] + '/' + item['valueName'])
        elif any('*' not in gate['editions'] for option in options for gate in option.get('availability', [{'editions': setting['editions']}])):
            failures.append('An audited policy that every edition keeps is limited by edition: ' + item['settingId'])
    return failures


def per_user_reset_failures(catalog, policies):
    failures = []
    for setting in catalog['settings']:
        for option in setting['options']:
            for policy in policies:
                equivalent = policy.get('equivalentChoice', {})
                if 'changes' not in equivalent or not any(policy_matches(change, policy) for change in option['changes']):
                    continue
                if any(item.get('windowsDefault') is not None for item in equivalent['changes']) and not equivalent.get('windowsDefaultEvidence'):
                    failures.append('A value Windows keeps needs the read that shows it: ' + policy['valueName'])
                wanted = sorted([writes(option['changes'][0]['address'], None)] + [writes(item, item.get('windowsDefault')) for item in equivalent['changes']])
                removers = {other['id'] for other in setting['options'] if [writes(change['address'], change.get('dword')) for change in other['changes']] == [writes(option['changes'][0]['address'], None)]}
                if not any(other.get('replaces') in removers and sorted(writes(change['address'], change.get('dword')) for change in other['changes']) == wanted and
                           sorted({edition for gate in other.get('availability', [{'editions': setting['editions']}]) for edition in gate['editions']}) == sorted(equivalent.get('editions', ['*']))
                           for other in setting['options']):
                    failures.append('Editions with ' + equivalent['name'] + ' need a Use Windows default that removes the policy and puts back what Windows keeps: ' + setting['id'])
    return failures


RESET_NAMES = {'Remove this override', 'Windows default', 'Use Windows default', 'Not configured', 'source-default', 'Return to previous plan', 'Remove boot override'}


def reset_coverage_failures(catalog, known):
    failures = []
    for setting in catalog['settings']:
        for edition in known:
            if not edition_allowed(edition, setting['editions']):
                continue
            offered = [option for option in setting['options'] if any(edition_allowed(edition, gate['editions']) for gate in option.get('availability', [{'editions': setting['editions']}]))]
            resets = [option for option in offered if option['name'] in RESET_NAMES]
            written = {writes(change['address'], None) for option in offered for change in option['changes']}
            covering = [option for option in resets if {writes(change['address'], None) for change in option['changes']} >= written]
            if resets and (not covering or any(option not in covering and not any(other.get('replaces') == option['id'] for other in covering) for option in resets)):
                failures.append('On ' + edition + ', Use Windows default must clear every value the choices offered there write: ' + setting['id'])
                break
    return failures


def home_and_pro_failures(catalog, policies, known):
    failures = []
    for setting in catalog['settings']:
        for option in setting['options']:
            for policy in policies:
                if policy.get('noEquivalent') or not any(policy_matches(change, policy) for change in option['changes']):
                    continue
                for edition in known:
                    if not edition_allowed(edition, policy['editions']) and not any(
                        any(edition_allowed(edition, gate['editions']) for gate in other.get('availability', [{'editions': setting['editions']}]))
                        for other in replacements(setting, option, policy)
                    ):
                        failures.append('Windows ignores ' + policy['valueName'] + ' on ' + edition + ' and the row has no choice that works there instead: ' + setting['id'] + '/' + option['id'])
    return failures


REMOVE_OVERRIDE_ID = 'choice-c4697634bc8964cb'


def windows_default_failures(catalog, values):
    failures = []
    for value in values:
        def kept(change):
            return all(change['address'].get(field, '').casefold() == value[field].casefold() for field in ('hive', 'keyPath', 'valueName'))
        settings = [setting for setting in catalog['settings'] if any(kept(change) for option in setting['options'] for change in option['changes'])]
        if not settings:
            failures.append('A value Windows keeps names no catalog setting: ' + value['keyPath'] + '\\' + value['valueName'])
        for setting in settings:
            for option in setting['options']:
                if any(kept(change) and not any(change.get(field) is not None for field in ('dword', 'value', 'token', 'bits', 'formula')) for change in option['changes']):
                    failures.append('A choice deletes a value Windows keeps: ' + setting['id'] + '/' + option['id'])
            defaults = [option for option in setting['options'] if option['name'] == 'Windows default']
            if [[change.get('dword') if kept(change) else None for change in option['changes']] for option in defaults] != [[value['dword']]]:
                failures.append('Windows default must write the value Windows keeps: ' + setting['id'])
            elif defaults[0]['id'] != REMOVE_OVERRIDE_ID:
                failures.append('Windows default must keep the choice ID that saved choices and profiles use: ' + setting['id'])
    return failures


def check(root):
    failures = []
    catalog = json.loads((root / 'backend/catalogs/windows-tweaks.json').read_text(encoding='utf-8'))
    schema = json.loads((root / 'backend/contracts/roo-industries-backend-contracts.schema.json').read_text(encoding='utf-8'))
    validator = Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/windowsTweaksCatalog'})
    settings = catalog['settings']
    policy_editions = json.loads((root / 'backend/catalogs/windows-policy-editions.json').read_text(encoding='utf-8'))
    exceptions = {(item['settingId'], item['optionId']) for item in policy_editions['allowedOverlaps'] if item.get('reference') and item.get('quote') and item.get('reason')}
    failures.extend(edition_overlap_failures(catalog, exceptions))
    failures.extend('A removal limit must be below the checked-through build: ' + setting['id'] for setting in settings
                    if any(build is not None and build >= catalog['checkedThroughBuild'] for build in [setting['maximumBuild']] + [gate['maximumBuild'] for option in setting['options'] for gate in option.get('availability', [])]))
    wildcard = {'minimumBuild': 10240, 'maximumBuild': 26100, 'editions': ['*']}
    restricted = {'minimumBuild': 26100, 'maximumBuild': 26200, 'editions': ['Enterprise']}
    fixture = {'settings': [{'id': 'fixture', 'minimumBuild': 10240, 'maximumBuild': 26200, 'options': [{'id': 'blocked', 'availability': [wildcard, restricted]}]}]}
    if not edition_overlap_failures(fixture, set()):
        failures.append('Edition overlap check must reject a shared inclusive build endpoint.')
    if edition_overlap_failures(fixture, {('fixture', 'blocked')}):
        failures.append('Edition overlap check must allow an explicitly reviewed choice.')
    if not edition_overlap_failures(fixture, {('fixture', 'another-choice')}):
        failures.append('Edition overlap exceptions must not cover other choices of a setting.')
    restricted['minimumBuild'] = 26101
    if edition_overlap_failures(fixture, set()):
        failures.append('Edition overlap check must allow disjoint build ranges.')
    failures.extend(policy_gate_failures(catalog, policy_editions['policies']))
    policy = {'hive': 'LocalMachine', 'keyPath': 'Fixture', 'valueName': 'Level', 'dword': 0, 'editions': ['Enterprise*'], 'equivalentChoice': {'dword': 1}}
    address = {'hive': 'LocalMachine', 'keyPath': 'fixture', 'valueName': 'level'}
    def gated(editions, extra=()):
        options = [{'id': 'off', 'name': 'Off', 'changes': [{'address': address, 'dword': 0}], 'availability': [{'editions': editions}]}, *extra]
        return {'settings': [{'id': 'fixture', 'editions': ['*'], 'options': options}]}
    required = {'id': 'required', 'name': 'Required', 'changes': [{'address': address, 'dword': 1}], 'replaces': 'off', 'availability': [{'editions': ['*']}]}
    if not policy_gate_failures(gated(['*'], [required]), [policy]):
        failures.append('Policy edition check must reject a limited value offered on every edition.')
    if not policy_gate_failures(gated(['Enterprise', 'Professional'], [required]), [policy]):
        failures.append('Policy edition check must reject a limited value offered on an edition outside its families.')
    if policy_gate_failures(gated(['Enterprise', 'EnterpriseS', 'Enterprise*'], [required]), [policy]):
        failures.append('Policy edition check must allow a limited value inside its edition families.')
    if not policy_gate_failures(gated(['Enterprise']), [policy]):
        failures.append('Policy edition check must require the documented equivalent choice on other editions.')
    if policy_gate_failures(gated(['Enterprise'], [required, {'id': 'full', 'name': 'Full', 'changes': [{'address': address, 'dword': 3}], 'availability': [{'editions': ['*']}]}, {'id': 'remove', 'name': 'Remove', 'changes': [{'address': address, 'dword': None}]}]), [policy]):
        failures.append('Policy edition check must leave other values and override removal on every edition.')
    if not policy_gate_failures(gated(['Enterprise'], [dict(required, replaces=None), dict(required, id='linked', changes=[{'address': address, 'dword': 3}])]), [policy]):
        failures.append('Policy edition check must require the equivalent value on the choice that replaces the limited one.')
    known = policy_editions['knownEditions']
    failures.extend(home_and_pro_failures(catalog, policy_editions['policies'], known))
    failures.extend(known_edition_failures(policy_editions['policies'], known))
    failures.extend(unlimited_failures(catalog, policy_editions['policies'], policy_editions['unlimited']))
    newer = dict(policy, minimumBuild=17134)
    def built(minimum):
        return {'settings': [{'id': 'fixture', 'editions': ['*'], 'minimumBuild': 10240, 'options': [{'id': 'off', 'name': 'Off', 'changes': [{'address': address, 'dword': 0}],
                                                                                                   'availability': [{'minimumBuild': minimum, 'editions': ['Enterprise']}]}, required]}]}
    if not policy_gate_failures(built(10240), [newer]):
        failures.append('Policy edition check must reject a limited value offered on builds before the policy works.')
    if policy_gate_failures(built(17134), [newer]):
        failures.append('Policy edition check must accept a limited value offered from the build the policy works on.')
    if known_edition_failures([dict(policy, noEquivalent='fixture reason')], known) == [] or known_edition_failures([{key: value for key, value in policy.items() if key != 'equivalentChoice'}], known) == []:
        failures.append('Known edition check must require exactly one of an equivalent choice or the reason there is none.')
    if not known_edition_failures([dict(policy, editions=['Enterprize*'])], known):
        failures.append('Known edition check must reject an edition pattern that matches no known edition.')
    if known_edition_failures([policy], known):
        failures.append('Known edition check must accept a policy with an equivalent choice and known editions.')
    lock = {'settingId': 'fixture', 'hive': 'LocalMachine', 'keyPath': 'Fixture', 'valueName': 'Level', 'reference': 'fixture', 'quote': 'fixture', 'reason': 'fixture'}
    if unlimited_failures(gated(['*']), [], [lock]):
        failures.append('Audited policy check must accept a value every edition keeps.')
    if not unlimited_failures(gated(['Enterprise']), [], [lock]):
        failures.append('Audited policy check must reject a value it keeps on every edition that the catalog limits.')
    if not unlimited_failures(gated(['*']), [policy], [lock]):
        failures.append('Audited policy check must reject a value that is also edition-limited.')
    if not unlimited_failures(gated(['*']), [], [dict(lock, quote='')]):
        failures.append('Audited policy check must require the quote from the reference.')
    if not unlimited_failures(gated(['*']), [], [dict(lock, valueName='Other')]):
        failures.append('Audited policy check must find the catalog choice that sets the value.')
    replacement = dict(required, replaces='off', availability=[{'editions': ['Core*', 'Professional*', 'Cloud*', 'Education*', 'IoTEnterprise*', 'Server*']}])
    if not home_and_pro_failures(gated(['Enterprise']), [policy], known):
        failures.append('Home and Pro check must reject a limited row with nothing that works on Home and Pro.')
    if home_and_pro_failures(gated(['Enterprise']), [dict(policy, noEquivalent='fixture reason')], known):
        failures.append('Home and Pro check must skip a listed known gap.')
    if home_and_pro_failures(gated(['Enterprise'], [replacement]), [policy], known):
        failures.append('Home and Pro check must accept a choice that replaces the limited one on Home and Pro.')
    if not home_and_pro_failures(gated(['Enterprise'], [dict(replacement, replaces=None)]), [policy], known):
        failures.append('Home and Pro check must require the working choice to replace the limited one.')
    if not home_and_pro_failures(gated(['Enterprise'], [dict(replacement, availability=[{'editions': ['Core*', 'Professional*']}])]), [policy], known):
        failures.append('Home and Pro check must cover Windows 11 SE too.')
    if not home_and_pro_failures(gated(['Enterprise'], [dict(replacement, changes=[{'address': address, 'dword': 3}])]), [policy], known):
        failures.append('Home and Pro check must require the replacing choice to write the documented equivalent.')
    if not home_and_pro_failures(gated(['Enterprise'], [replacement]), [{key: value for key, value in policy.items() if key != 'equivalentChoice'}], known):
        failures.append('Home and Pro check must require a documented equivalent for a limited policy outside the listed gaps.')
    personal = {'hive': 'LocalMachine', 'keyPath': 'Fixture', 'valueName': 'Tips', 'dword': 1, 'editions': ['Enterprise*'],
                'equivalentChoice': {'name': 'On for this user', 'editions': ['Core*', 'Professional*'],
                                     'changes': [{'hive': 'CurrentUser', 'keyPath': 'Fixture', 'valueName': name, 'dword': 0} for name in ('First', 'Second')]}}
    tips = {'hive': 'LocalMachine', 'keyPath': 'fixture', 'valueName': 'tips'}
    def switches(editions, names=('First', 'Second'), dword=0, replaces='on', identifier='personal'):
        return {'id': identifier, 'name': 'On for this user', 'changes': [{'address': {'hive': 'CurrentUser', 'keyPath': 'fixture', 'valueName': name}, 'dword': dword} for name in names],
                'replaces': replaces, 'availability': [{'editions': editions}]}
    def limited_tips(*extra):
        return {'settings': [{'id': 'fixture', 'editions': ['*'], 'options': [{'id': 'on', 'name': 'On', 'changes': [{'address': tips, 'dword': 1}], 'availability': [{'editions': ['Enterprise*']}]}, *extra]}]}
    if not policy_gate_failures(limited_tips(), [personal]):
        failures.append('Policy edition check must require the per-user equivalent choice on other editions.')
    if policy_gate_failures(limited_tips(switches(['Core*', 'Professional*'])), [personal]):
        failures.append('Policy edition check must accept the per-user equivalent choice on its editions.')
    if not policy_gate_failures(limited_tips(switches(['*'])), [personal]):
        failures.append('Policy edition check must reject a per-user equivalent offered where the policy works.')
    if not policy_gate_failures(limited_tips(switches(['Core*', 'Professional*'], ('First',))), [personal]):
        failures.append('Policy edition check must require every per-user switch.')
    if not policy_gate_failures(limited_tips(switches(['Core*', 'Professional*'], dword=1)), [personal]):
        failures.append('Policy edition check must require the per-user switches turned off.')
    if not policy_gate_failures(limited_tips(switches(['Core*', 'Professional*'], replaces=None), switches(['Core*', 'Professional*'], dword=1, identifier='linked')), [personal]):
        failures.append('Policy edition check must require the per-user switches on the choice that replaces the limited one.')
    failures.extend(equivalent_edition_failures(policy_editions['policies'], known))
    if not equivalent_edition_failures([personal], known):
        failures.append('Equivalent edition check must reject a choice that leaves Windows 11 SE with neither way.')
    if not equivalent_edition_failures([dict(personal, equivalentChoice=dict(personal['equivalentChoice'], editions=['*']))], known):
        failures.append('Equivalent edition check must reject a choice offered where the policy works.')
    if equivalent_edition_failures([dict(personal, editions=['Enterprise*', 'Education*', 'IoTEnterprise*', 'Server*'], equivalentChoice=dict(personal['equivalentChoice'], editions=['Core*', 'Professional*', 'Cloud*']))], known):
        failures.append('Equivalent edition check must accept a policy and choice that split every edition.')
    if not equivalent_edition_failures([dict(personal, editions=['Enterprise*', 'Education*', 'IoTEnterprise*', 'Server*'], equivalentChoice=dict(personal['equivalentChoice'], editions=['Core*', 'Professional*', 'Cloud*', 'ServerRdsh']))], known):
        failures.append('Equivalent edition check must reject a choice that overlaps the policy on Enterprise multi-session.')
    failures.extend(reset_coverage_failures(catalog, known))
    failures.extend(per_user_reset_failures(catalog, policy_editions['policies']))
    kept = dict(personal, equivalentChoice=dict(personal['equivalentChoice'], windowsDefaultEvidence='fixture read',
                                                changes=[personal['equivalentChoice']['changes'][0], dict(personal['equivalentChoice']['changes'][1], windowsDefault=1)]))
    remover = {'id': 'remove', 'name': 'Remove this override', 'changes': [{'address': tips, 'dword': None}]}
    def reset_row(second, replaces='remove'):
        return {'id': 'personal-remove', 'name': 'Remove this override', 'replaces': replaces, 'availability': [{'editions': ['Core*', 'Professional*']}],
                'changes': [{'address': tips, 'dword': None}, {'address': {'hive': 'CurrentUser', 'keyPath': 'fixture', 'valueName': 'First'}, 'dword': None},
                            {'address': {'hive': 'CurrentUser', 'keyPath': 'fixture', 'valueName': 'Second'}, 'dword': second}]}
    if per_user_reset_failures(limited_tips(switches(['Core*', 'Professional*']), remover, reset_row(1)), [kept]):
        failures.append('Per-user reset check must accept a reset that writes back the value Windows keeps.')
    if not per_user_reset_failures(limited_tips(switches(['Core*', 'Professional*']), remover, reset_row(None)), [kept]):
        failures.append('Per-user reset check must reject a reset that deletes a value Windows keeps.')
    if not per_user_reset_failures(limited_tips(switches(['Core*', 'Professional*']), remover, reset_row(1, None)), [kept]):
        failures.append('Per-user reset check must require the reset to replace the policy-only one.')
    if not per_user_reset_failures(limited_tips(switches(['Core*', 'Professional*']), remover, reset_row(1, 'on')), [kept]):
        failures.append('Per-user reset check must reject a reset that replaces a choice other than the policy-only reset.')
    if not per_user_reset_failures(limited_tips(switches(['Core*', 'Professional*']), remover, reset_row(1)), [dict(kept, equivalentChoice=dict(kept['equivalentChoice'], windowsDefaultEvidence=''))]):
        failures.append('Per-user reset check must require the read that shows a value Windows keeps.')
    policy_off = {'address': tips, 'dword': None}
    switches_off = [{'address': {'hive': 'CurrentUser', 'keyPath': 'fixture', 'valueName': name}, 'dword': None} for name in ('First', 'Second')]
    def resettable(*extra):
        return {'settings': [{'id': 'fixture', 'editions': ['*'], 'options': [{'id': 'remove', 'name': 'Remove this override', 'changes': [policy_off]}, *extra]}]}
    personal_choice = switches(['Core*', 'Professional*'])
    if not reset_coverage_failures(resettable(personal_choice), known):
        failures.append('Reset coverage check must reject a Windows default that leaves a Home and Pro choice in place.')
    if reset_coverage_failures(resettable(personal_choice, {'id': 'personal-remove', 'name': 'Remove this override', 'changes': [policy_off, *switches_off], 'replaces': 'remove', 'availability': [{'editions': ['Core*', 'Professional*']}]}), known):
        failures.append('Reset coverage check must accept a Home and Pro Windows default that replaces the policy-only one.')
    if not reset_coverage_failures(resettable(personal_choice, {'id': 'personal-remove', 'name': 'Remove this override', 'changes': [policy_off, *switches_off], 'availability': [{'editions': ['Core*', 'Professional*']}]}), known):
        failures.append('Reset coverage check must reject a narrower Windows default that nothing replaces.')
    if reset_coverage_failures(resettable({'id': 'on', 'name': 'On', 'changes': [{'address': tips, 'dword': 1}]}), known):
        failures.append('Reset coverage check must accept a Windows default that clears the value the row writes.')
    windows_defaults = json.loads((root / 'backend/catalogs/windows-default-values.json').read_text(encoding='utf-8'))['values']
    failures.extend(windows_default_failures(catalog, windows_defaults))
    kept = {'hive': 'LocalMachine', 'keyPath': 'Fixture', 'valueName': 'value', 'dword': 0}
    def stock(*options):
        return {'settings': [{'id': 'fixture', 'options': [{'id': identifier, 'name': name, 'changes': [{'address': {'hive': 'LocalMachine', 'keyPath': 'fixture', 'valueName': 'VALUE'}, 'dword': dword}]} for identifier, name, dword in options]}]}
    if not windows_default_failures(stock((REMOVE_OVERRIDE_ID, 'Remove this override', None), ('on', 'On (1)', 1)), [kept]):
        failures.append('Windows default check must reject a choice that deletes a value Windows keeps.')
    if not windows_default_failures(stock(('choice-95a6ed84299d0109', 'Windows default', 0), ('on', 'On (1)', 1)), [kept]):
        failures.append('Windows default check must reject a Windows default with a new choice ID.')
    if not windows_default_failures(stock((REMOVE_OVERRIDE_ID, 'Windows default', 1), ('on', 'Off (0)', 0)), [kept]):
        failures.append('Windows default check must reject a Windows default that writes another value.')
    if windows_default_failures(stock((REMOVE_OVERRIDE_ID, 'Windows default', 0), ('on', 'On (1)', 1)), [kept]):
        failures.append('Windows default check must allow a Windows default that writes the value Windows keeps.')
    if not windows_default_failures(stock((REMOVE_OVERRIDE_ID, 'Windows default', 0)), [dict(kept, valueName='other')]):
        failures.append('Windows default check must reject a value Windows keeps that names no setting.')
    powers = [setting for setting in settings if any(control['address']['kind'] == 'hibernation' for option in setting['options'] for control in option.get('controls', []))]
    modes = [setting for setting in powers if any('mode' in control['value'] for option in setting['options'] for control in option.get('controls', []))]
    startup = [setting for setting in powers if any('fastStartup' in control['value'] for option in setting['options'] for control in option.get('controls', []))]
    if len(modes) != 1 or len(startup) != 1:
        failures.append('Hibernation mode and Fast Startup must each have one shared setting.')
    for setting in settings:
        for option in setting['options']:
            if option['name'] == 'Source value' or option['name'].startswith('Set ') and ' value to ' in option['name']:
                failures.append('A choice must show its meaning or actual value: ' + setting['id'])
            for change in option['changes']:
                address = change['address']
                if change.get('formula', '').startswith('menu-') and 'RAM' in option['name']:
                    failures.append('A menu command must not be labeled as a memory formula: ' + setting['id'])
                if address['hive'] == 'LocalMachine' and address['keyPath'].casefold() == r'SYSTEM\CurrentControlSet\Control\Session Manager\Power'.casefold() and address['valueName'].casefold() == 'hiberbootenabled':
                    failures.append('Fast Startup must share native power ownership, not a separate registry writer.')
    bad_cases = []
    registry = next(index for index, setting in enumerate(settings) if setting['options'][0]['changes'])
    native = next(index for index, setting in enumerate(settings) if setting['options'][0].get('controls'))
    bad = copy.deepcopy(catalog); del bad['settings'][registry]['options'][0]['changes'][0]['dword']; bad_cases.append(('missing desired registry value', bad))
    bad = copy.deepcopy(catalog); bad['settings'][registry]['options'][0]['changes'][0].update(dword=1, token={'name': 'field', 'value': 'on'}); bad_cases.append(('contradictory registry encodings', bad))
    bad = copy.deepcopy(catalog); del bad['settings'][native]['options'][0]['controls'][0]['value']; bad_cases.append(('missing native value', bad))
    bad = copy.deepcopy(catalog); bad['settings'][native]['options'][0]['controls'][0]['address']['kind'] = 'unreviewed-command'; bad_cases.append(('unknown native executor', bad))
    bad = copy.deepcopy(catalog); bad['settings'][registry]['options'][0]['changes'] = []; bad_cases.append(('empty setting operation', bad))
    for name, invalid in bad_cases:
        if validator.is_valid(invalid):
            failures.append('Catalog negative control accepted ' + name)
    coverage = json.loads((root / 'backend/catalogs/windows-tweak-coverage.json').read_text(encoding='utf-8'))
    failures.extend(source_gate_failures(root, catalog, coverage, policy_editions['policies']))
    unbounded = copy.deepcopy(catalog)
    for setting in unbounded['settings']:
        setting['maximumBuild'] = None
        for gate in (gate for option in setting['options'] for gate in option.get('availability', [])):
            gate['maximumBuild'] = None
    if not source_gate_failures(root, unbounded, coverage, policy_editions['policies']):
        failures.append('Excluded Windows check must reject a Windows 11 excluded record with no build limit.')
    for name, change in (('one edition', {'editions': ['Enterprise']}), ('no app requirement', {'requirements': []})):
        edited = copy.deepcopy(catalog)
        for option in (option for setting in edited['settings'] for option in setting['options']):
            for gate in option.get('availability', []):
                gate.update(change)
        if not source_gate_failures(root, edited, coverage, policy_editions['policies']):
            failures.append('Source gate check must reject every choice limited to ' + name + '.')
    lowered = copy.deepcopy(catalog)
    older = lambda found: 'edge:' + str(int(found.group(1)) - 1)
    for option in (option for setting in lowered['settings'] for option in setting['options']):
        for gate in option.get('availability', []):
            gate['requirements'] = [re.sub(r'^edge:(\d+)', older, need) for need in gate.get('requirements', [])]
    if not source_gate_failures(root, lowered, coverage, policy_editions['policies']):
        failures.append('Source gate check must reject an Edge version below what the sources allow.')
    capped = copy.deepcopy(catalog)
    for setting in capped['settings']:
        setting['maximumBuild'] = 21999
    if not source_gate_failures(root, capped, coverage, policy_editions['policies']):
        failures.append('Source gate check must reject a row limit that hides builds the sources allow.')
    expected = {'O&O ShutUp10': 376, 'WPD': 110, 'Gaming toggles': 79, 'Chris Titus Tech WinUtil': 67}
    actual = {product: sum(record['product'] == product for record in coverage['records']) for product in expected}
    if actual != expected:
        failures.append('Pinned source inventory coverage changed: ' + str(actual))
    if any(option['status'] == 'implemented' and option['remainingEffects'] for record in coverage['records'] for option in record['options']):
        failures.append('A source control with unresolved effects cannot be marked implemented.')
    feature_facts = json.loads((root / 'backend/catalogs/windows-source-features.json').read_text(encoding='utf-8'))
    expected_features = {item['id'] for item in feature_facts['linkedEffects'] + feature_facts['features']}
    if {item['id'] for item in coverage['features']} != expected_features:
        failures.append('Linked effects and additional source features must remain in the coverage inventory.')
    settings_by_id = {item['id']: item for item in settings}
    preset_ids = {item['id'] for item in catalog['presets']}
    fps_source = root / 'backend/catalogs/fps-preset.json'
    fps = next((item for item in catalog['presets'] if item['id'] == 'fps-boost'), None)
    if fps_source.exists() != (fps is not None):
        failures.append('The fps-boost preset must exist exactly when backend/catalogs/fps-preset.json does.')
    if fps is not None:
        measured = json.loads(fps_source.read_text(encoding='utf-8'))['selections']
        if [(item['settingId'], item['optionId']) for item in measured] != [(item['settingId'], item['optionId']) for item in fps['selections']]:
            failures.append('The fps-boost preset must list exactly the measured winners.')
        if any(item['settingId'] in NEVER_IN_FPS_PRESET for item in measured):
            failures.append('The fps-boost preset includes a setting that must never ship in it (it breaks the PC after a reboot).')
        for item in measured:
            option_ids = {option['id'] for option in settings_by_id.get(item['settingId'], {}).get('options', [])}
            if item['optionId'] not in option_ids or not item.get('evidence'):
                failures.append('An FPS preset choice needs a real catalog option and benchmark evidence: ' + item['settingId'])
    for feature in coverage['features']:
        if feature['status'] == 'shared-settings' and (not feature.get('settings') or any(identifier not in settings_by_id for identifier in feature['settings'])):
            failures.append('A shared source feature must reference real setting resources: ' + feature['id'])
        if feature['status'] == 'shared-preset' and feature.get('implementation') not in preset_ids:
            failures.append('A grouped source feature must reference a real preset: ' + feature['id'])
    windows_types = json.loads((root / 'backend/catalogs/windows-value-types.json').read_text(encoding='utf-8'))['values']
    failures.extend(windows_type_failures(catalog, windows_types))
    text = {'hive': 'CurrentUser', 'keyPath': 'Fixture', 'valueName': 'Delay', 'type': 'REG_SZ'}
    def typed(*options, presets=()):
        address = {'hive': 'CurrentUser', 'keyPath': 'fixture', 'valueName': 'DELAY'}
        return {'settings': [{'id': 'fixture', 'options': [dict({'id': identifier, 'name': identifier, 'changes': [dict({'address': address}, **write)]}, **extra) for identifier, write, extra in options]}],
                'presets': [{'id': preset, 'selections': [{'settingId': 'fixture', 'optionId': choice}]} for preset, choice in presets]}
    one = {'dword': None, 'value': {'name': 'Delay', 'type': 1, 'bytes': 'MQAAAA=='}}
    if not windows_type_failures(typed(('number', {'dword': 1}, {})), [text]):
        failures.append('Windows type check must reject a number written where Windows keeps text.')
    if windows_type_failures(typed(('text', one, {}), ('removal', {'dword': None}, {})), [text]):
        failures.append('Windows type check must allow text and removal where Windows keeps text.')
    if not windows_type_failures(typed(('text', one, {})), [dict(text, valueName='other')]):
        failures.append('Windows type check must reject a value type that names no setting.')
    if windows_type_failures(typed(('text', one, {}), ('twin', one, {'sameAs': 'text'}), presets=[('picks-text', 'text')]), [text]):
        failures.append('Windows type check must allow a hidden choice that writes what its visible twin writes.')
    if not windows_type_failures(typed(('text', one, {}), ('twin', {'dword': None, 'value': dict(one['value'], bytes='MAAAAA==')}, {'sameAs': 'text'})), [text]):
        failures.append('Windows type check must reject a hidden choice that writes something else.')
    if not windows_type_failures(typed(('text', one, {}), ('twin', one, {'sameAs': 'text'}), presets=[('picks-twin', 'twin')]), [text]):
        failures.append('Windows type check must reject a preset that picks a hidden choice.')
    failures.extend(label_failures(root, catalog))
    stated = re.search(r'catalog contains ([\d,]+) setting resources and ([\d,]+) presets derived from ([\d,]+)\s+version/control records', (root / 'docs/windows-tweaks.md').read_text(encoding='utf-8'))
    actual_counts = (len(settings), len(catalog['presets']), len(coverage['records']))
    if stated and tuple(int(value.replace(',', '')) for value in stated.groups()) != actual_counts:
        failures.append('docs/windows-tweaks.md states catalog counts ' + ', '.join(stated.groups()) + ' but the catalog has ' + ', '.join(format(value, ',') for value in actual_counts))
    return failures


REGISTRY_TYPES = {'REG_SZ': 1, 'REG_BINARY': 3}


def windows_type_failures(catalog, values):
    failures = []
    for value in values:
        def kept(change):
            return all(change['address'].get(field, '').casefold() == value[field].casefold() for field in ('hive', 'keyPath', 'valueName'))
        settings = [setting for setting in catalog['settings'] if any(kept(change) for option in setting['options'] for change in option['changes'])]
        if not settings:
            failures.append('A value type Windows keeps names no catalog setting: ' + value['keyPath'] + '\\' + value['valueName'])
        for setting in settings:
            for option in setting['options']:
                for change in option['changes']:
                    written = change.get('value', {}).get('type') if change.get('value') else 4 if change.get('dword') is not None else None
                    if kept(change) and (written != REGISTRY_TYPES[value['type']] if written is not None else any(change.get(field) is not None for field in ('token', 'bits', 'formula'))):
                        failures.append('A choice writes a different registry type than Windows keeps (' + value['type'] + '): ' + setting['id'] + '/' + option['id'])
    for setting in catalog['settings']:
        options = {option['id']: option for option in setting['options']}
        for option in setting['options']:
            twin = options.get(option.get('sameAs'))
            if 'sameAs' in option and (twin is None or 'sameAs' in twin or twin['changes'] != option['changes'] or twin.get('controls') != option.get('controls') or twin.get('availability') != option.get('availability')):
                failures.append('A hidden choice must write exactly what its visible twin writes: ' + setting['id'] + '/' + option['id'])
    hidden = {(setting['id'], option['id']) for setting in catalog['settings'] for option in setting['options'] if 'sameAs' in option}
    for preset in catalog['presets']:
        if any((item['settingId'], item['optionId']) in hidden for item in preset['selections']):
            failures.append('A preset picks a hidden choice instead of its visible twin: ' + preset['id'])
    return failures


def label_failures(root, catalog):
    presentation = json.loads((root / 'docs/internal/frontend/RooIndustries.OptimizationSuite.App/Assets/Tweaks/presentation.json').read_text(encoding='utf-8'))
    unreadable, numbered, sections = [], [], {}
    for setting in catalog['settings']:
        entry = presentation.get(setting['id'], {})
        name = (entry.get('name') or setting['name']).strip()
        if not re.match(r'^(?:[A-Za-z0-9]|"[A-Za-z0-9])', name):
            unreadable.append(setting['id'] + ' ' + repr(name))
        for option in setting['options']:
            label = (entry.get('choices') or {}).get(option['id'], option['name'])
            if re.fullmatch(r'Value -?\d+(?: \(.*\))?', label):
                numbered.append(setting['id'] + ' ' + label)
        sections.setdefault((entry.get('section', 'windows'), name.casefold()), []).append(setting['id'])
    duplicates = [key[1] + ' in ' + key[0] + ': ' + ', '.join(members) for key, members in sections.items() if len(members) > 1]
    failures = []
    if unreadable:
        failures.append(str(len(unreadable)) + ' setting names are empty or start with punctuation: ' + '; '.join(unreadable[:5]))
    if numbered:
        failures.append(str(len(numbered)) + ' choices are labelled only as a bare value number: ' + '; '.join(numbered[:5]))
    if duplicates:
        failures.append(str(len(duplicates)) + ' setting names repeat within a section: ' + '; '.join(duplicates[:5]))
    return failures


if __name__ == '__main__':
    errors = check(Path(__file__).resolve().parents[2])
    print(json.dumps({'failures': errors}))
    raise SystemExit(bool(errors))
