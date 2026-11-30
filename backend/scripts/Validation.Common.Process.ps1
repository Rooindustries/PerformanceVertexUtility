function Stop-RooIndustriesValidationTree {
    param([Diagnostics.Process]$Process)
    try { $started = $Process.StartTime } catch { $started = [Diagnostics.Process]::GetCurrentProcess().StartTime }
    $ids = [Collections.Generic.List[int]]::new()
    $ids.Add($Process.Id)
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    for ($index = 0; $index -lt $ids.Count; $index++) {
        foreach ($item in $all) {
            $id = [int]$item.ProcessId
            if ($item.ParentProcessId -eq $ids[$index] -and $item.CreationDate -ge $started -and -not $ids.Contains($id)) {
                $ids.Add($id)
            }
        }
    }
    foreach ($id in $ids) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Wait-Process -Id $ids.ToArray() -Timeout 30 -ErrorAction SilentlyContinue
}

function Stop-RooIndustriesValidationChild {
    param([Diagnostics.Process]$Process, [Threading.Tasks.Task[]]$Reads = @(), [string]$Message, [string[]]$OutputPath = @())
    Stop-RooIndustriesValidationTree $Process
    foreach ($read in $Reads) { try { [void]$read.Wait(10000) } catch { } }
    $said = @($Reads | Where-Object { $_.Status -eq 'RanToCompletion' } | ForEach-Object { $_.Result })
    $said += @($OutputPath | ForEach-Object { Get-Content -LiteralPath $_ -Raw -ErrorAction SilentlyContinue })
    throw "$Message. Output: $((($said | Where-Object { $_ }) -join ' ').Trim())"
}

function Wait-RooIndustriesValidationExit {
    param(
        [Parameter(Mandatory, Position = 0)][int]$Seconds,
        [Parameter(Mandatory, Position = 1)][string]$Label,
        [Parameter(Mandatory, ValueFromPipeline)][Diagnostics.Process]$Process,
        [string[]]$OutputPath = @()
    )
    process {
        try { $null = $Process.Handle } catch { }
        if (-not $Process.WaitForExit($Seconds * 1000)) {
            Stop-RooIndustriesValidationChild $Process -Message "$Label did not exit within $Seconds s" -OutputPath $OutputPath
        }
        $Process
    }
}

function Read-RooIndustriesValidationChild {
    param([Diagnostics.Process]$Process, [int]$Seconds, [string]$Label)
    $reads = [Threading.Tasks.Task[]]@($Process.StandardOutput.ReadToEndAsync(), $Process.StandardError.ReadToEndAsync())
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if (-not $Process.WaitForExit($Seconds * 1000)) {
        Stop-RooIndustriesValidationChild $Process $reads "$Label did not exit within $Seconds s"
    }
    $left = [int][math]::Max(0, $Seconds * 1000 - $clock.ElapsedMilliseconds)
    if (-not [Threading.Tasks.Task]::WaitAll($reads, $left)) {
        Stop-RooIndustriesValidationChild $Process $reads "$Label exited but a process it started kept its output open"
    }
    return @($reads[0].Result, $reads[1].Result)
}
