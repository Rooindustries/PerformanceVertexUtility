import pathlib, subprocess, sys

arm = sys.argv[1]
base = '191d5fad30012db98da3425dd012a790a38baf17'


def swap(path, old, new):
    path = pathlib.Path(path)
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}')
    path.write_text(text.replace(old, new), encoding='utf-8')


ownership = 'backend/scripts/GovernorOwnership.Common.ps1'
if arm == 'before':
    subprocess.check_call(['git', 'checkout', base, '--', 'backend/native', ownership, 'backend/scripts/GovernorScenarios/Scenario.Common.ps1'])
if arm == 'fault-count':
    swap(ownership, "if($Failures.Contains($key)){$Failures[$key]['count']++}else{$failure['count']=1;$Failures[$key]=$failure}", "$failure['count']=1;$Failures[$key]=$failure")
if arm == 'fault-control':
    swap('backend/native/Optimizer.Core/GovernorLog.cs', 'or Win32Exception or ControlReadException) error = inner;', 'or Win32Exception) error = inner;')
if arm == 'fault-version':
    swap('backend/native/Optimizer.Core/ProtectedSessions.cs', '("Unsupported session recovery state version.").WithReason(GovernorReason.UnsupportedVersion)', '("Unsupported session recovery state version.").WithReason(GovernorReason.SessionSourceChanged)')
if arm == 'fault-json':
    swap(ownership, 'catch {if($_.Exception.GetType() -ne [ArgumentException]){throw};throw (New-RooIndustriesGovernorJsonProblem $_.Exception)}', 'catch {throw}')
if arm == 'fault-privilege':
    swap('backend/native/Optimizer.Core/ProcessSnapshot.cs', '(System.ComponentModel.Win32Exception error) when (error.Data[nameof(GovernorReason)] is not GovernorReason.PrivilegeNotRestored)', '(System.ComponentModel.Win32Exception)')
if arm == 'fault-folder':
    swap('backend/native/Optimizer.Core/ProcessPolicies.cs', 'try { paths = Directory.GetFiles(RulesDirectory, "*.json"); }', 'try { paths = Directory.Exists(RulesDirectory) ? Directory.GetFiles(RulesDirectory, "*.json") : []; }')
if arm == 'fault-folder-ps':
    swap(ownership, "try {$files=[IO.Directory]::GetFiles($rulesPath,'*.json')}", "try {if([IO.Directory]::Exists($rulesPath)){$files=[IO.Directory]::GetFiles($rulesPath,'*.json')}}")
if arm == 'fault-leak':
    subprocess.check_call(['git', 'checkout', base, '--', 'backend/scripts/GovernorScenarios/Scenario.Common.ps1'])
