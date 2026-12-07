$dll=Get-ChildItem -Path docs\internal\frontend\RooIndustries.OptimizationSuite.App\bin -Recurse -Filter RooIndustries.OptimizationSuite.App.dll | Where-Object {$_.FullName -like '*\Release\*'} | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if(-not $dll){throw 'the release app was not built'}
$type=[Reflection.Assembly]::LoadFrom($dll.FullName).GetType('RooIndustries.OptimizationSuite.Services.BugReportService',$true)
$members=@($type.GetMembers([Reflection.BindingFlags]'Public,NonPublic,Instance,Static,DeclaredOnly')|ForEach-Object {$_.Name})
$hooks=@($members|Where-Object {$_ -match 'GovernorStep|ArchiveOutput|ArchiveOpened'})
'RELEASE '+$dll.FullName+' members='+$members.Count+' collect='+($members -contains 'AddGovernorLogs')+' hooks='+($hooks -join ',')
if(-not ($members -contains 'AddGovernorLogs')){throw 'the release check did not find the report service'}
if($hooks.Count -gt 0){'FAIL The release build carries no governor log test hook: '+($hooks -join ',');exit 1}
'PASS The release build carries no governor log test hook'
exit 0
