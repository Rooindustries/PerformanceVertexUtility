if ($null -eq ('RooIndustriesJobChild' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\JobChild.cs') -IgnoreWarnings
}
$null = [RooIndustriesJobChild]::DeadlineRecords

function ConvertTo-RooIndustriesEscapedBytes([byte[]]$Bytes) {
    $escaped = New-Object Text.StringBuilder
    foreach ($byte in $Bytes) {
        if ($byte -eq 92) { [void]$escaped.Append('\\') }
        elseif ($byte -eq 10) { [void]$escaped.Append('\n') }
        elseif ($byte -eq 13) { [void]$escaped.Append('\r') }
        elseif ($byte -ge 32 -and $byte -lt 127) { [void]$escaped.Append([char]$byte) }
        else { [void]$escaped.Append(('\x{0:X2}' -f $byte)) }
    }
    return $escaped.ToString()
}

function Get-RooIndustriesCompleteText([byte[]]$Bytes, [string]$Token) {
    $text = [Text.Encoding]::UTF8.GetString($Bytes)
    $marker = 'Record length ' + $Token + ': '
    $trailer = $text.LastIndexOf($marker, [StringComparison]::Ordinal)
    if ($trailer -lt 0 -or $text.Substring($trailer + $marker.Length) -notmatch '^(\d+)\r?\n\z') { return $null }
    $length = 0L
    if (-not [long]::TryParse($Matches[1], [ref]$length)) { return $null }
    if ([Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $trailer)) -ne $length) { return $null }
    return $text
}

function Get-RooIndustriesDeadlineReport([string]$Root, [string]$RecordName, [string]$Token, [string]$ErrorText) {
    $shown = New-Object System.Collections.Generic.List[string]
    $problems = New-Object System.Collections.Generic.List[string]
    $records = @{}
    try {
        $files = @(Get-ChildItem -LiteralPath $Root -File -ErrorAction Stop | Where-Object { $_.Name.StartsWith($RecordName + '.') })
        foreach ($file in $files) { $records[[IO.Path]::GetFileNameWithoutExtension($file.Name)] = @{} }
    } catch { $problems.Add('the record folder could not be listed: ' + $_.Exception.Message) }
    $opening = 'Deadline record start ' + $Token + ' '
    $closing = ' Deadline record end ' + $Token
    foreach ($line in @([string]$ErrorText -split "`r?`n")) {
        if (-not $line.StartsWith($opening, [StringComparison]::Ordinal)) { continue }
        try {
            if (-not $line.EndsWith($closing, [StringComparison]::Ordinal)) { throw 'the block is cut' }
            $parts = $line.Substring($opening.Length, $line.Length - $opening.Length - $closing.Length).Split(' ')
            if ($parts.Count -ne 3 -or $parts[1] -notin @('raw', 'text')) { throw 'the block is malformed' }
            if (-not $parts[0].StartsWith($RecordName + '.')) { throw 'the block names another record' }
            $bytes = [Convert]::FromBase64String($parts[2])
            if (-not $records.ContainsKey($parts[0])) { $records[$parts[0]] = @{} }
            $records[$parts[0]][$parts[1]] = $bytes
        } catch {
            $escaped = ConvertTo-RooIndustriesEscapedBytes ([Text.Encoding]::UTF8.GetBytes($line))
            $shown.Add("A deadline record block in the test's stderr could not be read ($($_.Exception.Message)): $escaped")
        }
    }
    foreach ($name in @($records.Keys | Sort-Object)) {
        $record = Join-Path $Root $name
        $textRecord = $record + '.txt'
        $rawRecord = $record + '.raw'
        $notes = New-Object System.Collections.Generic.List[string]
        $texts = New-Object System.Collections.Generic.List[object]
        if ($null -ne $records[$name]['text']) { $texts.Add($records[$name]['text']) }
        try { if (Test-Path -LiteralPath $textRecord) { $texts.Add([IO.File]::ReadAllBytes($textRecord)) } }
        catch { $notes.Add("Text record $textRecord could not be read: $($_.Exception.Message)") }
        $complete = $null
        foreach ($bytes in $texts) { if ($null -eq $complete) { $complete = Get-RooIndustriesCompleteText $bytes $Token } }
        if ($null -ne $complete) {
            $shown.Add($complete)
            $copied = $records[$name]['raw']
            $source = "from the test's stderr"
            $copy = $records[$name]['text']
            $textCopied = $null -ne $copy -and $null -ne (Get-RooIndustriesCompleteText $copy $Token)
            if ($null -eq $copied -and $textCopied) {
                $source = 'from disk'
                try { if (Test-Path -LiteralPath $rawRecord) { $copied = [IO.File]::ReadAllBytes($rawRecord) } }
                catch { $shown.Add("Raw record $rawRecord could not be read: $($_.Exception.Message)") }
            }
            if ($null -ne $copied) {
                $escaped = ConvertTo-RooIndustriesEscapedBytes $copied
                $heading = "Raw record $rawRecord ($($copied.Length) bytes, $source), escaped:"
                $shown.Add($heading + [Environment]::NewLine + $escaped)
            }
            continue
        }
        foreach ($bytes in $texts) { $notes.Add("Text record $textRecord is partial ($($bytes.Length) bytes)") }
        if ($notes.Count -eq 0) { $notes.Add("Text record $textRecord is missing") }
        $why = $notes.ToArray() -join '. '
        $raw = $records[$name]['raw']
        try { if ($null -eq $raw -and (Test-Path -LiteralPath $rawRecord)) { $raw = [IO.File]::ReadAllBytes($rawRecord) } }
        catch { $why += ". Raw record $rawRecord could not be read: $($_.Exception.Message)" }
        if ($null -eq $raw) {
            $shown.Add("$why. Raw record $rawRecord is missing")
            continue
        }
        $escaped = ConvertTo-RooIndustriesEscapedBytes $raw
        $shown.Add("$why. Raw record $rawRecord ($($raw.Length) bytes), escaped:" + [Environment]::NewLine + $escaped)
    }
    return [pscustomobject]@{ shown = $shown; problems = $problems }
}
