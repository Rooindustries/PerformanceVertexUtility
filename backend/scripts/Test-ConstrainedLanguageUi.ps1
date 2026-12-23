param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $root 'tools\validation\UiAutomation\ComboChoice.Common.ps1')
. (Join-Path $root 'tools\validation\Shared\UiClick.Common.ps1')
. (Join-Path $root 'tools\validation\ConstrainedRun.Common.ps1')
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-constrained-ui-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$data=Join-Path $work 'data'
$markerKey='Software\RooIndustriesConstrainedFixture-'+[guid]::NewGuid().ToString('N')
$sentence='Windows locks down PowerShell on this PC (Constrained Language mode), so this can''t run here. Nothing was changed.'
$app=$null
$undeleted=$null
$keptChoices='unread'
$failures=[Collections.Generic.List[string]]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
$CT=[Windows.Automation.ControlType]
function Has($Property,$Value){[Windows.Automation.PropertyCondition]::new($Property,$Value)}
function Get-Window{$A::RootElement.FindFirst($TS::Children,(Has $A::ProcessIdProperty $script:app.Id))}
function Get-Names($Element,$Type){
    if(-not $Element){return @()}
    @($Element.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $Type))|ForEach-Object {$_.Current.Name})
}
function Get-Texts{Get-Names (Get-Window) $CT::Text}
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
public static class RooIndustriesChildEnvironment {
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process, int kind, IntPtr[] info, int length, out int written);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, IntPtr size, out IntPtr read);
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr process);
    static byte[] Read(IntPtr process, IntPtr address, long size) {
        byte[] buffer = new byte[size];
        IntPtr read;
        if (!ReadProcessMemory(process, address, buffer, (IntPtr)size, out read)) throw new Win32Exception();
        return buffer;
    }
    static IntPtr Pointer(IntPtr process, IntPtr address) { return (IntPtr)BitConverter.ToInt64(Read(process, address, 8), 0); }
    public static bool Has(int processId, int parentId, string entry, DateTime since) {
        try {
            using (Process child = Process.GetProcessById(processId)) {
                IntPtr[] info = new IntPtr[6];
                int written;
                if (child.StartTime < since || NtQueryInformationProcess(child.Handle, 0, info, IntPtr.Size * info.Length, out written) != 0 || (long)info[5] != parentId) return false;
                IntPtr parameters = Pointer(child.Handle, IntPtr.Add(info[1], 0x20));
                long size = BitConverter.ToInt64(Read(child.Handle, IntPtr.Add(parameters, 0x3F0), 8), 0);
                string block = Encoding.Unicode.GetString(Read(child.Handle, Pointer(child.Handle, IntPtr.Add(parameters, 0x80)), size));
                return Array.Exists(block.Split('\0'), line => string.Equals(line, entry, StringComparison.OrdinalIgnoreCase));
            }
        } catch (ArgumentException) { return false; } catch (InvalidOperationException) { return false; } catch (Win32Exception) { return false; }
    }
}
'@
function Close-App{
    $open=$script:app
    $script:app=$null
    if(-not $open){return}
    if(-not $open.HasExited){
        $open.CloseMainWindow()|Out-Null
        if(-not $open.WaitForExit(20000) -and ($problem=Stop-RooIndustriesTestProcess $open)){throw $problem}
    }
    Wait-RooIndustriesChildren $open
}
function Open-App([string]$Nav){
    Close-App
    $env:ROO_INDUSTRIES_INITIAL_NAV=$Nav
    $script:ClickPage=$Nav
    $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    [void]$script:app.Handle
}
function Get-Name([string]$Id){
    $element=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty $Id))
    if($element){$element.Current.Name}
}
function Get-AppLog([int]$Tail=15){' || app log: '+(@(Get-ChildItem -LiteralPath $data -Recurse -Filter 'app.log' -ErrorAction SilentlyContinue|ForEach-Object {Get-Content -LiteralPath $_.FullName -Tail $Tail}) -join ' | ')}
function Get-Screen{
    if(-not $script:app){return 'No app was started.'}
    $log=Get-AppLog
    if($script:app.HasExited){
        $copies=@(Get-CimInstance Win32_Process -Filter "Name='RooIndustries.OptimizationSuite.App.exe'"|ForEach-Object {[string]$_.ProcessId+' '+$_.CommandLine})
        return 'The app exited with code '+$script:app.ExitCode+'. Other copies: '+($copies -join ' | ')+$log
    }
    $window=Get-Window
    if(-not $window){return 'The app is running with no window.'+$log}
    $ids=@($window.FindAll($TS::Descendants,[Windows.Automation.Condition]::TrueCondition)|ForEach-Object {$_.Current.AutomationId}|Where-Object {$_}|Sort-Object -Unique)
    'The app is running. Window: '+$window.Current.Name+' || ids: '+($ids -join ' ')+' || texts: '+(@(Get-Texts|Select-Object -First 60) -join ' | ')+$log
}
function Wait-Until{
    param([scriptblock]$private:Done,[scriptblock]$private:Seen)
    $private:deadline=[DateTime]::UtcNow.AddSeconds(240)
    $private:last=$null
    while([DateTime]::UtcNow -lt $deadline){
        try{if(& $Done){return};$last=$null}catch{
            if($_.Exception.Data['UiControlFailure']){throw}
            $last=$_
        }
        Start-Sleep -Milliseconds 250
    }
    $private:failed=if($last){' The last check failed: '+$last.Exception.Message}else{''}
    throw ('Timed out. '+(& $Seen)+$failed+' || '+$(try{Get-Screen}catch{'The screen could not be read: '+$_.Exception.Message}))
}
function Get-Sha([string]$Path){
    $sha=[Security.Cryptography.SHA256]::Create()
    try{[BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-','')}finally{$sha.Dispose()}
}
function Write-Json([string]$Path,$Value){[IO.File]::WriteAllText($Path,(ConvertTo-Json $Value -Depth 8),[Text.UTF8Encoding]::new($false))}
function New-Preview([string]$Id){
    [ordered]@{
        schemaVersion=1;operationId=$Id;owner=$script:owner
        launcher=[ordered]@{processId=4;creationTimeFileTimeUtc='1';executablePath=(Join-Path $work ('launcher-'+$Id+'.exe'))}
        launcherHash='A'*64;gamePath=(Join-Path $work ('game-'+$Id+'.exe'));gameHash='B'*64;gameLength=1
        gameModifiedAtUtc='2026-01-01T00:00:00Z';topologyHash='C'*64
        originalAffinity=[ordered]@{group=0;mask='0x1'};controls=[ordered]@{cpuPriority='High'}
        originalLaunchSettings=[ordered]@{imageKeyExisted=$false;optionsKeyExisted=$false;values=@{}}
        launcherChanges=$null;acceptLauncherScope=$true
    }
}
function New-SavedSettings{
    $id=[guid]::NewGuid().ToString('N')
    $folder=Join-Path $operations ('launch-profile-'+$id)
    New-Item -ItemType Directory -Force -Path $folder|Out-Null
    $preview=Join-Path $folder 'reviewed-preview.json'
    Write-Json $preview (New-Preview $id)
    Write-Json (Join-Path $folder 'profile.json') ([ordered]@{schemaVersion=1;profileId=$id;owner=$script:owner;enabled=$true;reviewHash=(Get-Sha $preview)})
    [pscustomobject]@{Id=$id;Folder=$folder}
}
function Clear-Choices{
    $path=Join-Path $data 'settings\windows-choices.json'
    if(Test-Path -LiteralPath $path){$bytes=[IO.File]::ReadAllBytes($path);$script:keptChoices=$bytes;Remove-Item -LiteralPath $path -Force}else{$script:keptChoices=$null}
}
function Restore-Choices{
    if($script:keptChoices -is [string]){return}
    $path=Join-Path $data 'settings\windows-choices.json'
    if($null -eq $script:keptChoices){Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue}else{[IO.File]::WriteAllBytes($path,$script:keptChoices)}
    $script:keptChoices='unread'
}
function New-ActiveSession($Saved,$Worker){
    $folder=Join-Path $operations ('game-session-'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path (Join-Path $folder 'session')|Out-Null
    [IO.File]::WriteAllText((Join-Path $folder 'launch-profile.txt'),$Saved.Id)
    $preview=Join-Path $folder 'preview.json'
    Write-Json $preview (New-Preview $Saved.Id)
    Write-Json (Join-Path $folder 'session\session.json') ([ordered]@{
        schemaVersion=1;preview=(New-Preview $Saved.Id);previewPath=$preview;reviewHash=(Get-Sha $preview)
        host=[ordered]@{processId=$Worker.Id;creationTimeFileTimeUtc=[string]$Worker.StartTime.ToFileTimeUtc();executablePath=$Worker.Path}
        status='waiting';registryStatus='none';jobStatus='none';desiredAffinity=[ordered]@{group=0;mask='0x1'}
        launcherJournal=$null;games=@();errors=@();updatedAtUtc=[DateTime]::UtcNow.ToString('o')
    })
    $folder
}
function Get-Contents([string[]]$Folders){
    @(Get-ChildItem -LiteralPath $Folders -Recurse -File -ErrorAction SilentlyContinue|Sort-Object FullName|ForEach-Object {$_.FullName+'='+(Get-Sha $_.FullName)})
}
function Get-Path([string]$Line){$Line.Substring(0,$Line.LastIndexOf('='))}
function Get-Change($Before,$After){
    $old=@{};foreach($line in @($Before|Where-Object {$_})){$old[(Get-Path $line)]=$line}
    $new=@{};foreach($line in @($After|Where-Object {$_})){$new[(Get-Path $line)]=$line}
    @($old.Keys|Where-Object {-not $new.ContainsKey($_)}|Sort-Object|ForEach-Object {'deleted '+$_})+
    @($new.Keys|Where-Object {-not $old.ContainsKey($_)}|Sort-Object|ForEach-Object {'made '+$_})+
    @($old.Keys|Where-Object {$new.ContainsKey($_) -and $new[$_] -cne $old[$_]}|Sort-Object|ForEach-Object {'changed '+$_})
}
function Assert-Unchanged([string]$What,$Before,$After,[string]$Waited){
    $change=@(Get-Change $Before $After)
    if($change.Count){throw ($What+' changed: '+($change -join ' | ')+$(if($Waited){' || '+$Waited}))}
    if($Waited){throw $Waited}
}
function Remove-Made([string]$Folder,$Before){
    $kept=@{};foreach($line in @($Before|Where-Object {$_})){$kept[(Get-Path $line)]=$true}
    Get-ChildItem -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue|ForEach-Object {$_.FullName}|Where-Object {-not $kept.ContainsKey($_)}|Sort-Object Length -Descending|ForEach-Object {Remove-Item -LiteralPath $_ -Recurse -Force -ErrorAction SilentlyContinue}
}
function Remove-DataRoot([string]$Folder){
    try{
        $name=Get-RooIndustriesDataRootMarkerName $Folder
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($markerKey,$true)
        if($key){
            try{foreach($value in @($key.GetValueNames()|Where-Object {$_ -eq $name -or $_.StartsWith($name+'\',[StringComparison]::OrdinalIgnoreCase) -or $_.StartsWith($name+'|',[StringComparison]::OrdinalIgnoreCase)})){$key.DeleteValue($value,$false)}}
            finally{$key.Dispose()}
        }
    } finally {Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue}
}
function Wait-Result{try{Wait-Until @args}catch{$_.Exception.Message}}
function Test-SavedSettingsOff([switch]$WithSession){
    Close-App
    $start=Get-Tree $operations
    $worker=$null
    try{
        $saved=New-SavedSettings
        if($WithSession){
            $worker=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 900' -WindowStyle Hidden -PassThru
            Open-App 'profiles'
            foreach($step in 'GameSessionNew','GameSessionBack'){
                Wait-Until {
                    if($step -ceq 'GameSessionBack' -and (Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'GameSessionStop'))){return $true}
                    $button=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty $step))
                    if(-not $button -or -not $button.Current.IsEnabled){return $false}
                    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                    $true
                } {'The page did not offer '+$step+'. Texts: '+((Get-Texts) -join ' | ')}
                if($step -ceq 'GameSessionNew'){New-ActiveSession $saved $worker|Out-Null;$before=Get-Contents $operations}
            }
        }
        if(-not $WithSession){$before=Get-Contents $operations;Open-App 'profiles'}
        $script:clicked=$false
        $script:status=''
        $script:detail=''
        $waited=Wait-Result {
            if(-not $script:clicked){
                $off=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'GameSessionProfileOff'))
                $off.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                $script:clicked=$true
            }
            $script:status=Get-Name 'GameSessionStatus'
            $script:detail=Get-Name 'GameSessionDetail'
            $script:status -clike 'Couldn''t turn off*' -or $script:status -clike 'Saved settings turned off*'
        } {'Clicked: '+$script:clicked+' || status: '+$script:status+' || detail: '+$script:detail}
        Close-App
        $after=Get-Contents $operations
        if($waited){Assert-Unchanged 'The operations folder' $before $after $waited}
        $seen='Status: '+$script:status+' || detail: '+$script:detail
        if($script:status -cne 'Couldn''t turn off the saved settings.' -or $script:detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. '+$seen+(Get-AppLog 40))}
        Assert-Unchanged 'The operations folder' $before $after
        if($worker -and $worker.HasExited){throw 'The planted session host ended.'}
    } finally {
        try{Close-App}finally{
            try{if($problem=Stop-RooIndustriesTestProcess $worker){throw $problem}}
            finally{Remove-Made $operations $start}
        }
    }
}
function Test-Arm{
    param([string]$private:Name,[scriptblock]$private:Body)
    try{& $Body;Write-Output ('PASS '+$Name)}
    catch{$failures.Add($Name);Write-Output ('FAIL '+$Name+': '+$_.Exception.Message)}
}
function Get-LogLines([string]$Like){@(Get-ChildItem -LiteralPath $data -Recurse -Filter 'app.log' -ErrorAction SilentlyContinue|ForEach-Object {Get-Content -LiteralPath $_.FullName}|Where-Object {$_ -like $Like})}
function Invoke-ById([string]$Id){
    $element=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty $Id))
    if(-not $element){return $false}
    Invoke-Element $element -SelectFirst -Seconds 240
    $true
}
function Invoke-Host([string]$Action,$Fields){
    $request=[ordered]@{schemaVersion=1;repoRoot=$appRoot;confirm=$true}
    foreach($name in $Fields.Keys){$request[$name]=$Fields[$name]}
    $mode=$env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE
    Remove-Item Env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE
    $ErrorActionPreference='Continue'
    try{$script:reply=(@(ConvertTo-Json $request -Depth 8 -Compress|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') $Action '-' 2>$null) -join "`n")}
    finally{$env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE=$mode}
    if($LASTEXITCODE -ne 0){throw ($Action+': '+$script:reply)}
}
function Test-RuleClick([string]$Button){
    $target=Join-Path $work 'rule-target.exe'
    $policy=Join-Path $data 'process-rules'
    $rule=[ordered]@{
        schemaVersion=1;ruleId=[guid]::NewGuid().ToString('N');owner=$script:owner;name='Constrained rule';enabled=$false
        matchMode='path';executablePath=$target;executableHash=$null;controls=[ordered]@{cpuPriority='Normal'};cpuSelection=$null
    }
    try{
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $target
        Invoke-Host 'rule-save' ([ordered]@{policyRoot=$policy;rule=$rule})
        $before=Get-Contents @(Join-Path $policy 'rules')
        if(-not $before.Count){throw 'The rule was not saved'}
        Open-App 'profiles'
        $script:step=0
        $script:status=''
        $script:detail=''
        $waited=Wait-Result {
            if($script:step -eq 0 -and (Invoke-ById 'ProcessesTab')){$script:step=1}
            if($script:step -eq 1){
                $rules=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'ProcessSavedRules'))
                if(-not $rules){return $false}
                $rules.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
                $script:step=2
            }
            if($script:step -eq 2 -and (Invoke-ById $Button)){$script:step=3}
            $script:status=Get-Name 'ProcessStatus'
            $script:detail=Get-Name 'ProcessDetail'
            $script:step -eq 3 -and $script:status -cin 'Couldn''t update the rule.','Rule updated.','Rule deleted.'
        } {'Step: '+$script:step+' || status: '+$script:status+' || detail: '+$script:detail}
        Close-App
        $after=Get-Contents @(Join-Path $policy 'rules')
        if($waited){Assert-Unchanged 'The rules folder' $before $after $waited}
        $seen='Status: '+$script:status+' || detail: '+$script:detail
        if($script:status -cne 'Couldn''t update the rule.' -or $script:detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. '+$seen)}
        Assert-Unchanged 'The rules folder' $before $after
    } finally {
        try{Close-App}finally{Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue;Remove-DataRoot $policy}
    }
}
function Set-LanguageMode([string]$Mode){
    $next=$languageFile+'.next'
    [IO.File]::WriteAllText($next,$Mode)
    Move-Item -LiteralPath $next -Destination $languageFile -Force
}
function Select-Page([string]$Name){
    $nav=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'Nav'))
    $item=if($nav){$nav.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new((Has $A::NameProperty $Name),(Has $A::ControlTypeProperty $CT::ListItem)))}
    if(-not $item){return $false}
    Invoke-Element $item -Page $Name -SelectFirst
    $script:ClickPage=$Name
    $true
}
function Get-Tree([string]$Folder){
    @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue|Sort-Object FullName|ForEach-Object {$_.FullName+'='+$(if(-not $_.PSIsContainer){Get-Sha $_.FullName})})
}
function Switch-Constrained{
    param([string]$private:Page,[scriptblock]$private:Ready)
    $script:page=$Page
    $script:pageReady=$Ready
    Set-LanguageMode 'ConstrainedLanguage'
    $script:shown=@()
    $script:step=0
    Wait-Until {
        if($script:step -eq 0 -and (Select-Page 'Undo changes')){$script:step=1}
        $script:shown=@(Get-Texts)
        $script:step -eq 1 -and $script:shown -ccontains $sentence
    } {'The switch to Constrained Language was not seen. Undo changes shows: '+($script:shown -join ' | ')}
    $script:step=0
    Wait-Until {
        if($script:step -eq 0 -and (Select-Page $script:page)){$script:step=1}
        $script:step -eq 1 -and (& $script:pageReady)
    } {'Back on '+$script:page+', step '+$script:step+': '+((Get-Texts) -join ' | ')}
}
function Show-Advanced($Window){
    $box=$Window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new((Has $A::ControlTypeProperty $CT::CheckBox),(Has $A::NameProperty 'Show advanced')))
    if(-not $box){return $false}
    $toggle=$box.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On){$toggle.Toggle()}
    $true
}
function Test-HelperReview{
    Open-App 'windows'
    $script:step=0
    $script:status=''
    $script:shown=@()
    $refused=@('*Constrained Language*','*FULL_LANGUAGE_REQUIRED*',"*Couldn't prepare these changes. Select Refresh and try again.*",'*Couldn''t review Windows changes*')
    Wait-Until {
        $window=Get-Window
        if($script:step -eq 0){
            $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksSearch'))
            if(-not $search -or -not (Show-Advanced $window)){return $false}
            $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('AI-generated themes in Edge')
            $script:step=1
        }
        if($script:step -eq 1){
            $row=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'windows.447cb476fb1e7015.select'))
            if(-not $row){return $false}
            $toggle=$row.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
            if($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On){$toggle.Toggle()}
            $script:step=2
        }
        if($script:step -eq 2){
            $check=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksPreview'))
            if(-not $check.Current.IsEnabled){return $false}
            $check.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            $script:step=3
        }
        $script:status=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksStatus')).Current.Name
        $script:shown=Get-Texts
        $script:step -eq 3 -and ($script:status -in @('1 change ready to review','Selected values already match') -or @($script:shown|Where-Object {$text=$_;@($refused|Where-Object {$text -like $_}).Count}).Count)
    } {'Step: '+$script:step+' || status: '+$script:status+' || shown: '+($script:shown -join ' | ')}
    $seen='Status: '+$script:status+' || shown: '+($script:shown -join ' | ')
    if($script:status -notin @('1 change ready to review','Selected values already match')){throw ('The check did not finish: '+$seen)}
    if(@($script:shown|Where-Object {$text=$_;@($refused|Where-Object {$text -like $_}).Count}).Count){throw ('The check was refused: '+$seen)}
}
function Select-Setting([string]$Setting='windows.d0b3259eb0b79e83',[string]$Find='NTFS last-access',[string[]]$Names=@('Update timestamps','Do not update timestamps')){
    Open-App 'windows'
    $script:step=0
    Wait-Until {
        $window=Get-Window
        if($script:step -eq 0){
            $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksSearch'))
            $refresh=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksRefresh'))
            if(-not $search -or -not $refresh -or -not $refresh.Current.IsEnabled -or -not (Show-Advanced $window)){return $false}
            $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($Find)
            $script:step=1
        }
        if($script:step -eq 1){
            $picker=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty ($Setting+'.value')))
            $select=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty ($Setting+'.select')))
            if(-not $picker -or -not $select -or -not $picker.Current.IsEnabled -or -not $select.Current.IsEnabled){return $false}
            $picker.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
            $item=@($picker.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $CT::ListItem))|Where-Object {
                ($_.Current.Name -cin $Names -or @(Get-Names $_ $CT::Text|Where-Object {$_ -cin $Names}).Count) -and
                -not $_.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
            })
            if(-not $item.Count){return $false}
            $item[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            $toggle=$select.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
            if($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On){$toggle.Toggle()}
            $script:step=2
        }
        $script:step -eq 2
    } {'Step: '+$script:step+' || status: '+(Get-Name 'WindowsTweaksStatus')+' || detail: '+(Get-Name 'WindowsTweaksDetail')}
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_INITIAL_NAV')
$setNames+=@('ROO_INDUSTRIES_DOTNET_EXE','ROO_INDUSTRIES_TEST_LANGUAGE_MODE','ROO_INDUSTRIES_TEST_UPDATE_READY')
$setNames+=@('ROO_INDUSTRIES_TEST_LANGUAGE_FILE','ROO_INDUSTRIES_TEST_TWEAK_FIXTURE','DOTNET_ROOT')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend')|Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory
    $backend=$backend|Where-Object Name -notin 'native','bin','state'
    $backend|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $publication=Join-Path $PSScriptRoot '..\native\Storage\RooIndustriesPublication.cs'
    Copy-Item -LiteralPath $publication -Destination (Join-Path $appRoot 'backend\scripts')
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App'
    $appProject=Join-Path $appProject 'RooIndustries.OptimizationSuite.App.csproj'
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject -c Debug --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    & $DotNetPath build $appProject -c Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
    $env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE='ConstrainedLanguage'
    $languageFile=Join-Path $work 'language-mode.txt'
    $env:ROO_INDUSTRIES_TEST_LANGUAGE_FILE=$languageFile
    $operations=Join-Path $data 'operations'
    $script:owner=[ordered]@{machine=$env:COMPUTERNAME;userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
    Test-Arm 'Under a Windows script policy only a script the policy blocks is refused' {
        $mode=$env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE
        $trusted=Join-Path $work 'policy\System32'
        New-Item -ItemType Directory -Force -Path $trusted|Out-Null
        foreach($file in 'native\Optimizer.Core\Invoke-RooIndustriesScript.ps1','scripts\FullLanguage.Common.ps1'){Copy-Item -LiteralPath (Join-Path $root ('backend\'+$file)) -Destination $trusted}
        $wrapper=Join-Path $trusted 'Invoke-RooIndustriesScript.ps1'
        $scripts=[ordered]@{allowed=(Join-Path $trusted 'action.ps1');blocked=(Join-Path $work 'policy\blocked.ps1');unreadable=(Join-Path $work 'policy\held.ps1')}
        foreach($path in $scripts.Values){[IO.File]::WriteAllText($path,"'the action ran'")}
        $held=[IO.File]::Open($scripts.unreadable,'Open','Read','None')
        $seen=[ordered]@{}
        try{
            Remove-Item Env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE
            [Environment]::SetEnvironmentVariable('__PSLockdownPolicy','4','Machine')
            $ErrorActionPreference='Continue'
            foreach($name in $scripts.Keys){
                $env:ROO_INDUSTRIES_VALUE_COUNT='1';$env:ROO_INDUSTRIES_VALUE_0=$scripts[$name]
                $reply=(& powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $wrapper 2>&1|ForEach-Object {[string]$_}) -join ' '
                $seen[$name]=if($reply.Contains('FULL_LANGUAGE_REQUIRED')){'refused'}elseif($LASTEXITCODE -eq 0 -and $reply -ceq 'the action ran'){'ran'}else{'failed'}
            }
        }finally{
            [Environment]::SetEnvironmentVariable('__PSLockdownPolicy',$null,'Machine')
            $held.Dispose()
            Remove-Item Env:ROO_INDUSTRIES_VALUE_COUNT,Env:ROO_INDUSTRIES_VALUE_0 -ErrorAction SilentlyContinue
            $env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE=$mode
        }
        $result=($seen.Keys|ForEach-Object {$_+' '+$seen[$_]}) -join ', '
        if($result -cne 'allowed ran, blocked refused, unreadable failed'){throw $result}
    }
    Test-Arm 'With the app''s PowerShell locked down, the dashboard says why' {
        Open-App 'dashboard'
        $script:message=''
        Wait-Until {$script:message=Get-Name 'DashboardError';$script:message} {'Shown: '+((Get-Texts) -join ' | ')}
        if($script:message -cne $sentence){throw ('Dashboard error: '+$script:message)}
    }
    Test-Arm 'The helper''s provider script refuses first and the helper passes the refusal on' {
        $request='{"schemaVersion":1,"repoRoot":'+(ConvertTo-Json $appRoot)+',"queueJournalPath":"fixture","appId":"fixture"}'
        $ErrorActionPreference='Continue'
        $reply=(@($request|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') 'cleanup-authority' '-' 2>$null) -join "`n").Trim()
        $ErrorActionPreference='Stop'
        $message=[string]($reply|ConvertFrom-Json).error.message
        if($message -notmatch 'FULL_LANGUAGE_REQUIRED' -or $message -match 'core types'){throw ('Reply: '+$reply)}
    }
    Test-Arm 'Remove apps shows the refusal in place of its retry text' {
        Open-App 'uninstall'
        $script:message=''
        Wait-Until {$script:message=Get-Name 'RemoveAppsError';$script:message} {'Shown: '+((Get-Texts) -join ' | ')}
        if($script:message -cne $sentence){throw ('Remove apps error: '+$script:message)}
    }
    Test-Arm 'Undo changes says why it could not check game priority and background limits' {
        Open-App 'restore'
        $script:rows=@()
        Wait-Until {
            $titles=@((Get-Window).FindAll($TS::Descendants,(Has $A::AutomationIdProperty 'UndoRowTitle'))|ForEach-Object {$_.Current.Name})
            $states=@((Get-Window).FindAll($TS::Descendants,(Has $A::AutomationIdProperty 'UndoRowState'))|ForEach-Object {$_.Current.Name})
            if($titles.Count -ne $states.Count){return $false}
            $script:rows=@(for($i=0;$i -lt $titles.Count;$i++){if($titles[$i] -cin @('Game priority','Background limits')){[pscustomobject]@{label=$titles[$i];value=$states[$i]}}})
            $script:rows.Count -eq 2
        } {'Rows: '+(($script:rows|ForEach-Object {$_.label+' = '+$_.value}) -join ' | ')}
        foreach($row in $script:rows){if($row.value -cne $sentence){throw ('The row does not say why: '+$row.label+' = '+$row.value)}}
    }
    Test-Arm 'Installing a ready update is refused with the same sentence' {
        try{$env:ROO_INDUSTRIES_TEST_UPDATE_READY='99.0.0';Open-App 'tools'}finally{Remove-Item Env:ROO_INDUSTRIES_TEST_UPDATE_READY}
        $script:pressed=$false
        $script:banner=@()
        Wait-Until {
            $window=Get-Window
            if(-not $script:pressed){
                $install=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'UpdateBannerInstall'))
                if(-not $install -or -not $install.Current.IsEnabled){return $false}
                $install.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                $script:pressed=$true
            }
            $script:banner=Get-Names ($window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'UpdateBanner'))) $CT::Text
            $script:banner -ccontains $sentence
        } {'Pressed: '+$script:pressed+' || banner: '+($script:banner -join ' | ')}
    }
    Test-Arm 'The BIOS page reads the motherboard, is refused first and says why' {
        Open-App 'tools'
        $script:opened=$false
        $script:message=''
        $script:shown=@()
        Wait-Until {
            if(-not $script:opened){
                $open=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'OpenFirmware'))
                $open.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                $script:opened=$true
            }
            $script:message=Get-Name 'FirmwareMessage'
            $script:shown=Get-Texts
            $script:message -ceq $sentence
        } {'Opened: '+$script:opened+' || message: '+$script:message+' || shown: '+($script:shown -join ' | ')}
        $raw=@($script:shown|Where-Object {$_ -like '*FULL_LANGUAGE_REQUIRED*' -or $_ -like '*Firmware inspection exited*'})
        if($raw.Count){throw ('Shown: '+($script:shown -join ' | '))}
    }
    Test-Arm 'With advanced options shown, the Teredo row says Not available here and why, with no Retry, within 30 s of the app starting' {
        Open-App 'windows'
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $script:ready=$false
        $script:rows=@()
        Wait-Until {
            $window=Get-Window
            if(-not $script:ready){
                $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksSearch'))
                $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('Game network compatibility')
                $script:ready=Show-Advanced $window
            }
            $script:rows=@($window.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $CT::ListItem))|ForEach-Object {
                $texts=Get-Names $_ $CT::Text
                if(@($texts|Where-Object {$_ -ceq 'Game network compatibility'}).Count){[pscustomobject]@{texts=$texts;buttons=(Get-Names $_ $CT::Button)}}
            })
            $script:rows.Count -and -not @($script:rows|Where-Object {-not ($_.texts -ccontains 'Game network compatibility: current value Not available here' -and $_.texts -ccontains $sentence)}).Count
        } {'Ready: '+$script:ready+' || rows: '+(($script:rows|ForEach-Object {$_.texts -join ' | '}) -join ' || ')}
        $seconds=[int]$clock.Elapsed.TotalSeconds
        'The Teredo row showed the refusal '+$seconds+' s after the app started'
        if($seconds -ge 30){throw ('The refusal reached the row after '+$seconds+' s, too close to the 60 s Windows read limit')}
        foreach($row in $script:rows){
            $seen=($row.texts -join ' | ')+' || buttons: '+($row.buttons -join ' | ')
            if(-not ($row.texts -ccontains 'Game network compatibility: current value Not available here')){throw ('The row is not marked Not available here: '+$seen)}
            if(-not ($row.texts -ccontains $sentence)){throw ('The row does not say why: '+$seen)}
            if($row.buttons -contains 'Retry'){throw ('The row offers Retry: '+$seen)}
            if(@($row.texts|Where-Object {$_ -like '*FULL_LANGUAGE_REQUIRED*'}).Count){throw ('The row shows the raw code: '+$seen)}
        }
    }
    Test-Arm 'A scripted Windows setting is refused at review before the operations folder is made, and one the helper reads itself still checks' {
        $freshData=Join-Path $work 'scripted-review-data'
        try{
            New-Item -ItemType Directory -Force -Path $freshData|Out-Null
            $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$freshData
            Set-LanguageMode 'FullLanguage'
            Select-Setting
            Switch-Constrained 'Windows tweaks' {
                $preview=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksPreview'))
                $preview -and $preview.Current.IsEnabled
            }
            $script:clicked=$false
            $script:status=''
            $before=Get-Name 'WindowsTweaksStatus'
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksPreview'}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:clicked -and $script:status -cne $before -and ($script:status -ceq "Couldn't review Windows changes" -or $script:status -clike '*review' -or $script:status -ceq 'Selected values already match' -or $script:status -ceq "Couldn't prepare these changes. Select Refresh and try again.")
            } {'Clicked: '+$script:clicked+' || status: '+$script:status}
            if(Test-Path -LiteralPath (Join-Path $freshData 'operations')){throw ('The refused review made the operations folder'+$(if($waited){' || '+$waited}))}
            if($waited){throw $waited}
            $detail=[string](Get-Name 'WindowsTweaksDetail')
            if($script:status -cne "Couldn't review Windows changes" -or -not $detail.Contains($sentence)){throw ('The review was not refused. Status: '+$script:status+' || detail: '+$detail)}
            Test-HelperReview
        } finally {
            try{Close-App}finally{
                $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Remove-DataRoot $freshData
            }
        }
    }
    Test-Arm 'The Windows settings review folder has the owner and access rules of a folder the app makes itself' {
        $root=Join-Path $work 'review-data'
        try{
            New-Item -ItemType Directory -Force -Path $root|Out-Null
            $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$root
            Test-HelperReview
            Close-App
            $sections=[Security.AccessControl.AccessControlSections]'Owner, Access'
            $made=[IO.Directory]::CreateDirectory((Join-Path $root ('operations\windows-settings-'+[guid]::NewGuid().ToString('N'))))
            try{$expected=(Get-Acl -LiteralPath $made.FullName).GetSecurityDescriptorSddlForm($sections)}finally{$made.Delete()}
            $reviews=@(Get-ChildItem -LiteralPath (Join-Path $root 'operations') -Directory -Filter 'windows-settings-*')
            if(-not $reviews.Count){throw 'The review left no folder to compare'}
            foreach($review in $reviews){
                $actual=(Get-Acl -LiteralPath $review.FullName).GetSecurityDescriptorSddlForm($sections)
                if($actual -cne $expected){throw ('Review folder: '+$actual+' || app folder: '+$expected)}
            }
        } finally {
            try{Close-App}finally{
                $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
                Remove-DataRoot $root
            }
        }
    }
    Test-Arm 'The last saved settings stay on and say why when turning them off is refused' {Test-SavedSettingsOff}
    Test-Arm 'Saved settings with a running session stay on, the session keeps running, and the refusal is shown' {Test-SavedSettingsOff -WithSession}
    Test-Arm 'Keeping saved settings at sign-in is refused before the saved settings lock is made' {
        Close-App
        $start=Get-Tree $operations
        $lock=Join-Path $operations 'launch-profiles.lock'
        try{
            New-SavedSettings|Out-Null
            $like='*sign-in start for saved launch settings couldn''t be updated*'
            $seen=(Get-LogLines $like).Count
            Open-App 'profiles'
            $script:lines=@()
            $waited=Wait-Result {$script:lines=Get-LogLines $like;$script:lines.Count -gt $seen} {'Log lines: '+($script:lines -join ' | ')}
            Close-App
            if(Test-Path -LiteralPath $lock){throw ('The saved settings lock was made'+$(if($waited){' || '+$waited}))}
            if($waited){throw $waited}
            if($script:lines[-1] -cnotlike ('*'+$sentence)){throw ('The refusal was not logged: '+$script:lines[-1])}
        } finally {
            try{Close-App}finally{Remove-Made $operations $start}
        }
    }
    Test-Arm 'Turning a saved process rule on is refused before the rule file changes' {Test-RuleClick 'ProcessToggleRule'}
    Test-Arm 'Deleting a saved process rule is refused before the rule file changes' {Test-RuleClick 'ProcessDeleteRule'}
    Test-Arm 'Applying a process profile is refused before its recovery folder or lock file is made' {
        $freshData=Join-Path $work 'profile-apply-data'
        try{
            New-Item -ItemType Directory -Force -Path $freshData|Out-Null
            $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$freshData
            $settings=Join-Path $freshData 'settings'
            $lock=Join-Path $settings 'process-profile-operation.lock'
            $logs=Join-Path $freshData 'logs'
            $files={@(Get-Tree $freshData|Where-Object {-not $_.StartsWith($logs,[StringComparison]::OrdinalIgnoreCase)})}
            Set-LanguageMode 'FullLanguage'
            Open-App 'profiles'
            Wait-Until {Invoke-ById 'BackgroundTab'} {'The Background limits tab did not open.'}
            $script:apply=$null
            Wait-Until {
                $script:apply=$null
                $panel=(Get-Window).FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new((Has $A::NameProperty 'Review changes'),(Has $A::ControlTypeProperty $CT::Button)))
                while($panel -and -not $script:apply){
                    $panel=[Windows.Automation.TreeWalker]::RawViewWalker.GetParent($panel)
                    $found=@(if($panel){$panel.FindAll($TS::Descendants,[Windows.Automation.AndCondition]::new((Has $A::NameProperty 'Apply changes'),(Has $A::ControlTypeProperty $CT::Button)))})
                    if($found.Count -eq 1){$script:apply=$found[0]}
                }
                $script:apply -and $script:apply.Current.IsEnabled
            } {'The Apply button was not ready. Texts: '+((Get-Texts) -join ' | ')}
            $hadSettings=Test-Path -LiteralPath $settings
            $before=& $files
            Set-LanguageMode 'ConstrainedLanguage'
            $script:apply.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            $script:made=$false
            $script:texts=@()
            $waited=Wait-Result {
                if((Test-Path -LiteralPath $lock) -or (-not $hadSettings -and (Test-Path -LiteralPath $settings))){$script:made=$true}
                $script:texts=@(Get-Texts)
                $script:texts -ccontains 'Couldn''t confirm changes' -and @($script:texts|Where-Object {$_ -clike ($sentence+'*')}).Count
            } {'Texts: '+($script:texts -join ' | ')}
            Close-App
            $after=& $files
            if($script:made -or (-not $hadSettings -and (Test-Path -LiteralPath $settings))){throw ('The refused Apply made the recovery folder or its lock file'+$(if($waited){' || '+$waited}))}
            if($waited){Assert-Unchanged 'The data folder' $before $after $waited}
            Assert-Unchanged 'The data folder' $before $after
        } finally {
            try{Close-App}finally{
                $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Remove-DataRoot $freshData
            }
        }
    }
    Test-Arm 'Saving a new process rule is refused before a rule file is made' {
        $name='roo-industries-constrained-'+[guid]::NewGuid().ToString('N')
        $target=Join-Path $work ($name+'.exe')
        $policy=Join-Path $data 'process-rules'
        $process=$null
        try{
            Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $target
            $process=Start-Process -FilePath $target -ArgumentList '-n','900','127.0.0.1' -WindowStyle Hidden -PassThru
            Set-LanguageMode 'FullLanguage'
            Open-App 'profiles'
            $script:status=''
            Wait-Until {Invoke-ById 'ProcessesTab'} {'The Processes tab did not open.'}
            Wait-Until {Invoke-ById 'ProcessRefresh'} {'The process list did not load.'}
            Select-ComboChoice (Get-Window) 'ProcessPicker' ('*'+$name+'*')|Out-Null
            Wait-Until {$script:status=Get-Name 'ProcessStatus';$script:status -clike 'Settings for*'} {'Status: '+$script:status}
            Select-ComboChoice (Get-Window) 'cpuPriority' 'Below normal'|Out-Null
            Wait-Until {Invoke-ById 'ProcessPreview'} {'Status: '+(Get-Name 'ProcessStatus')}
            Wait-Until {$script:status=Get-Name 'ProcessStatus';$script:status -ceq 'Review these changes.'} {'Status: '+$script:status+' || detail: '+(Get-Name 'ProcessDetail')}
            (Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'ProcessSavedRules')).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
            Wait-Until {$box=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'ProcessRuleName'));if($box){$box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('Constrained rule')};[bool]$box} {'The rule name box is missing.'}
            $ready={$save=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'ProcessSaveRule'));$save -and $save.Current.IsEnabled}
            Wait-Until $ready {'Status: '+(Get-Name 'ProcessStatus')}
            Switch-Constrained 'Games' $ready
            $before=Get-Contents @($policy)
            Wait-Until {Invoke-ById 'ProcessSaveRule'} {'Status: '+(Get-Name 'ProcessStatus')}
            $waited=Wait-Result {$script:status=Get-Name 'ProcessStatus';$script:status -clike 'Saved rules*' -or $script:status -clike 'Rule saved*'} {'Status: '+$script:status}
            $detail=Get-Name 'ProcessDetail'
            Close-App
            $after=Get-Contents @($policy)
            if($waited){Assert-Unchanged 'The rules folder' $before $after $waited}
            if($script:status -cne 'Saved rules need attention.' -or $detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. Status: '+$script:status+' || detail: '+$detail)}
            Assert-Unchanged 'The rules folder' $before $after
        } finally {
            try{Close-App}finally{
                try{if($problem=Stop-RooIndustriesTestProcess $process){throw $problem}}
                finally{Remove-Item -LiteralPath $target,$languageFile -Force -ErrorAction SilentlyContinue;Remove-DataRoot $policy}
            }
        }
    }
    Test-Arm 'Restoring a saved app cleanup is refused before its journal changes' {
        $start=Get-Tree $operations
        $folder=Join-Path $operations ('cleanup-batch-'+[guid]::NewGuid().ToString('N'))
        $removal=Join-Path $operations ('removal-'+[guid]::NewGuid().ToString('N'))
        try{
            New-Item -ItemType Directory -Force -Path $folder,$removal|Out-Null
            Set-LanguageMode 'FullLanguage'
            $entryId=[guid]::NewGuid().ToString('N')
            $plan=[ordered]@{
                schemaVersion=1;kind='bulk-uninstall-plan';queueId=[guid]::NewGuid().ToString('N');owner=$script:owner;createdAtUtc='2026-01-01T00:00:00Z';fixtureRoot=$null
                entries=@([ordered]@{entryId=$entryId;appId='constrained-fixture';displayName='Constrained fixture';sourceType='registry'});cleanupMode='fresh-review-after-removal'
            }
            Write-Json (Join-Path $removal 'journal.json') ([ordered]@{
                schemaVersion=1;kind='bulk-uninstall-journal';status='cleanup-review-required';reviewSha256='C'*64;plan=$plan
                entries=@([ordered]@{entryId=$entryId;appId='constrained-fixture';state='removed';attemptCount=1;invocation=$null;outcome=$null;error=$null;registrationAbsent=$true;updatedAtUtc='2026-01-01T00:00:00Z'})
                bootTimeUtc='2026-01-01T00:00:00Z';updatedAtUtc='2026-01-01T00:00:00Z'
            })
            $operationId=[guid]::NewGuid().ToString('N')
            $part=[ordered]@{
                schemaVersion=1;owner=$script:owner;operationId=$operationId;source='registry';appId='constrained-fixture';displayName='Constrained fixture'
                providerIdentityHash='A'*64;inventoryHash='B'*64;selection=@();registry=$null;files=$null
            }
            $partPath=Join-Path $folder 'part-preview.json'
            Write-Json $partPath $part
            $operation=[ordered]@{previewPath=$partPath;reviewHash=(Get-Sha $partPath);journalPath=(Join-Path $folder 'part-journal.json')}
            $batch=[ordered]@{schemaVersion=1;batchId=[guid]::NewGuid().ToString('N');owner=$script:owner;parts=@([ordered]@{preview=$part;operation=$operation})}
            $preview=Join-Path $folder 'preview.json'
            Write-Json $preview $batch
            Write-Json (Join-Path $folder 'journal.json') ([ordered]@{
                schemaVersion=1;previewPath=$preview;reviewHash=(Get-Sha $preview);preview=$batch;restoreStarted=$false;status='applied'
                cancellationId=$null;entries=@([ordered]@{operationId=$operationId;status='applied';error=$null});updatedAtUtc='2026-01-01T00:00:00Z'
            })
            Open-App 'uninstall'
            $ready={
                $restore=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'RemovedFilesRestore'))
                $restore -and $restore.Current.IsEnabled
            }
            Wait-Until $ready {'The saved cleanup was not offered. || shown: '+((Get-Texts) -join ' | ')}
            Switch-Constrained 'Remove apps' $ready
            $before=Get-Contents @($folder,$removal)
            $script:clicked=$false
            $script:status=''
            $script:shown=@()
            $waited=Wait-Result {
                if(-not $script:clicked -and (Invoke-ById 'RemovedFilesRestore')){$script:clicked=$true}
                $script:status=Get-Name 'RemovedFilesStatus'
                $script:shown=Get-Texts
                $script:clicked -and $script:status -clike 'Couldn''t undo*'
            } {'Clicked: '+$script:clicked+' || status: '+$script:status+' || shown: '+($script:shown -join ' | ')}
            Close-App
            $after=Get-Contents @($folder,$removal)
            if($waited){Assert-Unchanged 'The cleanup journal' $before $after $waited}
            if($script:status -cne 'Couldn''t undo this cleanup.' -or -not ($script:shown -ccontains $sentence)){throw ('The refusal was not shown. Status: '+$script:status+' || shown: '+($script:shown -join ' | '))}
            Assert-Unchanged 'The cleanup journal' $before $after
        } finally {
            try{Close-App}finally{
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Remove-Made $operations $start
            }
        }
    }
    Test-Arm 'Creating a restore point is refused before a restore point folder is made' {
        $start=Get-Tree $operations
        $points={@(Get-ChildItem -LiteralPath $operations -Directory -Filter 'restore-point-*' -ErrorAction SilentlyContinue|Sort-Object FullName|ForEach-Object {$_.FullName+'='})}
        $before=& $points
        try{
            Open-App 'windows'
            $script:step=0
            $script:status=''
            $script:detail=''
            $waited=Wait-Result {
                $window=Get-Window
                if($script:step -eq 0 -and (Show-Advanced $window)){
                    $tools=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksProfileTools'))
                    if($tools){$tools.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand();$script:step=1}
                }
                if($script:step -eq 1 -and (Invoke-ById 'WindowsRestorePoints')){$script:step=2}
                if($script:step -eq 2){
                    $create=$window.FindFirst($TS::Descendants,(Has $A::NameProperty ('Create restore point'+[char]0x2026)))
                    if(-not $create){return $false}
                    $create.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                    $script:step=3
                }
                if($script:step -eq 3 -and (Invoke-ById 'PrimaryButton')){$script:step=4}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:detail=Get-Name 'WindowsTweaksDetail'
                $script:step -eq 4 -and $script:status -cnotlike 'Creating*' -and $script:status -clike '*restore point*'
            } {'Step: '+$script:step+' || status: '+$script:status+' || detail: '+$script:detail}
            Close-App
            $after=& $points
            if($waited){Assert-Unchanged 'The restore point folders' $before $after $waited}
            $seen='Status: '+$script:status+' || detail: '+$script:detail
            if($script:status -cne 'Couldn''t confirm the restore point.' -or $script:detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. '+$seen)}
            Assert-Unchanged 'The restore point folders' $before $after
        } finally {
            try{Close-App}finally{Remove-Made $operations $start}
        }
    }
    Test-Arm 'With the motherboard read refused, the first BIOS setup stays off, says why and saves nothing' {
        $packages=Join-Path $data 'firmware\packages'
        $firmware=Join-Path $data 'firmware'
        $start=Get-Tree $firmware
        try{
            Open-App 'tools'
            $script:step=0
            $script:message=''
            $waited=Wait-Result {
                if($script:step -eq 0 -and (Invoke-ById 'OpenFirmware')){$script:step=1}
                $script:message=Get-Name 'FirmwareMessage'
                $busy=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'FirmwareBusy'))
                $script:step -eq 1 -and $script:message -ceq $sentence -and (-not $busy -or $busy.Current.IsOffscreen)
            } {'Step: '+$script:step+' || message: '+$script:message}
            if(Test-Path -LiteralPath $packages){throw ('The setup saved files: '+(@(Get-ChildItem -LiteralPath $packages -Recurse -Force).FullName -join ' | ')+$(if($waited){' || '+$waited}))}
            if($waited){throw $waited}
            $load=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'LoadFirmwareSettings'))
            if(-not $load -or $load.Current.IsEnabled){throw 'The BIOS download is missing or can be started'}
        } finally {
            try{if($script:app -and -not $script:app.HasExited){Invoke-ById 'CancelFirmwareSetup'|Out-Null}}finally{
                try{Close-App}finally{Remove-Made $firmware $start}
            }
        }
    }
    Test-Arm 'A Windows setting reviewed before PowerShell is locked down is refused at Apply and saves nothing' {
        $choices=Join-Path $data 'settings\windows-choices.json'
        $start=Get-Tree $operations
        try{
            Set-LanguageMode 'FullLanguage'
            Select-Setting
            $script:clicked=$false
            Wait-Until {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksPreview'}
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $script:clicked -and $approval -and $approval.Current.IsEnabled
            } {'Clicked: '+$script:clicked+' || status: '+(Get-Name 'WindowsTweaksStatus')+' || detail: '+(Get-Name 'WindowsTweaksDetail')}
            Switch-Constrained 'Windows tweaks' {
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $approval -and $approval.Current.IsEnabled
            }
            $files={@(Get-Tree $operations)+@($choices+'='+$(if(Test-Path -LiteralPath $choices){Get-Sha $choices}))}
            $before=& $files
            $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
            $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            $script:clicked=$false
            $script:status=''
            $earlier=Get-Name 'WindowsTweaksStatus'
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksApply'}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:clicked -and $script:status -cne $earlier -and ($script:status -cin 'Windows settings saved','Profile saved' -or $script:status -clike "Couldn't *" -or $script:status -clike '*need attention' -or $script:status -clike '*not confirmed')
            } {'Clicked: '+$script:clicked+' || status: '+$script:status}
            $detail=Get-Name 'WindowsTweaksDetail'
            Close-App
            $after=& $files
            if($waited){Assert-Unchanged 'The saved Windows choices or the operations folder' $before $after $waited}
            if($script:status -cne "Couldn't confirm these changes" -or $detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. Status: '+$script:status+' || detail: '+$detail)}
            Assert-Unchanged 'The saved Windows choices or the operations folder' $before $after
        } finally {
            try{Close-App}finally{
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Remove-Made $operations $start
            }
        }
    }
    Test-Arm 'A Windows setting that turns scripted after its review is refused at Apply and saves nothing' {
        $fixture=Join-Path $work 'windows-fixture.json'
        $scripted=Join-Path $work 'scripted-preview.json'
        $start=Get-Tree $operations
        try{
            Clear-Choices
            Invoke-Host 'tweak-fixture-create' @{fixturePath=$fixture}
            $document=Get-Content -LiteralPath $fixture -Raw -Encoding UTF8|ConvertFrom-Json
            $address=[ordered]@{kind='dns-over-https';target='1.1.1.1';property='configuration'}
            $read=[ordered]@{address=$address;identity='dns-over-https:1.1.1.1:configuration';binding='dns-over-https:1.1.1.1';value=[ordered]@{template='https://cloudflare-dns.com/dns-query';allowFallback=$false;autoUpgrade=$false}}
            $document.controls|Add-Member -NotePropertyName 'DNS-OVER-HTTPS|1.1.1.1|CONFIGURATION' -NotePropertyValue $read
            [IO.File]::WriteAllText($fixture,($document|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
            $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
            Set-LanguageMode 'FullLanguage'
            Select-Setting 'explorer.file-extensions' 'File extensions' @('Show','Hide')
            $script:clicked=$false
            Wait-Until {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksPreview'}
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $script:clicked -and $approval -and $approval.Current.IsEnabled
            } {'Clicked: '+$script:clicked+' || status: '+(Get-Name 'WindowsTweaksStatus')+' || detail: '+(Get-Name 'WindowsTweaksDetail')}
            Invoke-Host 'tweak-preview' @{fixturePath=$fixture;profileId='my-settings';selections=@(@{settingId='windows.2c463a1ebb8644e1';optionId='choice-696e67767182f287'});outputPath=$scripted}
            Invoke-Host 'tweak-apply' @{fixturePath=$fixture;previewPath=$scripted;reviewHash=(Get-Sha $scripted)}
            Switch-Constrained 'Windows tweaks' {
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $approval -and $approval.Current.IsEnabled
            }
            $logs=Join-Path $data 'logs'
            $files={@(Get-Tree $data|Where-Object {-not $_.StartsWith($logs,[StringComparison]::OrdinalIgnoreCase)})}
            $before=& $files
            $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
            $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            $script:clicked=$false
            $script:status=''
            $earlier=Get-Name 'WindowsTweaksStatus'
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksApply'}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:clicked -and $script:status -cne $earlier -and ($script:status -cin 'Windows settings saved','Profile saved' -or $script:status -clike "Couldn't *" -or $script:status -clike '*need attention' -or $script:status -clike '*not confirmed')
            } {'Clicked: '+$script:clicked+' || status: '+$script:status}
            $detail=Get-Name 'WindowsTweaksDetail'
            Close-App
            $after=& $files
            if($waited){Assert-Unchanged 'The data folder' $before $after $waited}
            if($script:status -cne "Couldn't confirm these changes" -or $detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. Status: '+$script:status+' || detail: '+$detail)}
            Assert-Unchanged 'The data folder' $before $after
        } finally {
            try{Close-App}finally{
                Remove-Item Env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $languageFile,$fixture,$scripted -Force -ErrorAction SilentlyContinue
                Restore-Choices
                Remove-Made $operations $start
            }
        }
    }
    Test-Arm 'A Windows setting whose review file changed before PowerShell is locked down is refused at Apply and saves nothing' {
        $start=Get-Tree $operations
        try{
            Clear-Choices
            Set-LanguageMode 'FullLanguage'
            Select-Setting
            $script:clicked=$false
            Wait-Until {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksPreview'}
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $script:clicked -and $approval -and $approval.Current.IsEnabled
            } {'Clicked: '+$script:clicked+' || status: '+(Get-Name 'WindowsTweaksStatus')+' || detail: '+(Get-Name 'WindowsTweaksDetail')}
            $reviewed=@(Get-ChildItem -LiteralPath $operations -Directory -Filter 'windows-settings-*'|Where-Object {$start -notcontains ($_.FullName+'=')}|ForEach-Object {Join-Path $_.FullName 'preview.json'}|Where-Object {Test-Path -LiteralPath $_})
            if($reviewed.Count -ne 1){throw ('The review file was not found once: '+($reviewed -join ' | '))}
            [IO.File]::AppendAllText($reviewed[0],' ')
            Switch-Constrained 'Windows tweaks' {
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $approval -and $approval.Current.IsEnabled
            }
            $logs=Join-Path $data 'logs'
            $files={@(Get-Tree $data|Where-Object {-not $_.StartsWith($logs,[StringComparison]::OrdinalIgnoreCase)})}
            $before=& $files
            $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
            $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            $script:clicked=$false
            $script:status=''
            $earlier=Get-Name 'WindowsTweaksStatus'
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksApply'}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:clicked -and $script:status -cne $earlier -and ($script:status -cin 'Windows settings saved','Profile saved' -or $script:status -clike "Couldn't *" -or $script:status -clike '*need attention' -or $script:status -clike '*not confirmed')
            } {'Clicked: '+$script:clicked+' || status: '+$script:status}
            $detail=Get-Name 'WindowsTweaksDetail'
            Close-App
            $after=& $files
            if($waited){Assert-Unchanged 'The data folder' $before $after $waited}
            if($script:status -cne "Couldn't confirm these changes" -or $detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. Status: '+$script:status+' || detail: '+$detail)}
            Assert-Unchanged 'The data folder' $before $after
        } finally {
            try{Close-App}finally{
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Restore-Choices
                Remove-Made $operations $start
            }
        }
    }
    Test-Arm 'Turning off saved settings is refused when PowerShell is locked down while the app waits for the saved settings lock' {
        Close-App
        $start=Get-Tree $operations
        $aside=Join-Path $work 'saved-settings-aside'
        $lock=$null
        try{
            Set-LanguageMode 'FullLanguage'
            New-Item -ItemType Directory -Force -Path $aside|Out-Null
            Get-ChildItem -LiteralPath $operations -Directory -Filter 'launch-profile-*' -ErrorAction SilentlyContinue|Move-Item -Destination $aside
            $saved=New-SavedSettings
            $lock=[IO.File]::Open((Join-Path $operations 'launch-profiles.lock'),'OpenOrCreate','ReadWrite','None')
            $before=Get-Contents $saved.Folder
            Open-App 'profiles'
            $entry='ROO_INDUSTRIES_VALUE_0='+(Join-Path $appOut 'FullLanguage.Common.ps1')
            $probes={param($Since)@(Get-Process powershell -ErrorAction SilentlyContinue|Where-Object {[RooIndustriesChildEnvironment]::Has($_.Id,$script:app.Id,$entry,$Since)}|ForEach-Object Id)}
            $script:quiet=0
            Wait-Until {
                $off=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'GameSessionProfileOff'))
                if($off -and $off.Current.IsEnabled -and -not (& $probes ([DateTime]::MinValue)).Count){$script:quiet++}else{$script:quiet=0}
                $script:quiet -ge 8
            } {'The saved settings did not show, or the app kept checking PowerShell. || status: '+(Get-Name 'GameSessionStatus')}
            $off=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'GameSessionProfileOff'))
            $clicked=[DateTime]::Now
            $off.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            $first=$null
            $deadline=[DateTime]::UtcNow.AddSeconds(240)
            while($true){
                $running=@(& $probes $clicked)
                if(-not $first){$first=$running|Select-Object -First 1}elseif($running -notcontains $first){break}
                Start-Sleep -Milliseconds 20
                if([DateTime]::UtcNow -gt $deadline){throw ('The first check did not '+$(if($first){'finish'}else{'run'})+'. || status: '+(Get-Name 'GameSessionStatus')+' || detail: '+(Get-Name 'GameSessionDetail'))}
            }
            $early=Get-Name 'GameSessionStatus'
            if($early -clike 'Couldn''t turn off*' -or $early -clike 'Saved settings turned off*'){throw ('The app finished before the lock was released. Status: '+$early+' || detail: '+(Get-Name 'GameSessionDetail'))}
            Set-LanguageMode 'ConstrainedLanguage'
            $lock.Dispose()
            $lock=$null
            $script:status=''
            $script:detail=''
            $waited=Wait-Result {
                $script:status=Get-Name 'GameSessionStatus'
                $script:detail=Get-Name 'GameSessionDetail'
                $script:status -clike 'Couldn''t turn off*' -or $script:status -clike 'Saved settings turned off*'
            } {'Status: '+$script:status+' || detail: '+$script:detail}
            Close-App
            $after=Get-Contents $saved.Folder
            if($waited){Assert-Unchanged 'The saved settings' $before $after $waited}
            if($script:status -cne 'Couldn''t turn off the saved settings.' -or $script:detail -cnotlike ($sentence+'*')){throw ('The refusal was not shown. Status: '+$script:status+' || detail: '+$script:detail+(Get-AppLog 40))}
            Assert-Unchanged 'The saved settings' $before $after
        } finally {
            try{Close-App}finally{
                if($lock){$lock.Dispose()}
                Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue
                Remove-Made $operations $start
                Get-ChildItem -LiteralPath $aside -Directory -ErrorAction SilentlyContinue|Move-Item -Destination $operations
                Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    Test-Arm 'A preset that keeps only the settings available here reports its scripted reads, and its Apply is refused under Constrained Language before the fixture changes' {
        $fixture=Join-Path $work 'preset-fixture.json'
        $preview=Join-Path $work 'preset-preview.json'
        $body=Join-Path $work 'preset-apply.txt'
        try{
            Invoke-Host 'tweak-fixture-create' @{fixturePath=$fixture}
            Invoke-Host 'tweak-preview' @{fixturePath=$fixture;profileId='preset-check';presetId='oosu.ai-settings'}
            if((ConvertFrom-Json $script:reply).data.scripted -ne $true){throw ('The preset review did not report its scripted reads: '+$script:reply)}
            Invoke-Host 'tweak-preview' @{fixturePath=$fixture;profileId='preset-check';presetId='oosu.ai-settings';outputPath=$preview}
            $before=Get-Sha $fixture
            $quoted=@($preview,(Get-Sha $preview),$fixture)|ForEach-Object {"'"+$_.Replace("'","''")+"'"}
            $run=Get-ConstrainedRun (Join-Path $appRoot 'backend\scripts\Invoke-WindowsTweaks.ps1') "-Action Apply -PreviewPath $($quoted[0]) -ReviewHash $($quoted[1]) -FixturePath $($quoted[2]) -ConfirmApply" $body
            $command="`$ExecutionContext.SessionState.LanguageMode='ConstrainedLanguage';"+$run
            $ErrorActionPreference='Continue'
            $output=(@(& (Join-Path $PSHOME 'powershell.exe') -NoProfile -OutputFormat Text -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) 2>&1)|ForEach-Object {[string]$_}) -join ' | '
            $code=$LASTEXITCODE
            $ErrorActionPreference='Stop'
            if((Get-ConstrainedMode $body) -cne 'ConstrainedLanguage' -or $code -eq 0 -or $output -notlike '*FULL_LANGUAGE_REQUIRED*'){throw ('The preset Apply was not refused. Exit: '+$code+' || '+$output)}
            if((Get-Sha $fixture) -cne $before){throw 'The preset Apply changed the fixture under Constrained Language'}
        } finally {
            Remove-Item -LiteralPath $fixture,$preview,$body,($body+'.mode') -Force -ErrorAction SilentlyContinue
        }
    }
    Test-Arm 'A Windows apply that fails in Full Language after the click keeps the requested choices, as before' {
        $fixture=Join-Path $work 'windows-fixture.json'
        $changed=Join-Path $work 'changed-preview.json'
        $start=Get-Tree $operations
        try{
            Clear-Choices
            Set-LanguageMode 'FullLanguage'
            Invoke-Host 'operations-secure' ([ordered]@{operationsRoot=$operations})
            Invoke-Host 'tweak-fixture-create' @{fixturePath=$fixture}
            $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
            Select-Setting 'explorer.file-extensions' 'File extensions' @('Show','Hide')
            $script:clicked=$false
            Wait-Until {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksPreview'}
                $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
                $script:clicked -and $approval -and $approval.Current.IsEnabled
            } {'Clicked: '+$script:clicked+' || status: '+(Get-Name 'WindowsTweaksStatus')+' || detail: '+(Get-Name 'WindowsTweaksDetail')}
            Invoke-Host 'tweak-preview' @{fixturePath=$fixture;profileId='my-settings';selections=@(@{settingId='windows.3ea6b90b43ac0657';optionId='choice-95a6ed84299d0109'});outputPath=$changed}
            Invoke-Host 'tweak-apply' @{fixturePath=$fixture;previewPath=$changed;reviewHash=(Get-Sha $changed)}
            $choices=Join-Path $data 'settings\windows-choices.json'
            $approval=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksApproval'))
            $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            $script:clicked=$false
            $script:status=''
            $earlier=Get-Name 'WindowsTweaksStatus'
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'WindowsTweaksApply'}
                $script:status=Get-Name 'WindowsTweaksStatus'
                $script:clicked -and $script:status -cne $earlier -and ($script:status -cin 'Windows settings saved','Profile saved' -or $script:status -clike "Couldn't *" -or $script:status -clike '*need attention' -or $script:status -clike '*not confirmed')
            } {'Clicked: '+$script:clicked+' || status: '+$script:status}
            $detail=Get-Name 'WindowsTweaksDetail'
            Close-App
            if($waited){throw $waited}
            if($script:status -cne 'Choices saved; Windows changes were not confirmed' -or $detail -cnotlike '*Settings changed since review*'){throw ('The failed apply was not shown with the choices kept. Status: '+$script:status+' || detail: '+$detail)}
            if(-not (Test-Path -LiteralPath $choices) -or (Get-Content -LiteralPath $choices -Raw -Encoding UTF8) -notlike '*explorer.file-extensions*'){throw 'The requested choices were not kept after the failed apply'}
        } finally {
            try{Close-App}finally{
                Remove-Item Env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $languageFile,$fixture,$changed -Force -ErrorAction SilentlyContinue
                Restore-Choices
                Remove-Made $operations $start
            }
        }
    }
    Test-Arm 'A saved app cleanup is refused at Restore after the mode switches, then restores in Full Language' {
        $run=Join-Path $operations ('cleanup-runs\'+[guid]::NewGuid().ToString('N'))
        $root=Join-Path $work 'removed-app'
        $backups=Join-Path $work 'removed-app-backup'
        $target=Join-Path $root 'settings.ini'
        $backup=Join-Path $backups 'settings.ini'
        $name='Constrained restore fixture'
        try{
            Set-LanguageMode 'FullLanguage'
            New-Item -ItemType Directory -Force -Path $root,$backups|Out-Null
            [IO.File]::WriteAllText($backup,'restored')
            Invoke-Host 'operations-secure' ([ordered]@{operationsRoot=$operations})
            New-Item -ItemType Directory -Force -Path $run|Out-Null
            Write-Json (Join-Path $run 'rollback-manifest.json') ([ordered]@{
                appId='constrained-restore-fixture';displayName=$name;executionStarted=$true;restoreSupported=$true;realSystemRollback=$false
                fixtureRoot=$root;backupRoot=$backups;fileBackups=@([ordered]@{itemId='settings';type='file';source=$target;backupPath=$backup;copied=$true})
            })
            Open-App 'uninstall'
            Wait-Until {
                if(-not (Select-Page 'Settings')){return $false}
                $simple=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'SimpleModeToggle'))
                if(-not $simple){return $false}
                $toggle=$simple.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
                if($toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::Off){$toggle.Toggle()}
                $toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::On -and (Select-Page 'Remove apps')
            } {'Advanced options did not turn on. || shown: '+((Get-Texts) -join ' | ')}
            $ready={
                $button=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'AppsCleanupRestoreFromBackupButton'))
                $button -and $button.Current.IsEnabled
            }
            $script:step=0
            Wait-Until {
                $window=Get-Window
                if($script:step -eq 0 -and (Invoke-ById 'LeftoversTab')){$script:step=1}
                if($script:step -eq 1){
                    $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'AppsCleanupSearchBox'))
                    if($search -and $search.Current.IsEnabled){$search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($name);$script:step=2}
                }
                if($script:step -eq 2){
                    $item=@($window.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $CT::ListItem))|Where-Object {@(Get-Names $_ $CT::Text) -ccontains $name})
                    if($item.Count){$item[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select();$script:step=3}
                }
                $script:step -eq 3 -and (& $ready)
            } {'Step: '+$script:step+' || shown: '+((Get-Texts) -join ' | ')}
            Switch-Constrained 'Remove apps' $ready
            $before=Get-Tree $run
            $states=@('Undo failed.','Couldn''t confirm undo.')
            $script:clicked=$false
            $script:shown=@()
            $waited=Wait-Result {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'AppsCleanupRestoreFromBackupButton'}
                $script:shown=@(Get-Texts)
                $script:clicked -and @($script:shown|Where-Object {$_ -cin $states -or $_ -clike 'Undo complete*'}).Count
            } {'Clicked: '+$script:clicked+' || shown: '+($script:shown -join ' | ')}
            if($waited){
                Close-App
                if(Test-Path -LiteralPath $target){throw ('The removed file was put back while PowerShell was locked down || '+$waited)}
                Assert-Unchanged 'The saved cleanup' $before (Get-Tree $run) $waited
            }
            $at=[array]::IndexOf($script:shown,$states[1])
            if($at -lt 0 -or $script:shown[$at+1] -cne $sentence){throw ('The refusal was not shown: '+($script:shown -join ' | '))}
            if(Test-Path -LiteralPath $target){throw 'The removed file was put back while PowerShell was locked down'}
            Assert-Unchanged 'The saved cleanup' $before (Get-Tree $run)
            Set-LanguageMode 'FullLanguage'
            $script:clicked=$false
            Wait-Until {
                if(-not $script:clicked){$script:clicked=Invoke-ById 'AppsCleanupRestoreFromBackupButton'}
                $script:shown=@(Get-Texts)
                $script:clicked -and $script:shown -ccontains 'Undo complete: 1 item put back.'
            } {'The refused restore did not finish in Full Language. Clicked: '+$script:clicked+' || shown: '+($script:shown -join ' | ')}
            Close-App
            if([IO.File]::ReadAllText($target) -cne 'restored'){throw 'The removed file was not put back'}
        } finally {
            try{Close-App}finally{Remove-Item -LiteralPath $languageFile,$run,$root,$backups -Recurse -Force -ErrorAction SilentlyContinue}
        }
    }
    Test-Arm 'A read script the app started ends with the app, even when it could not finish by itself' {
        $entry='ROO_INDUSTRIES_VALUE_0='+(Join-Path $appRoot 'backend\scripts\Get-InstalledAppInventory.ps1')
        $read=$null
        try{
            Set-LanguageMode 'FullLanguage'
            $open=$true
            $why='it was never seen'
            $deadline=[DateTime]::UtcNow.AddSeconds(240)
            while(-not $read){
                if([DateTime]::UtcNow -gt $deadline){throw ('The installed apps read could not be held: '+$why+'. '+(Get-Screen))}
                if($open){Open-App 'uninstall'}
                $found=Get-Process powershell -ErrorAction SilentlyContinue|Where-Object {[RooIndustriesChildEnvironment]::Has($_.Id,$script:app.Id,$entry,[DateTime]::MinValue)}|Select-Object -First 1
                try{if($found){$paused=[RooIndustriesChildEnvironment]::NtSuspendProcess($found.Handle);$why='pausing returned '+$paused+', ended: '+$found.HasExited;if($paused -eq 0 -and -not $found.HasExited){$read=$found}}}catch{$why=$_.Exception.Message}
                $open=$found -and -not $read
                Start-Sleep -Milliseconds 20
            }
            Close-App
        } finally {
            try{if($problem=Stop-RooIndustriesTestProcess $read){throw $problem}}
            finally{try{Close-App}finally{Remove-Item -LiteralPath $languageFile -Force -ErrorAction SilentlyContinue}}
        }
    }
    Close-App
    if($failures.Count){throw ($failures.Count.ToString()+' check(s) failed: '+($failures -join '; '))}
} finally {
    try {
        Close-App
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            try{if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force}}
            catch{$undeleted='The work folder could not be deleted: '+$_.Exception.Message;Write-Output ('FAIL '+$undeleted)}
        }
    }
}
if($undeleted){throw $undeleted}
