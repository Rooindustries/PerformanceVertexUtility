function Get-ConstrainedRun([string]$Script, [string]$Arguments, [string]$Body) {
    $root = Split-Path $Script -Parent
    $text = [regex]::Replace([IO.File]::ReadAllText($Script), '(?m)^\. \(Join-Path \$PSScriptRoot ''([^'']+)''\)', { param($m) $file = Join-Path $root $m.Groups[1].Value; if ([IO.File]::Exists($file)) { [IO.File]::ReadAllText($file) } else { $m.Value } })
    $text = $text.Replace('$PSScriptRoot', "'" + $root.Replace("'", "''") + "'").Replace('$PSCommandPath', "'" + $Script.Replace("'", "''") + "'")
    [IO.File]::WriteAllText($Body, $text, [Text.UTF8Encoding]::new($true))
    Remove-Item -LiteralPath ($Body + '.mode') -ErrorAction SilentlyContinue
    'Set-Content -LiteralPath ''' + ($Body + '.mode').Replace("'", "''") + ''' -Value $ExecutionContext.SessionState.LanguageMode; if ($ExecutionContext.SessionState.LanguageMode -cne ''ConstrainedLanguage'') { exit 90 }; try { Invoke-Expression (''& {'' + (Get-Content -LiteralPath ''' + $Body.Replace("'", "''") + ''' -Encoding UTF8 -Raw) + "`n} " + ''' + $Arguments.Replace("'", "''") + ''') } catch { $ErrorActionPreference = ''Stop''; throw }'
}
function Get-ConstrainedMode([string]$Body) { if (Test-Path -LiteralPath ($Body + '.mode')) { (Get-Content -LiteralPath ($Body + '.mode') -Raw).Trim() } else { '<not written>' } }
