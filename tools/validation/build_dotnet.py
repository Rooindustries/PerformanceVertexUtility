from concurrent.futures import ThreadPoolExecutor
from functools import cache
import os
from pathlib import Path, PurePosixPath
import posixpath
import subprocess
import sys
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[2]
EXCLUDED = {
    'docs/internal/frontend/RooIndustries.OptimizationSuite.App/RooIndustries.OptimizationSuite.App.csproj': 'WinUI XAML compilation runs only on Windows; tools/scripts/Build-Frontend.ps1 builds it there.',
    'tools/validation/Release/ReleaseHostFixture/ReleaseHostFixture.csproj': 'Each scenario builds it with its own -p:FixtureProgram source.',
    'tools/validation/Release/TimerInterruption/TimerInterruption.csproj': 'Test-TimerWriteInterruption.ps1 publishes it into its fixture install with release-mode Optimizer.Core.',
    'tools/validation/BugReportE2E/applog/Roo70LogProof.csproj': 'Requires the original-frame RooIndustriesBindingFile; Invoke-BugReportE2E.ps1 builds the selected native scenario explicitly.',
    'tools/validation/BugReportE2E/desktop/RenderedBugReport.csproj': 'Requires the original-frame RooIndustriesBindingFile and Windows WinUI; Invoke-BugReportE2E.ps1 builds the selected native scenario explicitly.',
}
SERIAL_PROPERTIES = {'outputpath', 'outdir', 'baseoutputpath', 'intermediateoutputpath', 'baseintermediateoutputpath', 'initialbaseintermediateoutputpath', 'initialmsbuildprojectextensionspath', 'projectassetsfile', 'restoreoutputpath', 'artifactspath', 'useartifactsoutput', 'nugetpropsfile'}
SERIAL_PREFIXES = ('custombefore', 'customafter', 'directorybuild', 'directorypackages', 'msbuildprojectextensions', 'msbuilduserextensions')
SERIAL_ELEMENTS = {'import', 'sdk', 'target'}
UNSHARED_ELEMENTS = {'outputtype', 'enablecomhosting', 'useijwhost'}
DIRECTORY_FILES = {'directory.build.props', 'directory.build.targets', 'directory.build.rsp', 'directory.packages.props'}
SHARED_ELEMENTS = {'Project', 'PropertyGroup', 'EnableNETAnalyzers', 'AnalysisLevel'}
UNREADABLE = (ElementTree.ParseError, LookupError, OSError, ValueError)


@cache
def directory_imports(folder):
    try:
        files = [folder / name for name in os.listdir(folder) if name.lower() in DIRECTORY_FILES]
        elements = [element for file in files for element in ElementTree.parse(file).iter()]
    except UNREADABLE:
        return True
    return any(element.tag not in SHARED_ELEMENTS or element.attrib for element in elements) or folder.parent != folder and directory_imports(folder.parent)


def overrides(name):
    name = name.lower().lstrip('_')
    return name in SERIAL_PROPERTIES or name.startswith(SERIAL_PREFIXES)


def overlaps(folder, other):
    return folder == other or folder in other.parents or other in folder.parents


def plan(projects):
    references = {project: set() for project in projects}
    serial = set()
    unshared = set()
    for project in projects:
        if directory_imports((ROOT / project).parent) or (ROOT / f'{project}.user').exists():
            serial.add(project)
        try:
            root = ElementTree.parse(ROOT / project).getroot()
        except UNREADABLE:
            serial.add(project)
            continue
        root_attrs = {key.lower(): value for key, value in root.attrib.items()}
        if root_attrs.get('sdk', '').lower() != 'microsoft.net.sdk':
            serial.add(project)
        for element in root.iter():
            tag = element.tag.rpartition('}')[2].lower()
            if tag in SERIAL_ELEMENTS or overrides(tag):
                serial.add(project)
            if tag in UNSHARED_ELEMENTS:
                unshared.add(project)
            if tag != 'projectreference':
                continue
            attrs = {key.lower(): value for key, value in element.attrib.items()}
            include = attrs.get('include', '').replace('\\', '/')
            reference = posixpath.normpath(posixpath.join(posixpath.dirname(project), include))
            references[project].add(reference)
            if set(attrs) != {'include'} or len(element) or reference not in references or any(c in include for c in '$@%*?;'):
                serial.add(project)
    if any(overrides(name) for name in os.environ):
        serial.update(projects)
    folders = {project: PurePosixPath(project).parent for project in projects}
    serial.update(project for project in projects if any(other != project and overlaps(folders[project], folders[other]) for other in projects))
    serial.update(project for project in projects if references[project] & unshared)
    while tainted := {project for project in projects if references[project] & serial} - serial:
        serial |= tainted
    waves = []
    built = set()
    pending = [project for project in projects if project not in serial]
    while pending:
        wave = [project for project in pending if references[project] <= built]
        if not wave:
            serial.update(pending)
            break
        waves.append(wave)
        built.update(wave)
        pending = [project for project in pending if project not in built]
    return waves, [project for project in projects if project in serial], references


def main():
    listed = subprocess.check_output(['git', 'ls-files', '-z', '--', '*.csproj'], cwd=ROOT).decode()
    projects = [project for project in listed.split('\0') if project]
    failures = [f'{project}: excluded project is no longer tracked' for project in EXCLUDED if project not in projects]
    dotnet = os.environ.get('DOTNET', 'dotnet')
    results = {}

    def build(project, *options):
        results[project] = subprocess.run([dotnet, 'build', project, '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '-nologo', '-verbosity:quiet', *options], cwd=ROOT, capture_output=True, text=True)

    waves, serial, references = plan([project for project in projects if project not in EXCLUDED])
    stale = set()
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for wave in waves:
            ready = [project for project in wave if not references[project] & stale]
            serial += [project for project in wave if project not in ready]
            list(pool.map(lambda project: build(project, '--no-dependencies', '-p:RestoreRecursive=false'), ready))
            stale.update(project for project in wave if project not in ready or results[project].returncode)
    for project in serial:
        build(project)
    for project in projects:
        if project in EXCLUDED:
            print(f'skip {project}: {EXCLUDED[project]}')
            continue
        result = results[project]
        if result.returncode:
            failures.append(f'{project}: build failed')
            print(f'FAILED {project}\n{result.stdout}{result.stderr}')
        else:
            print(f'ok {project}')
    dlls = sorted((ROOT / 'backend/native/Optimizer.Core/bin/Release').glob('*/Optimizer.Core.dll'))
    if not dlls:
        failures.append('backend/native/Optimizer.Core/bin/Release: no release Optimizer.Core.dll to check for the test language mode file')
    for dll in dlls:
        if 'ROO_INDUSTRIES_TEST_LANGUAGE_FILE'.encode('utf-16-le') in dll.read_bytes():
            failures.append(f'{dll.relative_to(ROOT).as_posix()}: the release build reads the test language mode file')
    for failure in failures:
        print(failure)
    print(f'.NET build: {len(results)} projects built, {len(EXCLUDED)} excluded, {len(failures)} failures')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
