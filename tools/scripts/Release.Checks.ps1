if (-not ('RooIndustriesReleasePathNative' -as [type])) {
    Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class RooIndustriesReleasePathNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern uint GetFullPathNameW(string lpFileName, uint nBufferLength, StringBuilder lpBuffer, IntPtr lpFilePart);
    public static string FullPath(string path) {
        var buffer = new StringBuilder(32768);
        var length = GetFullPathNameW(path, (uint)buffer.Capacity, buffer, IntPtr.Zero);
        if (length == 0 || length >= buffer.Capacity) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "Windows could not normalize the path: " + path);
        return buffer.ToString();
    }
    public static int StreamOffset(string path) { int colon = path.IndexOf(':', path.LastIndexOf('\\') + 1); return colon == 1 && char.IsLetter(path[0]) ? path.IndexOf(':', 2) : colon; }
}
'@
}
function ConvertTo-ReleaseExtendedPath([string]$Path) {
    if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $Path }
    $plain = $Path.Replace('/', '\')
    $stream = ''; $offset = [RooIndustriesReleasePathNative]::StreamOffset($plain)
    if ($offset -ge 0) {
        $stream = $plain.Substring($offset)
        if ($stream.Substring(1) -cnotmatch '^[^\\/:*?"<>|]+(:\$DATA)?$') { throw ('Invalid stream name; refused: ' + $Path) }
        $plain = $plain.Substring(0, $offset)
    }
    $plain = [RooIndustriesReleasePathNative]::FullPath($plain)
    if ($plain.StartsWith('\\', [StringComparison]::Ordinal)) { return '\\?\UNC\' + $plain.Substring(2) + $stream }
    return '\\?\' + $plain + $stream
}

function Get-ReleaseToolPath([string]$Path) {
    $long = ConvertTo-ReleaseExtendedPath $Path
    $plain = if ($long.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { '\\' + $long.Substring(8) } else { $long.Substring(4) }
    if ([RooIndustriesReleasePathNative]::StreamOffset($plain) -ge 0) { throw 'stream paths are .NET-only; cmdlets take -Stream separately' }
    if ($plain.Length -ge 260) { throw ('Path reaches the 260-character tool limit; use a shorter frame: ' + $plain) }
    return $plain
}

function Get-ReleaseToolArguments([string[]]$Arguments) {
    foreach ($argument in $Arguments) {
        $match = [regex]::Match($argument, '(?:^|=)(?<path>(?:[A-Za-z]:[\\/]|\\\\).*)$')
        if ($match.Success -and -not $argument.StartsWith('/Sroosign=')) {
            $offset = $match.Groups['path'].Index
            $argument.Substring(0, $offset) + (Get-ReleaseToolPath $argument.Substring($offset))
        } else { $argument }
    }
}

function Get-ReleaseXamlIntermediatePath([string]$RepoRoot, [string]$ProjectRoot = $RepoRoot) {
    $relative = 'docs\internal\frontend\RooIndustries.OptimizationSuite.App'
    $project = [xml][IO.File]::ReadAllText((ConvertTo-ReleaseExtendedPath (Join-Path $ProjectRoot ($relative + '\RooIndustries.OptimizationSuite.App.csproj'))))
    $framework = $project.SelectSingleNode('//TargetFramework').InnerText
    $assembly = $project.SelectSingleNode('//AssemblyName').InnerText
    return Join-Path $RepoRoot ($relative + '\obj\x64\Release\' + $framework + '\win-x64\intermediatexaml\' + $assembly + '.dll')
}

function Assert-ReleasePathBound([string]$RepoRoot, [string]$ProjectRoot = $RepoRoot, [string[]]$OutputRoots = @()) {
    $count = 0; $maximum = 0
    if ($RepoRoot) {
        $path = Get-ReleaseXamlIntermediatePath $RepoRoot $ProjectRoot
        $maximum = $path.Length
        if ($path.Length -ge 260) { throw ('Release XAML path reaches the 260-character limit: ' + $path + '. Use a shorter source root.') }
    }
    foreach ($root in $OutputRoots) {
        $long = ConvertTo-ReleaseExtendedPath $root
        if (-not [IO.Directory]::Exists($long)) { continue }
        $pending = [Collections.Generic.Stack[string]]::new(); $pending.Push($long)
        while ($pending.Count) {
            $path = $pending.Pop()
            $plain = if ($path.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { '\\' + $path.Substring(8) } else { $path.Substring(4) }
            $count++; $maximum = [Math]::Max($maximum, $plain.Length)
            if ($plain.Length -ge 260) { throw ('Release output path reaches the 260-character limit: ' + $plain + '. Use a shorter source or output root.') }
            $attributes = [IO.File]::GetAttributes($path)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('Release path is a reparse point: ' + $plain) }
            if ($attributes -band [IO.FileAttributes]::Directory) { foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($path)) { $pending.Push($entry) } }
        }
    }
    Write-Host ('Assert-ReleasePathBound passed: ' + $(if ($RepoRoot) { 'source' } else { 'outputs' }) + '; checked ' + $count + ' paths; maximum ' + $maximum + ' characters.')
}

$script:ForbiddenReleaseScripts = @('Test-*', 'Measure-Optimizer*', 'Measure-ProcessControlFootprint*', 'Build-NativeProcessGovernor*', 'Start-NativeProcessGovernorSession*', 'Get-NativeProcessGovernorToolchain*', 'Build-OptimizerHost*', 'Validation.Common*', 'Get-RooIndustriesValidationTempArtifacts*', 'Scenario.*')

function Get-ReleaseScriptNames([string]$RepoRoot) {
    $path = Join-Path $RepoRoot 'tools\release\shipped-scripts.txt'
    $names = @(Get-Content -LiteralPath (Get-ReleaseToolPath $path) | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    foreach ($name in $names) {
        if ($name -notmatch '^[A-Za-z0-9._-]+\.(ps1|cmd)$') { throw "shipped-scripts.txt lists '$name', which is not a plain script file name." }
        if (Test-ForbiddenReleaseScript $name) { throw "shipped-scripts.txt lists $name, a scenario, test or developer script." }
    }
    $duplicate = @($names | Group-Object { $_.ToLowerInvariant() } | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($duplicate.Count -gt 0) { throw ('shipped-scripts.txt lists ' + ($duplicate -join ', ') + ' more than once.') }
    return $names
}

function Test-ForbiddenReleaseScript([string]$RelativePath) {
    $name = [IO.Path]::GetFileName($RelativePath)
    if ($RelativePath -match '(^|[\\/])GovernorScenarios([\\/]|$)') { return $true }
    foreach ($pattern in $script:ForbiddenReleaseScripts) { if ($name -like $pattern) { return $true } }
    return $false
}

$script:DevelopmentScriptsLine = '$script:RooIndustriesRelease=$false'
$script:ReleaseScriptsLine = '$script:RooIndustriesRelease=$true'

function Write-ReleaseFileManifest([string]$Directory, [string]$Name) {
    $lines = @(foreach ($file in @(($Name + '.exe'), ($Name + '.dll'), ($Name + '.runtimeconfig.json'), ($Name + '.deps.json'), 'Optimizer.Core.dll', 'hostfxr.dll', 'hostpolicy.dll', 'coreclr.dll', 'System.Private.CoreLib.dll')) {
        (Get-FileHash -LiteralPath (Get-ReleaseToolPath (Join-Path $Directory $file)) -Algorithm SHA256 -ErrorAction Stop).Hash + ' ' + $file
    })
    $config = Get-Content -LiteralPath (Get-ReleaseToolPath (Join-Path $Directory ($Name + '.runtimeconfig.json'))) -Raw -ErrorAction Stop | ConvertFrom-Json
    $options = $config.runtimeOptions
    if ($null -eq $options -or @($options.includedFrameworks | Where-Object { $_.name -ceq 'Microsoft.NETCore.App' }).Count -eq 0 -or $null -ne $options.PSObject.Properties['framework'] -or $null -ne $options.PSObject.Properties['frameworks']) {
        throw ($Name + '.runtimeconfig.json is not a self-contained runtime config. Publish ' + $Name + ' with --self-contained true.')
    }
    [IO.File]::WriteAllText((Get-ReleaseToolPath (Join-Path $Directory 'release-files.sha256')), (($lines -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($false))
}
function Test-ReleaseMarked([string]$Path) {
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
    if ($errors.Count) { return $false }
    $assignments = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ieq 'script:RooIndustriesRelease' }, $true))
    return $assignments.Count -eq 1 -and $assignments[0].Parent.Parent -eq $ast -and $assignments[0].Operator -eq 'Equals' -and $assignments[0].Right.Extent.Text -ceq '$true'
}

function Copy-ReleaseScripts([string]$RepoRoot, [string]$Stage) {
    $source = Join-Path $RepoRoot 'backend\scripts'
    $target = Join-Path $Stage 'backend\scripts'
    [IO.Directory]::CreateDirectory($target) | Out-Null
    foreach ($name in (Get-ReleaseScriptNames $RepoRoot)) {
        $file = Join-Path $source $name
        if (-not (Test-Path -LiteralPath (Get-ReleaseToolPath $file) -PathType Leaf)) { throw "shipped-scripts.txt lists $name, which is not in backend\scripts." }
        Copy-Item -LiteralPath (Get-ReleaseToolPath $file) -Destination (Get-ReleaseToolPath (Join-Path $target $name))
    }
    $common = Get-ReleaseToolPath (Join-Path $target 'BrandCompatibility.Common.ps1')
    $text = [IO.File]::ReadAllText($common)
    if (([regex]::Matches($text, [regex]::Escape($script:DevelopmentScriptsLine))).Count -ne 1) { throw "BrandCompatibility.Common.ps1 must contain $script:DevelopmentScriptsLine exactly once." }
    [IO.File]::WriteAllText($common, $text.Replace($script:DevelopmentScriptsLine, $script:ReleaseScriptsLine), [Text.UTF8Encoding]::new($false))
}

function Copy-ReleaseData([string]$RepoRoot, [string]$Stage) {
    $samples = @(
        'app-classification.sample.json', 'cleanup-deletion-manifest.sample.json',
        'dashboard-backend-status.sample.json', 'driver-hardware-summary.sample.json', 'driver-recommendation-catalog.sample.json',
        'game-session-profile-preview.sample.json', 'game-tune-session-restore-preview.sample.json', 'game-tune-session-status.sample.json', 'installed-app-inventory.sample.json',
        'leftover-scan-preview.sample.json', 'nvidia-nip-preview.sample.json', 'nvidia-profile-catalog.sample.json',
        'official-uninstall-preview.sample.json', 'process-classification.sample.json', 'process-governor-session-status.sample.json',
        'process-inventory.sample.json', 'process-profile-preview.sample.json', 'product-backend-status.sample.json', 'report-summary.sample.json',
        'stutter-optimization-preview.sample.json', 'telemetry-snapshot.sample.json', 'uninstall-cleanup-execution-plan.sample.json',
        'uninstall-queue.sample.json'
    )
    foreach ($entry in @(
        @('backend\catalogs', @('windows-tweaks.json', 'firmware-write-tests.json', 'launch-presets.json', 'stutter-optimization-ranking.json', 'nvidia-profile-inspector-nip-catalog.json', 'upstream-settings-inventory.json')),
        @('backend\profiles', @('*.json')), @('backend\samples', $samples), @('backend\uninstall', @('*.json')), @('modules', @('*.json')))) {
        $source = Join-Path $RepoRoot $entry[0]
        $destination = Join-Path $Stage $entry[0]
        [IO.Directory]::CreateDirectory($destination) | Out-Null
        foreach ($pattern in $entry[1]) {
            foreach ($file in (Get-ChildItem -LiteralPath (Get-ReleaseToolPath $source) -Filter $pattern -File)) { Copy-Item -LiteralPath (Get-ReleaseToolPath $file.FullName) -Destination (Get-ReleaseToolPath $destination) }
        }
    }
}

function Get-ReleaseScriptCalls([string]$RepoRoot, [string]$Stage) {
    $known = @{}
    foreach ($file in (Get-ChildItem -LiteralPath (Get-ReleaseToolPath (Join-Path $RepoRoot 'backend\scripts')) -File)) { if ($file.Extension -in '.ps1', '.cmd') { $known[$file.Name.ToLowerInvariant()] = $file.Name } }
    $quote = '["' + "'" + [char]96 + ']'
    $literal = [regex]::new($quote + '(?:[^"' + "'" + [char]96 + '\s]*[\\/])?([A-Za-z0-9_.-]+\.(?:ps1|cmd))' + $quote, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $sources = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @(
        @('backend\native\Optimizer.Core', '*.cs'), @('backend\native\Optimizer.Host', '*.cs'), @('backend\native\Optimizer.SessionHost', '*.cs'),
        @('docs\internal\frontend', '*.cs'), @('docs\internal\frontend', '*.xaml'), @('tools\release', '*.iss'))) {
        $folder = Join-Path $RepoRoot $entry[0]
        if (-not (Test-Path -LiteralPath (Get-ReleaseToolPath $folder))) { continue }
        foreach ($file in (Get-ChildItem -LiteralPath (Get-ReleaseToolPath $folder) -Filter $entry[1] -File -Recurse | Where-Object { $_.FullName -notmatch '[\\/](obj|bin)[\\/]' })) { $sources.Add($file.FullName) }
    }
    foreach ($file in (Get-ChildItem -LiteralPath (Get-ReleaseToolPath (Join-Path $Stage 'backend\scripts')) -File -Recurse)) { if ($file.Extension -in '.ps1', '.cmd') { $sources.Add($file.FullName) } }
    foreach ($file in (Get-ChildItem -LiteralPath (Get-ReleaseToolPath $Stage) -Filter '*.json' -File -Recurse)) { $sources.Add($file.FullName) }
    $calls = @{}
    foreach ($path in $sources) {
        foreach ($match in $literal.Matches([IO.File]::ReadAllText($path))) {
            $key = $match.Groups[1].Value.ToLowerInvariant()
            if ($known.ContainsKey($key) -and -not (Test-ForbiddenReleaseScript $known[$key]) -and -not $calls.ContainsKey($known[$key])) { $calls[$known[$key]] = $path }
        }
    }
    return $calls
}

function Assert-ReleaseScripts([string]$RepoRoot, [string]$Stage, [switch]$TestHooks) {
    if(-not $TestHooks -and (Test-Path -LiteralPath (Get-ReleaseToolPath (Join-Path $Stage 'backend\test-hooks.enabled')))){throw 'A production release stage contains backend\test-hooks.enabled.'}
    $scripts = Join-Path $Stage 'backend\scripts'
    $staged = @(Get-ChildItem -LiteralPath (Get-ReleaseToolPath $scripts) -File -Recurse | ForEach-Object { $_.FullName.Substring($scripts.Length).TrimStart('\', '/') })
    foreach ($name in $staged) { if (Test-ForbiddenReleaseScript $name) { throw "The release stage contains $name, a scenario, test or developer script." } }
    $listed = @(Get-ReleaseScriptNames $RepoRoot)
    foreach ($name in $staged) { if ($listed -notcontains $name) { throw "The release stage contains $name, which shipped-scripts.txt does not list." } }
    foreach ($name in $listed) { if ($staged -notcontains $name) { throw "The release stage is missing $name, which shipped-scripts.txt lists." } }
    if (-not (Test-ReleaseMarked (Get-ReleaseToolPath (Join-Path $scripts 'BrandCompatibility.Common.ps1')))) { throw 'The release stage scripts are not marked as a release build.' }
    if (Test-Path -LiteralPath (Get-ReleaseToolPath (Join-Path $Stage 'backend\native\Optimizer.Core\Optimizer.Core.csproj'))) { throw 'The release stage contains the source checkout marker Optimizer.Core.csproj.' }
    $calls = Get-ReleaseScriptCalls $RepoRoot $Stage
    foreach ($name in ($calls.Keys | Sort-Object)) { if ($staged -notcontains $name) { throw "The product calls $name (see $($calls[$name])), but the release stage does not contain it." } }
}

function Assert-ReleaseAssembliesWithoutTestHooks([string[]]$Assemblies, [switch]$AllowAppHooks) {
    $marks = @('-AllowFixtureExecution', 'roo-industries-fixture.marker', 'TestStorage', 'GovernorRunRecord', 'governor-runs', 'UseCustomSettingsFixture')
    if (-not $AllowAppHooks) { $marks += '-AllowDisposableFixtureApply', '-FixtureMarkerKey', 'ROO_INDUSTRIES_TEST_' }
    $marks += 'FixtureRestoreStore'
    if (-not $AllowAppHooks) { $marks += 'FixturePoints', 'TweakFixturePath' }
    $hooked = @(foreach ($path in $Assemblies) {
        $bytes = [IO.File]::ReadAllBytes((Get-ReleaseToolPath $path))
        $text = [Text.Encoding]::Unicode.GetString($bytes) + [Text.Encoding]::Unicode.GetString($bytes, 1, $bytes.Length - 1) + [Text.Encoding]::UTF8.GetString($bytes)
        $found = @($marks | Where-Object { $text.Contains($_) })
        if ($found.Count) { (Split-Path (Split-Path $path -Parent) -Leaf) + '\' + (Split-Path $path -Leaf) + ' (' + ($found -join ', ') + ')' }
    })
    if ($hooked.Count) { throw ('Release assemblies were built with test hooks: ' + ($hooked -join '; ') + '.') }
}

function Compare-ReleaseVersion([string]$Left, [string]$Right) {
    $pattern = '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
    if ($Left -notmatch $pattern) { throw "'$Left' is not a release version." }
    $a = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]); $suffixA = $Matches[4]
    if ($Right -notmatch $pattern) { throw "'$Right' is not a release version." }
    $b = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]); $suffixB = $Matches[4]
    foreach ($suffix in @($suffixA, $suffixB)) {
        if ($suffix -and @($suffix.Substring(1).Split('.') | Where-Object { $_ -match '^0[0-9]+$' }).Count -gt 0) { throw "'$suffix' is not a release version suffix." }
    }
    for ($index = 0; $index -lt 3; $index++) { if ($a[$index] -ne $b[$index]) { return $a[$index].CompareTo($b[$index]) } }
    if ($suffixA -ceq $suffixB) { return 0 }
    if (-not $suffixA) { return 1 }
    if (-not $suffixB) { return -1 }
    $partsA = $suffixA.Substring(1).Split('.'); $partsB = $suffixB.Substring(1).Split('.')
    for ($index = 0; $index -lt [Math]::Min($partsA.Count, $partsB.Count); $index++) {
        $leftPart = $partsA[$index]; $rightPart = $partsB[$index]
        if ($leftPart -ceq $rightPart) { continue }
        $numericA = $leftPart -match '^[0-9]+$'; $numericB = $rightPart -match '^[0-9]+$'
        if ($numericA -and -not $numericB) { return -1 }
        if ($numericB -and -not $numericA) { return 1 }
        if ($numericA -and $leftPart.Length -ne $rightPart.Length) { return $leftPart.Length.CompareTo($rightPart.Length) }
        return [Math]::Sign([string]::CompareOrdinal($leftPart, $rightPart))
    }
    return $partsA.Count.CompareTo($partsB.Count)
}

function Assert-ReleaseVersion([string]$RepoRoot, [string]$Version) {
    $path = Join-Path $RepoRoot 'tools\release\released-versions.txt'
    foreach ($released in @(Get-Content -LiteralPath (Get-ReleaseToolPath $path) | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })) {
        if ((Compare-ReleaseVersion $Version $released) -le 0) { throw "Version $Version is not newer than the released version $released. Raise Version in the app project." }
    }
    if ((Compare-ReleaseVersion ($Version -replace '-.*$', '') '0.12.0') -le 0) { throw "Raise Version above 0.12.0: releases up to 0.12.0 shipped without file lists." }
}
