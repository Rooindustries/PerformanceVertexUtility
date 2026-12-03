function Wait-Loaded($Process){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not $Process.MainModule.FileName){
        if([DateTime]::UtcNow -gt $deadline){throw 'A fixture did not finish starting'}
        Start-Sleep -Milliseconds 25
        $Process.Refresh()
    }
}
function Wait-Gone([int]$Id){
    $deadline=[DateTime]::UtcNow.AddSeconds(30)
    while(-not [RooIndustriesProcessFixture]::Gone($Id)){
        if([DateTime]::UtcNow -gt $deadline){throw 'An ended process is still open elsewhere'}
        Start-Sleep -Milliseconds 50
    }
}
function End-Target([int]$Id){
    $end=[Diagnostics.Process]::GetProcessById($Id)
    try{
        $end.Kill()
    }catch{
        if(-not $end.WaitForExit(1000)){throw}
    }
    $end.WaitForExit()
    $end.Dispose()
}
function Add-EndAtKill($Process){
    $wrapped=[psobject]$Process
    Add-Member -InputObject $wrapped -MemberType ScriptMethod -Name Kill -Force -Value {
        End-Target $this.Id
        $real=[Diagnostics.Process].GetMethod('Kill',[Type[]]@())
        try{[void]$real.Invoke($this.psobject.BaseObject,@())}catch{throw $_.Exception.GetBaseException()}
    }
    $wrapped
}
function Add-NeverExits($Process){
    $wrapped=[psobject]$Process
    Add-Member -InputObject $wrapped -MemberType ScriptMethod -Name WaitForExit -Force -Value {param($Milliseconds) $false}
    $wrapped
}
function Set-StopHooks([int]$AtOpen,[int]$AtKill,[int]$Timeout){
    if(-not ('RooIndustries.Optimization.ProcessOutput.ProcessStop' -as [type])){return}
    $global:RooIndustriesStopAtOpen=$AtOpen
    $global:RooIndustriesStopAtKill=$AtKill
    $stop=[RooIndustries.Optimization.ProcessOutput.ProcessStop]
    $stop::AfterOpenForTests=[Action[int]]{param($Id) if($Id -eq $global:RooIndustriesStopAtOpen){End-Target $Id}}
    $stop::BeforeKillForTests=[Action[int]]{param($Id) if($Id -eq $global:RooIndustriesStopAtKill){End-Target $Id}}
    $stop::TimeoutForTests=$Timeout
}
function Set-IdentityFailure([int]$Code){
    $stop='RooIndustries.Optimization.ProcessOutput.ProcessStop' -as [type]
    if($stop -and $stop.GetField('IdentityFailureForTests')){$stop::IdentityFailureForTests=$Code}
}
