$ErrorActionPreference = 'Stop'
$report = New-Object System.Collections.Generic.List[string]
function Check([string]$Name, [bool]$Pass, [string]$Detail) { $report.Add(('CHECK {0} guest-{1} {2}' -f $(if ($Pass) { 'PASS' } else { 'FAIL' }), $Name, $Detail)) }
$keyFile = 'C:\Windows\Temp\validation-guest-password'
try {
    $password = [IO.File]::ReadAllText($keyFile)
    [IO.File]::WriteAllText($keyFile, '')
    New-LocalUser -Name ValidationGuest -Password (ConvertTo-SecureString $password -AsPlainText -Force) -PasswordNeverExpires -AccountNeverExpires | Out-Null
    Add-LocalGroupMember -SID S-1-5-32-544 -Member ValidationGuest
    Add-Type -Namespace RooIndustries -Name UserProfile -MemberDefinition '[DllImport("userenv.dll", CharSet = CharSet.Unicode)] public static extern int CreateProfile(string sid, string name, System.Text.StringBuilder path, uint size);'
    $sid = (Get-LocalUser ValidationGuest).SID.Value
    [void][RooIndustries.UserProfile]::CreateProfile($sid, 'ValidationGuest', (New-Object Text.StringBuilder 260), 260)
    $registered = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction SilentlyContinue).ProfileImagePath
    $expected = Join-Path $env:SystemDrive 'Users\ValidationGuest'
    Check 'profile' ($registered -eq $expected -and (Test-Path -LiteralPath (Join-Path $expected 'NTUSER.DAT'))) "the guest account's profile: $registered"
    $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    foreach ($value in @{ AutoAdminLogon = '1'; DefaultUserName = 'ValidationGuest'; DefaultDomainName = '.'; DefaultPassword = $password }.GetEnumerator()) { Set-ItemProperty -LiteralPath $winlogon -Name $value.Key -Value $value.Value }
    Remove-Variable password
    Get-LocalUser | Where-Object { $_.SID.Value -like '*-500' -and $_.Name -ne 'Administrator' } | Rename-LocalUser -NewName Administrator
    $users = @(Get-LocalUser)
    Check 'account' ($users.Name -contains 'ValidationGuest') ('local accounts: ' + (($users | ForEach-Object { $_.Name + $(if ($_.Enabled) { '(on)' } else { '(off)' }) }) -join ', '))
    $others = @($users | Where-Object { [int]($_.SID.Value -split '-')[-1] -ge 1000 -and $_.Name -ne 'ValidationGuest' })
    Check 'no-host-accounts' ($others.Count -eq 0) "$($others.Count) other numbered local accounts"
    $secrets = @(Get-ChildItem -LiteralPath 'HKLM:\SECURITY\Policy\Secrets' | ForEach-Object PSChildName)
    $report.Add('INFO guest-secrets created by the guest on its first start: ' + $(if ($secrets.Count) { $secrets -join ', ' } else { 'none' }))
    $cache = @((Get-Item -LiteralPath 'HKLM:\SECURITY\Cache').Property | Where-Object { $_ -ne 'NL$Control' })
    Check 'cached-sign-ins' ($cache.Count -eq 0) "$($cache.Count) cached sign-ins"
} catch {
    Check 'start' $false ($_ | Out-String).Trim()
} finally {
    Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\RooIndustriesValidationGuestInit' -Name Start -Value 4
    Set-Content -LiteralPath 'C:\Windows\Temp\validation-guest-init.txt' -Value $report
    Stop-Computer -Force
}
