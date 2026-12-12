function New-RooIndustriesGuardRun([string]$Directory) {
    $id = [guid]::NewGuid().ToString('N')
    [pscustomobject]@{
        Prefix = Join-Path $Directory $id
        Ready = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, "Global\$id")
    }
}

function Wait-RooIndustriesFixtureGuards($Run) {
    $ErrorActionPreference = 'Stop'
    $guards = @{}
    try {
        $directory = [IO.Path]::GetDirectoryName($Run.Prefix)
        $pattern = [IO.Path]::GetFileName($Run.Prefix) + '-*.plan'
        foreach ($plan in [IO.Directory]::GetFiles($directory, $pattern)) {
            $process = $null
            try {
                $record = [IO.File]::ReadAllText($plan) | ConvertFrom-Json
                $process = [Diagnostics.Process]::GetProcessById($record.processId)
                $null = $process.Handle
                if ($process.StartTime.ToUniversalTime().Ticks -ne $record.started) { throw 'Guard PID reused' }
                $guards[$record.result] = $process
            } catch {
                if ($process) { $process.Dispose() }
                "step=fixture-guard-process $($_.Exception.Message)"
            }
        }
        $null = $Run.Ready.Set()
        foreach ($file in $guards.Keys) {
            $guard = $guards[$file]
            try {
                if (!$guard.WaitForExit(120000)) {
                    'step=fixture-guard-timeout Guard did not finish'
                    continue
                }
                $result = [IO.File]::ReadAllText($file)
                if ($result -cmatch '^step=fixture-') { $result }
                elseif ($result -cne 'ok') { 'step=fixture-guard-result Invalid guard result' }
                elseif ($guard.ExitCode) { "step=fixture-guard-exit Guard exited with code $($guard.ExitCode)" }
            } catch { "step=fixture-guard-result $($_.Exception.Message)" }
        }
    } catch { "step=fixture-guard-plan $($_.Exception.Message)" }
    finally {
        $Run.Ready.Dispose()
        foreach ($guard in $guards.Values) { $guard.Dispose() }
    }
}
