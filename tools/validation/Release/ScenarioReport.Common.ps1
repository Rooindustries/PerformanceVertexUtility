function Write-ScenarioFailureLines([string[]]$Lines) {
    $forwardFailure=$false
    foreach($line in $Lines){
        if($line -cmatch '^\S+ (FATAL|ERROR) (.*)$'){
            Log ($Matches[1]+' '+$Matches[2])
            $forwardFailure=$true
        }
        elseif($forwardFailure -and $line -notmatch '^(?:\d{4}-\d{2}-\d{2}T\S+|\d{2}:\d{2}:\d{2}\.\d+Z) '){
            Log $line
        }
        else{$forwardFailure=$false}
    }
}

function Get-LoadtimesFailureDetail([object[]]$Rows,[string[]]$Lines) {
    $bad=@($Rows|Where-Object {$_.note -match 'timeout|error' -or -not $_.complete_ms -or -not $_.usable_ms})
    $aborted=@($Lines|Where-Object {$_ -cmatch '^\S+ (FATAL|ERROR) '})
    $lastRow=$Rows|Where-Object {$_ -notin $bad}|Select-Object -Last 1
    $lastCompleted=if($lastRow){$lastRow.tour+' '+$lastRow.page+' '+$lastRow.visit}else{'none'}
    $abortDetail=($aborted -replace "^\S+ ","") -join " / "
    [pscustomobject]@{
        Bad=$bad
        Aborted=$aborted
        Detail=('rows='+$Rows.Count+' bad='+$bad.Count+' last completed='+$lastCompleted+
            ' abort='+$(if($abortDetail){$abortDetail}else{'none'}))
    }
}
