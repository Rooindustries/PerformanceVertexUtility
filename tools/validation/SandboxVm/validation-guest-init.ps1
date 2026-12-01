$ErrorActionPreference = 'Stop'
if ((Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustriesValidationGuest' -ErrorAction SilentlyContinue).Guest -ne 1) { throw 'This runs only inside the validation image, on its first start.' }
$report = New-Object System.Collections.Generic.List[string]
function Check([string]$Name, [bool]$Pass, [string]$Detail) { $report.Add(('CHECK {0} guest-{1} {2}' -f $(if ($Pass) { 'PASS' } else { 'FAIL' }), $Name, $Detail)) }
$keyFile = 'C:\Windows\Temp\validation-guest-password'
try {
    $password = [IO.File]::ReadAllText($keyFile)
    [IO.File]::Delete($keyFile)
    New-LocalUser -Name ValidationGuest -Password (ConvertTo-SecureString $password -AsPlainText -Force) -PasswordNeverExpires -AccountNeverExpires | Out-Null
    Add-LocalGroupMember -SID S-1-5-32-544 -Member ValidationGuest
    Add-Type -Namespace RooIndustries -Name UserProfile -MemberDefinition '[DllImport("userenv.dll", CharSet = CharSet.Unicode)] public static extern int CreateProfile(string sid, string name, System.Text.StringBuilder path, uint size);'
    $sid = (Get-LocalUser ValidationGuest).SID.Value
    [void][RooIndustries.UserProfile]::CreateProfile($sid, 'ValidationGuest', (New-Object Text.StringBuilder 260), 260)
    $registered = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction SilentlyContinue).ProfileImagePath
    $expected = Join-Path $env:SystemDrive 'Users\ValidationGuest'
    Check 'profile' ($registered -eq $expected -and (Test-Path -LiteralPath (Join-Path $expected 'NTUSER.DAT'))) "the guest account's profile: $registered"
    Add-Type -Namespace RooIndustries -Name Lsa -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct Text { public ushort Length; public ushort MaximumLength; public string Buffer; }
[StructLayout(LayoutKind.Sequential)] public struct Attributes { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Flags; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
[DllImport("advapi32.dll")] public static extern uint LsaOpenPolicy(IntPtr system, ref Attributes attributes, int access, out IntPtr policy);
[DllImport("advapi32.dll")] public static extern uint LsaStorePrivateData(IntPtr policy, ref Text key, ref Text data);
[DllImport("advapi32.dll")] public static extern uint LsaClose(IntPtr policy);
public static uint Store(string name, string value) {
    Attributes attributes = new Attributes();
    IntPtr policy;
    uint status = LsaOpenPolicy(IntPtr.Zero, ref attributes, 0xF0FFF, out policy);
    if (status != 0) return status;
    Text key = new Text { Buffer = name, Length = (ushort)(name.Length * 2), MaximumLength = (ushort)(name.Length * 2 + 2) };
    Text data = new Text { Buffer = value, Length = (ushort)(value.Length * 2), MaximumLength = (ushort)(value.Length * 2 + 2) };
    try { return LsaStorePrivateData(policy, ref key, ref data); } finally { LsaClose(policy); }
}
'@
    $stored = [RooIndustries.Lsa]::Store('DefaultPassword', $password)
    Remove-Variable password
    if ($stored) { throw ('Could not store the sign-in password as an LSA secret: 0x{0:X8}' -f $stored) }
    $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    Remove-ItemProperty -LiteralPath $winlogon -Name DefaultPassword -ErrorAction SilentlyContinue
    foreach ($value in @{ AutoAdminLogon = '1'; DefaultUserName = 'ValidationGuest'; DefaultDomainName = '.' }.GetEnumerator()) { Set-ItemProperty -LiteralPath $winlogon -Name $value.Key -Value $value.Value }
    Check 'sign-in-password' ($null -eq (Get-ItemProperty -LiteralPath $winlogon).DefaultPassword -and (Test-Path -LiteralPath 'HKLM:\SECURITY\Policy\Secrets\DefaultPassword')) 'automatic sign-in reads its password from an LSA secret only SYSTEM can read; Winlogon holds no password'
    Get-LocalUser | Where-Object { $_.SID.Value -like '*-500' -and $_.Name -ne 'Administrator' } | Rename-LocalUser -NewName Administrator
    $users = @(Get-LocalUser)
    Check 'account' ($users.Name -contains 'ValidationGuest') ('local accounts: ' + (($users | ForEach-Object { $_.Name + $(if ($_.Enabled) { '(on)' } else { '(off)' }) }) -join ', '))
    $others = @($users | Where-Object { [int]($_.SID.Value -split '-')[-1] -ge 1000 -and $_.Name -ne 'ValidationGuest' })
    Check 'no-host-accounts' ($others.Count -eq 0) "$($others.Count) other numbered local accounts"
    $secrets = @(Get-ChildItem -LiteralPath 'HKLM:\SECURITY\Policy\Secrets' | ForEach-Object PSChildName)
    $report.Add('INFO guest-secrets created by the guest on its first start: ' + $(if ($secrets.Count) { $secrets -join ', ' } else { 'none' }))
    $cacheKey = Get-Item -LiteralPath 'HKLM:\SECURITY\Cache'
    $slots = @($cacheKey.Property | Where-Object { $_ -match '^NL\$\d+$' })
    $used = @($slots | Where-Object { $entry = [byte[]]$cacheKey.GetValue($_); $entry.Length -ge 2 -and ($entry[0] -bor $entry[1]) })
    Check 'sign-in-cache' ($cacheKey.Property -contains 'NL$Control' -and $slots.Count -gt 0) "Windows rebuilt the sign-in cache on its first start: $($slots.Count) slots"
    Check 'cached-sign-ins' ($used.Count -eq 0) "$($used.Count) cached sign-ins"
    Set-Content -LiteralPath 'C:\Windows\Temp\validation-guest-sign-in.ps1' -Value @'
$report = 'C:\Windows\Temp\validation-guest-init.txt'
try {
    $deadline = (Get-Date).AddMinutes(5)
    while (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object SessionId -eq (Get-Process -Id $PID).SessionId)) {
        if ((Get-Date) -gt $deadline) { throw 'the desktop did not start' }
        Start-Sleep -Seconds 2
    }
    $frameworks = @(Get-AppxPackage -AllUsers | Where-Object { $_.IsFramework -and $_.InstallLocation -like "$env:ProgramFiles\WindowsApps\*" })
    foreach ($package in $frameworks) { Add-AppxPackage -Register (Join-Path $package.InstallLocation 'AppxManifest.xml') -DisableDevelopmentMode -ErrorAction Stop }
    $mine = @(Get-AppxPackage | Where-Object { $_.PackageFullName -in $frameworks.PackageFullName })
    Add-Content -LiteralPath $report -Value ('CHECK {0} guest-first-sign-in the guest signed in once; {1} of {2} framework packages registered for it' -f $(if ($mine.Count -eq $frameworks.Count) { 'PASS' } else { 'FAIL' }), $mine.Count, $frameworks.Count)
} catch {
    Add-Content -LiteralPath $report -Value ('CHECK FAIL guest-first-sign-in ' + ($_ | Out-String).Trim())
} finally {
    Unregister-ScheduledTask -TaskName RooIndustriesValidationFirstSignIn -Confirm:$false
    Stop-Computer -Force
}
'@
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\validation-guest-sign-in.ps1'
    $principal = New-ScheduledTaskPrincipal -UserId ValidationGuest -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName RooIndustriesValidationFirstSignIn -Action $action -Trigger (New-ScheduledTaskTrigger -AtLogOn -User ValidationGuest) -Principal $principal | Out-Null
    $signIn = $true
} catch {
    Check 'start' $false ($_ | Out-String).Trim()
} finally {
    Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\RooIndustriesValidationGuestInit' -Name Start -Value 4
    Set-Content -LiteralPath 'C:\Windows\Temp\validation-guest-init.txt' -Value $report
    if ($signIn) { Restart-Computer -Force } else { Stop-Computer -Force }
}
