from concurrent.futures import ThreadPoolExecutor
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
    'tools/validation/BugReportE2E/applog/Roo70LogProof.csproj': 'Requires the original-frame RooIndustriesBindingFile; Invoke-BugReportE2E.ps1 builds the selected native scenario explicitly.',
    'tools/validation/BugReportE2E/desktop/RenderedBugReport.csproj': 'Requires the original-frame RooIndustriesBindingFile and Windows WinUI; Invoke-BugReportE2E.ps1 builds the selected native scenario explicitly.',
}
SERIAL_ELEMENTS = {'Import', 'Target', 'OutputPath', 'OutDir', 'BaseOutputPath', 'IntermediateOutputPath', 'BaseIntermediateOutputPath', 'MSBuildProjectExtensionsPath'}


def overlaps(folder, other):
    return folder == other or folder in other.parents or other in folder.parents


def plan(projects):
    references = {project: set() for project in projects}
    serial = set()
    for project in projects:
        try:
            elements = list(ElementTree.parse(ROOT / project).iter())
        except ElementTree.ParseError:
            serial.add(project)
            continue
        for element in elements:
            tag = element.tag.rpartition('}')[2]
            if tag in SERIAL_ELEMENTS:
                serial.add(project)
            if tag != 'ProjectReference':
                continue
            include = element.get('Include', '').replace('\\', '/')
            reference = posixpath.normpath(posixpath.join(posixpath.dirname(project), include))
            references[project].add(reference)
            if set(element.attrib) != {'Include'} or len(element) or reference not in references or any(c in include for c in '$@%*?;'):
                serial.add(project)
    while tainted := {project for project in projects if references[project] & serial} - serial:
        serial |= tainted
    waves = []
    built = set()
    pending = [project for project in projects if project not in serial]
    while pending:
        wave, folders = [], []
        for project in pending:
            folder = PurePosixPath(project).parent
            if references[project] <= built and not any(overlaps(folder, other) for other in folders):
                wave.append(project)
                folders.append(folder)
        if not wave:
            serial.update(pending)
            break
        waves.append(wave)
        built.update(wave)
        pending = [project for project in pending if project not in built]
    return waves, [project for project in projects if project in serial]


def main():
    listed = subprocess.check_output(['git', 'ls-files', '-z', '--', '*.csproj'], cwd=ROOT).decode()
    projects = [project for project in listed.split('\0') if project]
    failures = [f'{project}: excluded project is no longer tracked' for project in EXCLUDED if project not in projects]
    dotnet = os.environ.get('DOTNET', 'dotnet')
    results = {}

    def build(project, *options):
        results[project] = subprocess.run([dotnet, 'build', project, '--configuration', 'Release', '-p:EnableWindowsTargeting=true', '-nologo', '-verbosity:quiet', *options], cwd=ROOT, capture_output=True, text=True)

    waves, serial = plan([project for project in projects if project not in EXCLUDED])
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for wave in waves:
            list(pool.map(lambda project: build(project, '--no-dependencies'), wave))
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
    for failure in failures:
        print(failure)
    print(f'.NET build: {len(results)} projects built, {len(EXCLUDED)} excluded, {len(failures)} failures')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
