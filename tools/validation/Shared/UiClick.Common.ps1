function Use-Control($e, [scriptblock]$act, [string]$Page = $script:ClickPage, [int]$Seconds = 60) {
    $label = 'missing control'
    $enabled = 'unknown'
    try {
        if (-not $e) { throw 'The control was not found.' }
        $label = $e.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::AutomationIdProperty)
        if (-not $label) { $label = $e.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::NameProperty) }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $enabled = $e.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::IsEnabledProperty)
            if ($enabled) { break }
            if ($watch.Elapsed.TotalSeconds -ge $Seconds) { throw "Timed out after $Seconds s waiting for the control to be enabled." }
            Start-Sleep -Milliseconds 100
        }
        & $act
    } catch {
        $failure = $_.Exception
        $patterns = 'none'
        if ($e) {
            try {
                $supported = $e.GetSupportedPatterns()
                if ($supported.Count) { $patterns = $supported.ProgrammaticName -join ', ' }
            } catch { $patterns = 'unavailable: ' + $_.Exception.Message }
        }
        $message = "Could not use '$label' on $Page (IsEnabled=$enabled, patterns=$patterns): " + $failure.Message
        $exception = [InvalidOperationException]::new($message, $failure)
        $exception.Data['UiControlFailure'] = $true
        throw $exception
    }
}

function Invoke-Element($e, [string]$Page = $script:ClickPage, [switch]$SelectFirst, [int]$Seconds = 60) {
    Use-Control $e {
        $p = $null
        if ($SelectFirst -and $e.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select() }
        elseif ($e.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke() }
        elseif (-not $SelectFirst -and $e.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select() }
        elseif ($e.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern, [ref]$p)) { $p.Toggle() }
        else { throw 'The control offers no Invoke, SelectionItem or Toggle pattern.' }
    } $Page $Seconds
}
