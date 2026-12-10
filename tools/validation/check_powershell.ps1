$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'LanguageGuard.Common.ps1')
$settings = @{
    IncludeRules = @('PSUseCompatibleSyntax')
    Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') } }
}

function Get-PowerShellFailures([string]$Path, [string]$Relative, [switch]$Analyze) {
    $latin1 = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Path))
    if (-not $latin1.StartsWith([string][char]0xEF + [char]0xBB + [char]0xBF) -and $latin1 -match '[^\x00-\x7F]') {
        '{0}:1: PS51Encoding: Non-ASCII content needs a UTF-8 byte order mark for Windows PowerShell 5.1.' -f $Relative
    }
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    foreach ($parseError in $parseErrors) {
        '{0}:{1}: {2}' -f $Relative, $parseError.Extent.StartLineNumber, $parseError.Message
    }
    if ($Analyze) {
        foreach ($finding in @(Invoke-ScriptAnalyzer -Path $Path -Settings $settings -IncludeSuppressed)) {
            '{0}:{1}: {2}: {3}' -f $Relative, $finding.Line, $finding.RuleName, $finding.Message
        }
        foreach ($index in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.IndexExpressionAst] -and $node.NullConditional }, $true)) {
            '{0}:{1}: PS51Syntax: Null-conditional indexing requires PowerShell 7.' -f $Relative, $index.Extent.StartLineNumber
        }
        $parameters = @(if ($ast.ParamBlock) { $ast.ParamBlock.Parameters })
        $advanced = @($ast.ParamBlock.Attributes) + @($parameters | ForEach-Object { $_.Attributes }) | Where-Object { $_ -is [System.Management.Automation.Language.AttributeBaseAst] -and $_.TypeName.GetReflectionAttributeType() -in @([System.Management.Automation.CmdletBindingAttribute], [System.Management.Automation.ParameterAttribute]) }
        foreach ($parameter in @(if ($advanced) { $parameters | Where-Object { $_.DefaultValue } })) {
            $value = $parameter.DefaultValue
            while ($value -is [System.Management.Automation.Language.ParenExpressionAst] -and $value.Pipeline -is [System.Management.Automation.Language.PipelineAst] -and $value.Pipeline.PipelineElements.Count -eq 1 -and $value.Pipeline.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) { $value = $value.Pipeline.PipelineElements[0].Expression }
            if ($value -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { continue }
            $location = $parameter.DefaultValue.Find({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsVariable -and ($node.VariablePath.UserPath -replace '^\w+:') -in @('PSScriptRoot', 'PSCommandPath', 'MyInvocation') }, $true)
            if ($location) {
                '{0}:{1}: PS51ScriptRoot: Windows PowerShell 5.1 leaves ${2} empty in an advanced script''s parameter default when run with -File; set the default in the script body.' -f $Relative, $parameter.Extent.StartLineNumber, $location.VariablePath.UserPath
            }
        }
    }
}

function Test-PowerShellControls {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('powershell-check-' + [Guid]::NewGuid().ToString('N'))
    $cases = @(
        @{ File = 'parse-error.ps1'; Source = 'function {'; Analyze = $false; Expected = 'parse-error.ps1:1: *' },
        @{ File = 'syntax-error.ps1'; Source = '$a = $null ?? ''x'''; Analyze = $true; Expected = 'syntax-error.ps1:1: PSUseCompatibleSyntax: *' },
        @{ File = 'index-error.ps1'; Source = '$a = ${value}?[0]'; Analyze = $true; Expected = 'index-error.ps1:1: PS51Syntax: *' },
        @{ File = 'encoding-error.ps1'; Source = "Write-Output 'caf$([char]0xE9)'"; Analyze = $false; Expected = 'encoding-error.ps1:1: PS51Encoding: *' },
        @{ File = 'script-root-default.ps1'; Source = "param(`n[string]`$Tool = (Join-Path `$PSScriptRoot 'tool.ps1'),`n[Parameter(Mandatory = `$true)][string]`$Out)"; Analyze = $true; Expected = 'script-root-default.ps1:2: PS51ScriptRoot: * $PSScriptRoot *' },
        @{ File = 'script-root-string-default.ps1'; Source = "[CmdletBinding()]param([string]`$Out = `"`${PSScriptRoot}\out`")"; Analyze = $true; Expected = 'script-root-string-default.ps1:1: PS51ScriptRoot: * $PSScriptRoot *' },
        @{ File = 'command-path-default.ps1'; Source = "param([System.Management.Automation.Parameter()][string]`$Self = `$PSCommandPath)"; Analyze = $true; Expected = 'command-path-default.ps1:1: PS51ScriptRoot: * $PSCommandPath *' },
        @{ File = 'bare-parameter-default.ps1'; Source = "param([Parameter][string]`$Out, [string]`$Tool = (Join-Path `$PSScriptRoot 'tool.ps1'))"; Analyze = $true; Expected = 'bare-parameter-default.ps1:1: PS51ScriptRoot: * $PSScriptRoot *' },
        @{ File = 'scoped-default.ps1'; Source = "[CmdletBinding()]param([string]`$Tool = (Join-Path `$script:PSScriptRoot 'tool.ps1'))"; Analyze = $true; Expected = 'scoped-default.ps1:1: PS51ScriptRoot: * $script:PSScriptRoot *' },
        @{ File = 'invocation-default.ps1'; Source = "[CmdletBinding(SupportsShouldProcess)]param([string]`$Self = `$MyInvocation.MyCommand.Path)"; Analyze = $true; Expected = 'invocation-default.ps1:1: PS51ScriptRoot: * $MyInvocation *' },
        @{ File = 'invoked-block-default.ps1'; Source = "[CmdletBinding()]param([string]`$Root = (& { `$PSScriptRoot }))"; Analyze = $true; Expected = 'invoked-block-default.ps1:1: PS51ScriptRoot: * $PSScriptRoot *' },
        @{ File = 'deferred-block-default.ps1'; Source = "[CmdletBinding()]param([scriptblock]`$Root = { `$PSScriptRoot }, [scriptblock]`$Self = ({ `$PSCommandPath }))"; Analyze = $true; Expected = $null },
        @{ File = 'assignment-default.ps1'; Source = "[CmdletBinding()]param([string]`$A = (`$script:Log = 'x'), [string]`$B = ((`$c = 1)))"; Analyze = $true; Expected = $null },
        @{ File = 'script-root-plain.ps1'; Source = "param([ValidateNotNullOrEmpty()][string]`$Tool = (Join-Path `$PSScriptRoot 'tool.ps1'))"; Analyze = $true; Expected = $null },
        @{ File = 'script-root-body.ps1'; Source = "param([string]`$Tool, [Parameter(Mandatory = `$true)][string]`$Out)`nif (-not `$Tool) { `$Tool = Join-Path `$PSScriptRoot 'tool.ps1' }`nfunction Use-Tool { [CmdletBinding()] param([string]`$Path = (Join-Path `$PSScriptRoot 'tool.ps1')) `$Path }"; Analyze = $true; Expected = $null },
        @{ File = 'suppressed-error.ps1'; Source = "[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleSyntax','')]`nparam()`n`$a = `$null ?? 'x'"; Analyze = $true; Expected = 'suppressed-error.ps1:3: PSUseCompatibleSyntax: *' }
    )
    [void][IO.Directory]::CreateDirectory($temporary)
    try {
        foreach ($case in $cases) {
            $path = Join-Path $temporary $case.File
            [IO.File]::WriteAllText($path, $case.Source, [Text.UTF8Encoding]::new($false))
            $observed = @(Get-PowerShellFailures -Path $path -Relative $case.File -Analyze:$case.Analyze)
            if ($null -eq $case.Expected) {
                if ($observed.Count) { "Negative control failed: $($case.File) produced $($observed -join '; ')" }
            } elseif (-not @($observed | Where-Object { $_ -like $case.Expected }).Count) {
                "Negative control failed: $($case.File) did not produce $($case.Expected)"
            }
        }
    } finally {
        [IO.Directory]::Delete($temporary, $true)
    }
}

function Test-LanguageGuardControls {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('language-guard-check-' + [Guid]::NewGuid().ToString('N'))
    $guard = "`$ErrorActionPreference = 'Stop'`n. (Join-Path `$PSScriptRoot 'FullLanguage.Common.ps1')"
    $cases = @(
        @{ File = 'backend/scripts/Guarded.ps1'; Source = "param([string]`$OutputPath = '', [string]`$Path = `$env:TEMP, [string]`$Root = `$PSScriptRoot, [int[]]`$Ids = @(1, -2), [switch]`$Force)`n$guard"; Expected = $null },
        @{ File = 'LeanClientOptimizer.ps1'; Source = "param([string]`$Action = 'ListModules')`n`$ErrorActionPreference = 'Stop'`n. (Join-Path `$PSScriptRoot 'backend\scripts\FullLanguage.Common.ps1')"; Expected = $null },
        @{ File = 'LeanClientOptimizer.ps1'; Source = "`$ErrorActionPreference = 'Stop'"; Expected = 'LeanClientOptimizer.ps1:1: LanguageGuard: *' },
        @{ File = 'backend/scripts/Test-Anything.ps1'; Source = "`$ErrorActionPreference = 'Stop'"; Expected = $null },
        @{ File = 'backend/scripts/Bare.ps1'; Source = "`$ErrorActionPreference = 'Stop'"; Expected = 'backend/scripts/Bare.ps1:1: LanguageGuard: *' },
        @{ File = 'backend/scripts/GuardFirst.ps1'; Source = "param([string]`$OutputPath)`n. (Join-Path `$PSScriptRoot 'FullLanguage.Common.ps1')`n`$ErrorActionPreference = 'Stop'"; Expected = 'backend/scripts/GuardFirst.ps1:2: LanguageGuard: *' },
        @{ File = 'backend/scripts/Late.ps1'; Source = "param([string]`$OutputPath)`n`$ErrorActionPreference = 'Stop'`n[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false)`n. (Join-Path `$PSScriptRoot 'FullLanguage.Common.ps1')"; Expected = 'backend/scripts/Late.ps1:2: LanguageGuard: *' },
        @{ File = 'backend/scripts/Dynamic.ps1'; Source = "[CmdletBinding()]param()`ndynamicparam { [void][IO.Directory]::CreateDirectory('x') }`nend {`n$guard`n}"; Expected = 'backend/scripts/Dynamic.ps1:2: LanguageGuard: dynamicparam *' },
        @{ File = 'backend/scripts/Module.ps1'; Source = "using module .\Loaded.psm1`n$guard"; Expected = 'backend/scripts/Module.ps1:1: LanguageGuard: using module *' },
        @{ File = 'backend/scripts/Requires.ps1'; Source = "#requires -Modules Loaded`n$guard"; Expected = 'backend/scripts/Requires.ps1:1: LanguageGuard: #requires *' },
        @{ File = 'backend/scripts/Admin.ps1'; Source = "#requires -RunAsAdministrator`n$guard"; Expected = 'backend/scripts/Admin.ps1:1: LanguageGuard: #requires *' },
        @{ File = 'backend/scripts/SnapIn.ps1'; Source = "#requires -PSSnapin Loaded`n$guard"; Expected = 'backend/scripts/SnapIn.ps1:1: LanguageGuard: #requires *' },
        @{ File = 'backend/scripts/Shell.ps1'; Source = "#requires -ShellId Loaded`n$guard"; Expected = 'backend/scripts/Shell.ps1:1: LanguageGuard: #requires *' },
        @{ File = 'backend/scripts/Edition.ps1'; Source = "#requires -PSEdition Desktop`n$guard"; Expected = 'backend/scripts/Edition.ps1:1: LanguageGuard: #requires *' },
        @{ File = 'backend/scripts/Version.ps1'; Source = "#requires -Version 5.1`n$guard"; Expected = $null },
        @{ File = 'backend/scripts/Begin.ps1'; Source = "begin {`n$guard`n}`nprocess { `$_ }`nend { 'done' }"; Expected = $null },
        @{ File = 'backend/scripts/Process.ps1'; Source = "process {`n$guard`n}"; Expected = 'backend/scripts/Process.ps1:1: LanguageGuard: the guard sits in a process block*' },
        @{ File = 'backend/scripts/ProcessEnd.ps1'; Source = "process {`n$guard`n}`nend { 'done' }"; Expected = 'backend/scripts/ProcessEnd.ps1:1: LanguageGuard: the guard sits in a process block*' },
        @{ File = 'backend/scripts/EmptyBegin.ps1'; Source = "begin { }`nprocess {`n$guard`n}"; Expected = 'backend/scripts/EmptyBegin.ps1:1: LanguageGuard: an entry script *' },
        @{ File = 'backend/scripts/Class.ps1'; Source = "$guard`nclass Early { static [int] `$Value = 1 }"; Expected = 'backend/scripts/Class.ps1:3: LanguageGuard: a class *' },
        @{ File = 'backend/scripts/Trap.ps1'; Source = "$guard`ntrap { continue }"; Expected = 'backend/scripts/Trap.ps1:3: LanguageGuard: a script-level trap *' },
        @{ File = 'backend/scripts/Default.ps1'; Source = "param([string]`$Path = (Join-Path `$env:TEMP 'x'))`n$guard"; Expected = 'backend/scripts/Default.ps1:1: LanguageGuard: a parameter default *' },
        @{ File = 'backend/scripts/Increment.ps1'; Source = "param([int]`$Count = (++`$env:PVU_PROBE))`n$guard"; Expected = 'backend/scripts/Increment.ps1:1: LanguageGuard: a parameter default *' },
        @{ File = 'backend/scripts/Member.ps1'; Source = "param([string]`$Path = [IO.Path]::GetTempPath())`n$guard"; Expected = 'backend/scripts/Member.ps1:1: LanguageGuard: a parameter default *' },
        @{ File = 'backend/scripts/Validate.ps1'; Source = "param([ValidateScript({ `$true })][string]`$Path)`n$guard"; Expected = 'backend/scripts/Validate.ps1:1: LanguageGuard: an attribute *' },
        @{ File = 'backend/scripts/Shared.Common.ps1'; Source = 'function Get-Shared {}'; Expected = 'backend/scripts/Shared.Common.ps1:1: LanguageGuard: an entry script *' },
        @{ File = 'backend/scripts/Loads.Common.ps1'; Exempt = 'Loads.Common.ps1'; Source = ". (Join-Path `$PSScriptRoot 'FullLanguage.Common.ps1')"; Expected = 'backend/scripts/Loads.Common.ps1:1: LanguageGuard: an exempt file *' },
        @{ File = 'backend/scripts/Route.ps1'; Exempt = 'Route.ps1'; Source = "param([string]`$Action)`n`$full = `$true"; Expected = $null },
        @{ File = 'backend/scripts/Route.ps1'; Exempt = 'Route.ps1', 'Gone.Common.ps1'; Source = "`$full = `$true"; Expected = 'tools/validation/language-guard-exempt.txt: LanguageGuard: Gone.Common.ps1 *' }
    )
    try {
        foreach ($case in $cases) {
            [void][IO.Directory]::CreateDirectory((Join-Path $temporary 'backend/scripts'))
            [void][IO.Directory]::CreateDirectory((Join-Path $temporary 'tools/validation'))
            [IO.File]::WriteAllText((Join-Path $temporary $script:LanguageGuardExempt), ((@($case.Exempt) | Where-Object { $_ }) -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
            [IO.File]::WriteAllText((Join-Path $temporary $case.File), $case.Source, [Text.UTF8Encoding]::new($false))
            $observed = @(Get-LanguageGuardFailures -Root $temporary)
            if ($null -eq $case.Expected) {
                if ($observed.Count) { "Negative control failed: $($case.File) produced $($observed -join '; ')" }
            } elseif (-not @($observed | Where-Object { $_ -like $case.Expected }).Count) {
                "Negative control failed: $($case.File) did not produce $($case.Expected); got $($observed -join '; ')"
            }
            [IO.Directory]::Delete($temporary, $true)
        }
    } finally {
        if ([IO.Directory]::Exists($temporary)) { [IO.Directory]::Delete($temporary, $true) }
    }
}

function Get-GovernorGateFixtureFailures([string]$Root, [string[]]$Files) {
    $real = 'backend/scripts/GovernorOwnership.Common.ps1'
    $fixture = 'tools/validation/Background/RestoreSimulation.Common.ps1'
    $trees = @{}
    foreach ($relative in $Files) {
        $tokens = $null
        $parseErrors = $null
        $trees[$relative] = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $relative), [ref]$tokens, [ref]$parseErrors)
    }
    $enter = $trees[$real].Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Enter-RooIndustriesGovernorGate' }, $true)
    $release = $trees[$real].Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Exit-RooIndustriesGovernorGate' }, $true)
    if ($null -eq $enter -or $null -eq $release) { return "${real}:1: GovernorGateFixture: the real Enter-RooIndustriesGovernorGate or Exit-RooIndustriesGovernorGate is missing." }
    $returned = @($enter.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.ReturnStatementAst] -and $node.Pipeline.Extent.Text -match '^\$\w+$' -and $node.Pipeline.Extent.Text -ne '$null' }, $true) | ForEach-Object { $_.Pipeline.Extent.Text.Substring(1) })
    $constructed = @($enter.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $returned -contains $node.Left.VariablePath.UserPath }, $true) |
        ForEach-Object { $_.Right.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and $node.Member.Extent.Text -eq 'new' -and $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] }, $true) } |
        ForEach-Object { $_.Expression.TypeName.FullName -as [type] } | Select-Object -Unique)
    if ($constructed.Count -ne 1) { return "${real}:$($enter.Extent.StartLineNumber): GovernorGateFixture: could not find the one type the real governor gate returns." }
    $gateType = $constructed[0]
    $called = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($relative in @($Files | Where-Object { $_ -like 'backend/scripts/*' })) {
        $gates = @($trees[$relative].FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $null -ne $node.Right.Find({ param($inner) $inner -is [System.Management.Automation.Language.CommandAst] -and $inner.GetCommandName() -eq 'Enter-RooIndustriesGovernorGate' }, $true) }, $true) | ForEach-Object { $_.Left.VariablePath.UserPath })
        if ($relative -eq $real) { $gates += @($release.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) }
        foreach ($member in $trees[$relative].FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Expression -is [System.Management.Automation.Language.VariableExpressionAst] -and $gates -contains $node.Expression.VariablePath.UserPath }, $true)) {
            [void]$called.Add($member.Member.Extent.Text)
        }
    }
    foreach ($relative in $Files) {
        if ($relative -eq $real) { continue }
        foreach ($fake in $trees[$relative].FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Enter-RooIndustriesGovernorGate' }, $true)) {
            $builds = $fake.Body.Find({ param($node) ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'New-FixtureGovernorGate') -or ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and $node.Member.Extent.Text -eq 'new' -and $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and ($node.Expression.TypeName.FullName -as [type]) -eq $gateType) }, $true)
            if ($null -eq $builds) { '{0}:{1}: GovernorGateFixture: a fake Enter-RooIndustriesGovernorGate must return a {2} like the real gate; build it with New-FixtureGovernorGate.' -f $relative, $fake.Extent.StartLineNumber, $gateType.FullName }
        }
    }
    $builder = if ($trees.ContainsKey($fixture)) { $trees[$fixture].Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-FixtureGovernorGate' }, $true) } else { $null }
    if ($null -eq $builder) { return "${fixture}:1: GovernorGateFixture: New-FixtureGovernorGate is missing." }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript($builder.Extent.Text + "`n" + $release.Extent.Text + "`n" + @'
$script:Released = 0
$script:Disposed = 0
$script:Held = $true
$gate = New-FixtureGovernorGate
$counted = @($gate.PSObject.Methods | Where-Object { $_.MemberType -eq 'ScriptMethod' } | ForEach-Object { $_.Name })
$failure = $null
try { Exit-RooIndustriesGovernorGate $gate } catch { $failure = $_.Exception.Message }
[pscustomobject]@{ type = $gate.GetType(); counted = $counted; failure = $failure; balanced = $script:Released -eq 1 -and $script:Disposed -eq 1 -and -not $script:Held }
'@)
        $observed = @($shell.Invoke())
    } finally {
        $shell.Dispose()
    }
    if ($observed.Count -ne 1) { return "${fixture}:$($builder.Extent.StartLineNumber): GovernorGateFixture: New-FixtureGovernorGate did not run." }
    $observed = $observed[0]
    if ($observed.type -ne $gateType) { '{0}:{1}: GovernorGateFixture: New-FixtureGovernorGate returns {2}, but the real gate is {3}.' -f $fixture, $builder.Extent.StartLineNumber, $observed.type, $gateType.FullName }
    foreach ($name in $called) {
        if ($observed.counted -notcontains $name) { '{0}:{1}: GovernorGateFixture: the backend calls {2} on the governor gate, but the fake gate does not count it.' -f $fixture, $builder.Extent.StartLineNumber, $name }
    }
    if ($observed.failure -or -not $observed.balanced) { '{0}:{1}: GovernorGateFixture: the real Exit-RooIndustriesGovernorGate did not release and dispose the fake gate exactly once. {2}' -f $fixture, $builder.Extent.StartLineNumber, $observed.failure }
}

function Get-OldReleaseEndFailures([string]$Root, [string[]]$Files) {
    $common = 'tools/validation/Update/Harness.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    foreach ($relative in @($Files | Where-Object { $_ -like 'tools/validation/Update/*' -and $_ -ne $common })) {
        $scenario = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $relative), [ref]$tokens, [ref]$parseErrors)
        if ($null -eq $scenario.Find({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Compare-HarnessDefender' }, $true)) { continue }
        $writes = @($scenario.FindAll({ param($node) ($node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.MemberExpressionAst] -and @('app', 'fresh', 'until', 'pressed') -contains $node.Left.Member.Extent.Text) -or ($node -is [System.Management.Automation.Language.HashtableAst] -and @($node.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text }) -contains 'version' -and @($node.KeyValuePairs | Where-Object { @('app', 'fresh', 'until', 'pressed') -contains $_.Item1.Extent.Text }).Count) }, $true))
        foreach ($write in $writes) { '{0}:{1}: OldReleaseEnd: only Set-HarnessOldReleaseEnd records what ends an old release.' -f $relative, $write.Extent.StartLineNumber }
        $clauses = @($scenario.FindAll({ param($node) $node -is [System.Management.Automation.Language.SwitchStatementAst] }, $true) | ForEach-Object { @($_.Clauses | ForEach-Object { $_.Item2 }) + @($_.Default | Where-Object { $_ }) })
        $assigned = { param($node, [string]$left) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq $left }
        $starts = @($scenario.FindAll({ param($node) ((& $assigned $node '$script:installPressed') -and $node.Right.Extent.Text -ne '$null') -or ((& $assigned $node '$script:launchAfter') -and $node.Right.Extent.Text -eq '$script:installPressed') -or ($node -is [System.Management.Automation.Language.CommandAst] -and @('Start-OwnedProcess', 'Wizard') -contains $node.GetCommandName() -and ($node.GetCommandName() -eq 'Wizard' -or $node.Extent.Text -match '-Purpose\s+setup\b')) }, $true))
        foreach ($start in $starts) {
            $scope = @($clauses | Where-Object { $_.Extent.StartOffset -le $start.Extent.StartOffset -and $start.Extent.EndOffset -le $_.Extent.EndOffset } | Sort-Object { $_.Extent.EndOffset - $_.Extent.StartOffset } | Select-Object -First 1)
            $scope = if ($scope.Count) { $scope[0] } else { $scenario }
            if ($start -is [System.Management.Automation.Language.CommandAst] -and $start.GetCommandName() -eq 'Wizard') {
                $opened = $scope.Find({ param($node) (& $assigned $node '$script:defenderOld') -and $node.Right.Extent.Text.StartsWith('@{') -and $node.Extent.StartOffset -lt $start.Extent.StartOffset }, $true)
                $owned = $scope.Find({ param($node) (& $assigned $node '$script:defenderOld.images') -and $node.Extent.StartOffset -gt $start.Extent.StartOffset }, $true)
                if (-not $opened -or $owned) { continue }
            }
            $pressed = $scope.Find({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Set-HarnessOldReleaseEnd' -and $node.Extent.Text -match '\s-Press\b' -and $node.Extent.StartOffset -lt $start.Extent.StartOffset -and $node.Parent.Parent -is [System.Management.Automation.Language.StatementBlockAst] -and $node.Parent.Parent.Extent.StartOffset -le $start.Extent.StartOffset -and $start.Extent.EndOffset -le $node.Parent.Parent.Extent.EndOffset }, $true)
            if (-not $pressed) { '{0}:{1}: OldReleaseEnd: this scenario starts the new setup or relaunches the app without Set-HarnessOldReleaseEnd -Press before it.' -f $relative, $start.Extent.StartLineNumber }
        }
    }
    $names = @('Set-HarnessOldReleaseEnd', 'Compare-HarnessDefender', 'Get-HarnessDetectionRoot', 'Get-HarnessProcessRoot', 'Test-HarnessImageUnder')
    $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name }, $true))
    if ($functions.Count -ne $names.Count) { return "${common}:1: OldReleaseEnd: Harness.Common.ps1 must define $($names -join ', ')." }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript((($functions | ForEach-Object { $_.Extent.Text }) -join "`n") + "`n" + @'
function Start-Sleep {}
function Receive-ProcessTrace {}
function Get-HarnessLongPath([string]$Path) { $Path }
function Get-HarnessEntries { $script:Entries }
function Get-HarnessDefender { @{ readUtc = $script:T0.AddMinutes(10).ToString('o'); realTime = $true; behavior = $true; detections = @() } }
function Get-MpThreat { [pscustomobject]@{ ThreatID = 1; ThreatName = 'Behavior:Win32/PShellCobStager.A' } }
function Get-MpThreatDetection { $script:Detections }
function At([int]$Seconds) { $script:T0.AddSeconds($Seconds).ToFileTimeUtc() }
function Owned([int]$Id, [int]$Born, [string]$Image) { [pscustomobject]@{ nonce = 'n'; kind = 'process'; identity = [pscustomobject]@{ pid = $Id; creationTimeFileTimeUtc = (At $Born); imagePath = $Image } } }
function Traced([int]$Id, [int]$Born, [int]$Parent, [int]$ParentBorn, [string]$Image = 'C:\Windows\powershell.exe') { [pscustomobject]@{ nonce = 'n'; kind = 'trace'; identity = [pscustomobject]@{ processId = $Id; processName = $Image.Substring($Image.LastIndexOf('\') + 1); imagePath = $Image; creationTimeFileTimeUtc = (At $Born); timeCreatedFileTimeUtc = (At $Born); parentProcessId = $Parent; parentCreationTimeFileTimeUtc = (At $ParentBorn) } } }
function Detected([string]$Id, [int]$Seconds, [int]$Process, [int]$Born, [int]$Threat = 1) { [pscustomobject]@{ DetectionID = $Id; ThreatID = $Threat; InitialDetectionTime = $script:T0.AddSeconds($Seconds); Resources = @("process:_pid:$Process,ProcessStart:$(At $Born)"); ProcessName = 'powershell.exe'; ActionSuccess = $true } }
function Get-Date { $script:T0.AddSeconds($script:Clock) }
$script:T0 = [DateTime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
$script:Harness = @{ Nonce = 'n' }
$script:HarnessReleaseThreats = @{ '0.11.2-beta' = @('Behavior:Win32/PShellCobStager.A') }
$before = @{ readUtc = $script:T0.ToString('o'); realTime = $true; behavior = $true; detections = @() }
$installer = 'C:\Updates\next\setup.exe'
$script:Entries = @((Owned 200 5 'C:\Install\App.exe'), (Owned 300 61 'C:\Install\App.exe'), (Traced 201 10 200 5), (Traced 202 25 200 5), (Traced 400 30 200 5 $installer), (Traced 301 62 300 61), (Traced 203 35 200 5))
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'after-setup' 40 202 25), (Detected 'relaunched-app' 63 301 62), (Detected 'born-late' 29 203 35))
$update = @{ version = '0.11.2-beta'; images = @('C:\Install') }
Set-HarnessOldReleaseEnd $update @{ process = [pscustomobject]@{ HasExited = $true; ExitTime = $script:T0.AddSeconds(60) } } $installer
$updated = Compare-HarnessDefender $before $update
$script:Entries = @((Owned 200 5 'C:\Install\App.exe'), (Traced 201 10 200 5), (Traced 202 25 200 5))
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'after-press' 40 202 25))
$pressed = @{ version = '0.11.2-beta'; images = @('C:\Install') }
Set-HarnessOldReleaseEnd $pressed @{ process = [pscustomobject]@{ HasExited = $false } } $installer
$script:Clock = 30
Set-HarnessOldReleaseEnd $pressed -Press
$script:Clock = 45
Set-HarnessOldReleaseEnd $pressed -Press
$held = Compare-HarnessDefender $before $pressed
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'after-exit' 40 202 25))
$exit = @{ version = '0.11.2-beta'; images = @('C:\Install') }
Set-HarnessOldReleaseEnd $exit @{ process = [pscustomobject]@{ HasExited = $true; ExitTime = $script:T0.AddSeconds(30) } } $installer
$exited = Compare-HarnessDefender $before $exit
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'nameless' 12 201 10 2))
$listed = Compare-HarnessDefender $before $exit
$unlisted = $exit.Clone()
$unlisted.version = '0.0.0-unlisted'
$unlistedRun = Compare-HarnessDefender $before $unlisted
$script:Entries = @((Owned 210 5 'C:\Install\Host.exe'), (Owned 400 30 $installer), (Traced 212 19 210 5), (Traced 211 25 210 5))
$script:Detections = @((Detected 'before-setup' 20 212 19), (Detected 'after-setup' 40 211 25))
$manual = @{ version = '0.11.2-beta'; images = @('C:\Install') }
Set-HarnessOldReleaseEnd $manual -Installer $installer
$installed = Compare-HarnessDefender $before $manual
function Rehearse($Entries) {
    $script:Entries = @((Owned 200 5 'C:\Install\App.exe'), (Traced 201 10 200 5), (Traced 204 33 200 5)) + $Entries
    $rehearsal = @{ version = '0.11.2-beta'; images = @('C:\Install') }
    Set-HarnessOldReleaseEnd $rehearsal @{ process = [pscustomobject]@{ HasExited = $true; ExitTime = $script:T0.AddSeconds(47) } } $installer
    $script:Clock = 30
    Set-HarnessOldReleaseEnd $rehearsal -Press
    Compare-HarnessDefender $before $rehearsal
}
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'post-press-helper' 35 204 33), (Detected 'setup-child' 43 401 42))
$rehearsed = Rehearse @((Traced 400 40 200 5 $installer), (Traced 401 42 400 40))
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'post-press-helper' 35 204 33), (Detected 'missed-setup-child' 43 401 42))
$missed = Rehearse @((Traced 401 42 400 40), (Traced 402 44 400 40 $installer))
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'post-press-helper' 35 204 33))
$untraced = Rehearse @()
$renamed = Rehearse @((Traced 405 44 200 5 'C:\Other\setup.exe'))
$script:Detections = @((Detected 'old-helper' 11 201 10), (Detected 'post-press-helper' 35 204 33), (Detected 'after-name' 39 204 33))
$early = Rehearse @((Traced 405 38 200 5 'C:\Other\setup.exe'), (Traced 400 40 200 5 $installer))
foreach ($case in @(@{ name = 'update'; result = $updated }, @{ name = 'press'; result = $held }, @{ name = 'exit'; result = $exited }, @{ name = 'nameless-listed'; result = $listed }, @{ name = 'nameless-unlisted'; result = $unlistedRun }, @{ name = 'manual-install'; result = $installed }, @{ name = 'rehearsal'; result = $rehearsed }, @{ name = 'missed-setup'; result = $missed }, @{ name = 'no-setup-start'; result = $untraced }, @{ name = 'name-after-press'; result = $renamed }, @{ name = 'name-before-setup'; result = $early })) {
    [pscustomobject]@{ name = $case.name; old = @($case.result.detections | Where-Object { $_.old } | ForEach-Object { $_.id }) -join ','; failed = @($case.result.detections | Where-Object { -not $_.old } | ForEach-Object { $_.id }) -join ','; end = [string]$case.result.oldRelease.end }
}
'@)
        $observed = @($shell.Invoke())
        foreach ($problem in $shell.Streams.Error) { "${common}:1: OldReleaseEnd: the old-release check failed to run: $problem" }
    } finally {
        $shell.Dispose()
    }
    $expected = @{ 'update' = @('old-helper', 'after-setup,relaunched-app,born-late', 'setupStart'); 'press' = @('old-helper', 'after-press', 'pressed'); 'exit' = @('old-helper', 'after-exit', 'appExit'); 'nameless-listed' = @('old-helper', 'nameless', 'appExit'); 'nameless-unlisted' = @('', 'old-helper,nameless', 'appExit'); 'manual-install' = @('before-setup', 'after-setup', 'setupStart'); 'rehearsal' = @('old-helper,post-press-helper', 'setup-child', 'setupStart'); 'missed-setup' = @('old-helper,post-press-helper', 'missed-setup-child', 'setupStart'); 'no-setup-start' = @('old-helper', 'post-press-helper', 'pressed'); 'name-after-press' = @('old-helper', 'post-press-helper', 'pressed'); 'name-before-setup' = @('old-helper,post-press-helper', 'after-name', 'nameMatch') }
    foreach ($name in $expected.Keys) {
        $row = @($observed | Where-Object { $_.name -eq $name })
        if ($row.Count -ne 1 -or $row[0].old -ne $expected[$name][0] -or $row[0].failed -ne $expected[$name][1] -or $row[0].end -ne $expected[$name][2]) { '{0}:1: OldReleaseEnd: in the {1} case the old release must keep {2}, fail {3} and end at {4}, but it kept "{5}", failed "{6}" and ended at "{7}".' -f $common, $name, $expected[$name][0], $expected[$name][1], $expected[$name][2], $row.old, $row.failed, $row.end }
    }
}

function Get-DrainRecordFailures([string]$Root) {
    $tour = 'tools/validation/Tour/Invoke-AppTour.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $tour), [ref]$tokens, [ref]$parseErrors)
    $shared = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'tools/validation/Update/Harness.Common.ps1'), [ref]$tokens, [ref]$parseErrors)
    $finish = @($shared.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessFinish' }, $true))
    if ($finish.Count -ne 1) { return 'tools/validation/Update/Harness.Common.ps1:1: DrainRecord: Harness.Common.ps1 must define Invoke-HarnessFinish.' }
    $try = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $node.Finally -and $null -ne $node.Finally.Find({ param($inner) $inner -is [System.Management.Automation.Language.CommandAst] -and $inner.GetCommandName() -eq 'Receive-ProcessTrace' }, $true) }, $true)
    if ($null -eq $try) { return "${tour}:1: DrainRecord: the tour's cleanup no longer drains the process trace." }
    $early = $try.Body.Find({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-HarnessResult' -and @($node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -eq 'receipt.json' }).Count }, $true)
    if ($early) { '{0}:{1}: DrainRecord: the tour writes receipt.json before its cleanup drains the process trace.' -f $tour, $early.Extent.StartLineNumber }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript($finish[0].Extent.Text + "`n" + @'
function Receive-ProcessTrace { if ($script:Mode -like '*drain') { throw 'drain failed' } }
function Get-HarnessEntries { @() }
function Test-OwnedDescendant { $true }
function Write-HarnessResult($Directory, $Name, $Value) { if ($script:Mode -eq 'receipt' -and $Name -eq 'receipt.json') { throw 'receipt failed' }; $script:Written.Add($Name) }
function Complete-HarnessInvocation([string]$Status, [switch]$Cleanup) { $script:Completed = $Status; if ($script:Mode -ne 'complete') { $Status } elseif ($Status -eq 'pass') { throw 'The harness invocation completed as fail.' } else { 'fail' } }
foreach ($case in 'drain/pass', 'receipt/pass', 'clean/pass', 'drain/fail', 'recorder/pass', 'recorder-drain/pass', 'recorder/fail', 'complete/pass') {
$script:Mode, $status = $case -split '/'
$script:Written = [Collections.Generic.List[string]]::new()
$script:Completed = $null
$script:recorder = if ($script:Mode -like 'recorder*') { [pscustomobject]@{ Count = 0 } | Add-Member -PassThru ScriptMethod Dispose { throw 'dispose failed' } } else { $null }
$receipt = @{ status = 'pass' }
$thrown = $null
$failure = $null
'@ + "`ntry { try { if (`$status -ne 'pass') { throw 'tour failed' } } " + (@($try.CatchClauses | ForEach-Object { $_.Extent.Text }) -join ' ') + " finally { . " + $try.Finally.Extent.Text + " } } catch { `$thrown = `$_.Exception.Message }`n" + @'
[pscustomobject]@{ mode = $case; completed = $script:Completed; written = @($script:Written) -join ','; thrown = [string]$thrown }
}
'@)
        $observed = @($shell.Invoke())
        foreach ($problem in $shell.Streams.Error) { "${tour}:1: DrainRecord: the tour cleanup check failed to run: $problem" }
    } finally {
        $shell.Dispose()
    }
    $expected = [ordered]@{ 'drain/pass' = @('fail', 'failure.json', 'drain failed'); 'receipt/pass' = @('pass', 'failure.json', 'receipt failed'); 'clean/pass' = @('pass', 'receipt.json', ''); 'drain/fail' = @('fail', 'failure.json', 'tour failed Later errors: drain failed'); 'recorder/pass' = @('fail', 'failure.json', '*dispose failed*'); 'recorder-drain/pass' = @('fail', 'failure.json', '*dispose failed* Later errors: drain failed'); 'recorder/fail' = @('fail', 'failure.json', 'tour failed Later errors: *dispose failed*'); 'complete/pass' = @('pass', 'failure.json', 'The harness invocation completed as fail.') }
    foreach ($mode in $expected.Keys) {
        $row = @($observed | Where-Object { $_.mode -eq $mode })
        if ($row.Count -ne 1 -or $row[0].completed -ne $expected[$mode][0] -or $row[0].written -ne $expected[$mode][1] -or $row[0].thrown -notlike $expected[$mode][2]) { '{0}:{1}: DrainRecord: in the {2} case cleanup must record the invocation as {3}, write only {4} and throw "{5}"; it recorded {6}, wrote {7} and threw "{8}".' -f $tour, $try.Finally.Extent.StartLineNumber, $mode, $expected[$mode][0], $expected[$mode][1], $expected[$mode][2], $row.completed, $row.written, $row.thrown }
    }
}

function Get-RefusalDrainFailures([string]$Root) {
    $checks = 'tools/validation/Update/Invoke-HarnessChecks.ps1'
    $common = 'tools/validation/Update/Harness.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $checks), [ref]$tokens, [ref]$parseErrors)
    $shared = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and @('Passed', 'Rejected') -contains $node.Name }, $true)) + @($shared.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Register-HarnessWindow' }, $true))
    if ($functions.Count -ne 3) { return "${checks}:1: RefusalDrain: Passed, Rejected and Register-HarnessWindow must each be defined once." }
    $windowThrow = @($functions | Where-Object Name -EQ 'Register-HarnessWindow' | ForEach-Object { $_.Body.Find({ param($node) $node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true) })[0]
    $refusal = if ($windowThrow -and $windowThrow.Pipeline) { $windowThrow.Pipeline.Find({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true).Value }
    if (-not $refusal) { return "${common}:1: RefusalDrain: Register-HarnessWindow no longer throws a fixed refusal for a window it does not own." }
    $helpers = @('Receive-ProcessTrace', 'Test-TracedDescendant', 'Test-OwnedDescendant', 'Register-HarnessWindow', 'Compare-HarnessDefender')
    $sites = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Rejected' -and $node.CommandElements.Count -gt 2 -and $null -ne $node.CommandElements[2].Find({ param($inner) $inner -is [System.Management.Automation.Language.CommandAst] -and $helpers -contains $inner.GetCommandName() }, $true) }, $true))
    if (-not $sites.Count) { return "${checks}:1: RefusalDrain: no Rejected row checks a process chain or a window owner any more." }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript("param(`$Sites, `$Lines)`n" + (($functions | ForEach-Object { $_.Extent.Text }) -join "`n") + "`n" + @'
function Fault { if ($script:Mode -eq 'drain') { throw 'drain failed' }; if ($script:Mode -eq 'other') { throw 'unexpected failure' } }
function Receive-ProcessTrace { Fault }
function Test-TracedDescendant { Fault; $false }
function Test-OwnedDescendant([int]$ProcessId, [switch]$PassThru) { Fault; $false }
function Compare-HarnessDefender { Fault; @{ detections = @() } }
$rows = [Collections.Generic.List[object]]::new()
$older = @{ Identity = @{ pid = 1 }; process = @{ HasExited = $false } }
$windowOwner = $older
$window = @{ Current = @{ ProcessId = 1 } }
for ($index = 0; $index -lt $Sites.Count; $index++) {
    foreach ($mode in 'drain', 'other', 'refuse') {
        $script:Mode = $mode
        $rows.Clear()
        $thrown = $null
        try { . ([scriptblock]::Create($Sites[$index])) } catch { $thrown = $_.Exception.Message }
        [pscustomobject]@{ line = $Lines[$index]; mode = $script:Mode; rows = (@($rows | ForEach-Object { $_.status }) -join ','); observed = (@($rows | ForEach-Object { $_.observed }) -join ','); thrown = [string]$thrown }
    }
}
'@).AddArgument([string[]]@($sites | ForEach-Object { $_.Extent.Text })).AddArgument([int[]]@($sites | ForEach-Object { $_.Extent.StartLineNumber }))
        $observed = @($shell.Invoke())
        foreach ($problem in $shell.Streams.Error) { "${checks}:1: RefusalDrain: the refusal check failed to run: $problem" }
    } finally {
        $shell.Dispose()
    }
    foreach ($site in $sites) {
        $line = $site.Extent.StartLineNumber
        foreach ($fault in @(@('drain', 'drain failed', 'the drain fails'), @('other', 'unexpected failure', 'an unexpected error is thrown'))) {
            $row = @($observed | Where-Object { $_.line -eq $line -and $_.mode -eq $fault[0] })
            if ($row.Count -ne 1 -or $row[0].rows -or $row[0].thrown -ne $fault[1]) { '{0}:{1}: RefusalDrain: when {2} inside this Rejected row, the row must record nothing and rethrow "{3}"; it recorded "{4}" and threw "{5}".' -f $checks, $line, $fault[2], $fault[1], $row.rows, $row.thrown }
        }
        $refuse = @($observed | Where-Object { $_.line -eq $line -and $_.mode -eq 'refuse' })
        if ($refuse.Count -ne 1 -or $refuse[0].rows -ne 'pass' -or $refuse[0].thrown) { '{0}:{1}: RefusalDrain: the expected refusal must record one passing row and throw nothing; it recorded "{2}" and threw "{3}".' -f $checks, $line, $refuse.rows, $refuse.thrown }
        elseif ($null -ne $site.CommandElements[2].Find({ param($inner) $inner -is [System.Management.Automation.Language.CommandAst] -and $inner.GetCommandName() -eq 'Register-HarnessWindow' }, $true) -and $refuse[0].observed -cne $refusal) { '{0}:{1}: RefusalDrain: this window row must pass on the refusal Register-HarnessWindow throws, "{2}"; it passed on "{3}".' -f $checks, $line, $refusal, $refuse[0].observed }
    }
}

function Get-DrainBackstopFailures([string]$Root) {
    $common = 'tools/validation/Update/Harness.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    $names = @('Start-ProcessTrace', 'Receive-ProcessTrace', 'Stop-ProcessTrace', 'Complete-HarnessInvocation')
    if (-not ('RooIndustriesHarnessProcessTrace' -as [type])) { Add-Type -TypeDefinition 'public class RooIndustriesHarnessProcessTrace { public static int Fails; public string Error; public RooIndustriesHarnessProcessTrace(string nonce) { } public void Drain() { if (Fails-- > 0) throw new System.InvalidOperationException("drain failed"); } public object[] Pending() { return new object[0]; } public void Acknowledge(int count) { } public void Stop() { } public void Dispose() { } public static void StopSession(string nonce) { } }' }
    $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name }, $true))
    if ($functions.Count -ne $names.Count) { return "${common}:1: DrainBackstop: Harness.Common.ps1 must define $($names -join ', ')." }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript((($functions | ForEach-Object { $_.Extent.Text }) -join "`n") + "`n" + @'
function Get-HarnessEntries { @() }
function Invoke-HarnessLedger([scriptblock]$Action, [switch]$NoWrite) { & $Action $script:Ledger }
$script:Ledger = [pscustomobject]@{ invocations = @() }
$global:RooIndustriesHarnessTraces = @{}
foreach ($case in @(@('clean', 0, 'pass'), @('once', 1, 'pass'), @('twice', 2, 'pass'), @('fail', 1, 'fail'))) {
    $name, $fails, $status = $case
    $receiver = [pscustomobject]@{ Error = $null; Fails = $fails; Drains = 0 } | Add-Member -PassThru ScriptMethod Drain { $this.Drains++; if ($this.Drains -le $this.Fails) { throw ('drain failed ' + $this.Drains) } } | Add-Member -PassThru ScriptMethod Pending { , @() } | Add-Member -PassThru ScriptMethod Stop { } | Add-Member -PassThru ScriptMethod Dispose { }
    $script:Ledger.invocations = @($script:Ledger.invocations) + @([pscustomobject]@{ nonce = $name; status = 'running'; cleanupErrors = @(); trace = $null })
    $script:Harness = @{ Nonce = $name; FrameId = 'f'; Trace = @{ Receiver = $receiver; Stopped = $false } }
    $drained = @(foreach ($attempt in 1..([Math]::Max($fails, 1))) { try { Receive-ProcessTrace -Drain } catch { $_.Exception.Message } })
    $thrown = $null
    try { $null = Complete-HarnessInvocation $status } catch { $thrown = $_.Exception.Message }
    $invocation = @($script:Ledger.invocations | Where-Object nonce -CEQ $name)[0]
    [pscustomobject]@{ name = $name; status = $invocation.status; errors = @($invocation.cleanupErrors); drained = [string]@($drained)[0]; thrown = [string]$thrown }
}
$script:Harness = @{ Nonce = 'isolation-first'; FrameId = 'f'; ReadOnly = $false }
$started = [DateTime]::UtcNow.ToString('o')
$script:Ledger.invocations = @($script:Ledger.invocations) + @([pscustomobject]@{ nonce = 'isolation-first'; status = 'running'; startedAtUtc = $started; cleanupErrors = @() }, [pscustomobject]@{ nonce = 'isolation'; status = 'running'; startedAtUtc = $started; cleanupErrors = @() })
$first = Start-ProcessTrace
[RooIndustriesHarnessProcessTrace]::Fails = 1
try { Receive-ProcessTrace -Drain } catch { $null = $_ }
try { $null = Complete-HarnessInvocation 'pass' } catch { $null = $_ }
$cleared = -not $script:Harness.Trace -and -not $global:RooIndustriesHarnessTraces.ContainsKey('f:isolation-first')
$script:Harness.Nonce = 'isolation'
$second = Start-ProcessTrace
$stale = [object]::ReferenceEquals($second, $first) -or [object]::ReferenceEquals($second.Receiver, $first.Receiver) -or [bool]$second.DrainError -or @($global:RooIndustriesHarnessTraces.Keys) -cne 'f:isolation' -or @($global:RooIndustriesHarnessTraces.Keys).Count -ne 1
$thrown = $null
try { $null = Complete-HarnessInvocation 'pass' } catch { $thrown = $_.Exception.Message }
$invocation = @($script:Ledger.invocations | Where-Object nonce -CEQ 'isolation')[0]
$after = -not $script:Harness.Trace -and -not $global:RooIndustriesHarnessTraces.Count
[pscustomobject]@{ name = 'isolation'; status = $(if ($cleared -and -not $stale -and $after) { $invocation.status } else { "first cleared: $cleared; second stale: $stale; second cleared: $after" }); errors = @($invocation.cleanupErrors); drained = ''; thrown = [string]$thrown }
$script:Harness = @{ Nonce = 'earlier-fail'; FrameId = 'f' }
$script:Ledger.invocations = @($script:Ledger.invocations) + @([pscustomobject]@{ nonce = 'earlier-fail'; status = 'fail'; cleanupErrors = @(); trace = $null })
$thrown = $null
try { $null = Complete-HarnessInvocation 'pass' } catch { $thrown = $_.Exception.Message }
[pscustomobject]@{ name = 'earlier-fail'; status = @($script:Ledger.invocations | Where-Object nonce -CEQ 'earlier-fail')[0].status; errors = @(); drained = ''; thrown = [string]$thrown }
'@)
        $observed = @($shell.Invoke())
        foreach ($problem in $shell.Streams.Error) { "${common}:1: DrainBackstop: the backstop check failed to run: $problem" }
    } finally {
        $shell.Dispose()
    }
    foreach ($name in 'clean', 'isolation') {
        $row = @($observed | Where-Object { $_.name -eq $name })
        if ($row.Count -ne 1 -or $row[0].status -ne 'pass' -or $row[0].errors.Count -or $row[0].thrown) { '{0}:1: DrainBackstop: in the {1} case a drain that succeeds must leave the invocation passing with no cleanup errors; it recorded {2} with "{3}" and threw "{4}".' -f $common, $name, $row.status, ($row.errors -join '; '), $row.thrown }
    }
    $row = @($observed | Where-Object { $_.name -eq 'earlier-fail' })
    if ($row.Count -ne 1 -or $row[0].status -ne 'fail' -or $row[0].thrown -cne 'The harness invocation completed as fail.') { '{0}:1: DrainBackstop: when the invocation already failed, completing it as pass must keep fail and throw "The harness invocation completed as fail."; it recorded {1} and threw "{2}".' -f $common, $row.status, $row.thrown }
    foreach ($name in 'once', 'twice', 'fail') {
        $row = @($observed | Where-Object { $_.name -eq $name })
        $errors = @(if ($row.Count -eq 1) { $row[0].errors })
        if ($row.Count -ne 1 -or $row[0].status -ne 'fail' -or $row[0].drained -cnotlike 'Process-start trace drain failed: *drain failed 1*' -or [string]$errors[0] -cne $row[0].drained -or ($errors -join '; ') -like '*drain failed 2*' -or $row[0].thrown -cne "Harness cleanup failed: $($errors -join '; ')") { '{0}:1: DrainBackstop: in the {1} case, after a swallowed drain error, completing the invocation must record fail with the first drain error "{2}" first and throw it; it recorded {3} with "{4}" and threw "{5}".' -f $common, $name, $row.drained, $row.status, ($errors -join '; '), $row.thrown }
    }
}

function Get-FinishStepFailures([string]$Root) {
    $common = 'tools/validation/Update/Harness.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    $finish = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessFinish' }, $true))
    if ($finish.Count -ne 1) { return "${common}:1: FinishStep: Harness.Common.ps1 must define Invoke-HarnessFinish." }
    $shell = [powershell]::Create()
    try {
        $null = $shell.AddScript($finish[0].Extent.Text + "`n" + @'
function Invoke-HarnessLedger([scriptblock]$Action, [switch]$NoWrite) { if ($script:LedgerFails) { throw 'ledger failed' }; & $Action $script:Ledger }
function Fail([string]$Message) { try { throw $Message } catch { $_ } }
$steps = @(
    { param($f) $script:Ran.Add('cleanup=' + [string]$f); if ($case -in 'first', 'message', 'ledger') { throw 'cleanup failed' } },
    { param($f) $script:Ran.Add('receipt=' + [string]$f); if ($case -ne 'clean') { throw 'receipt failed' } },
    { param($f) $script:Ran.Add('record=' + [string]$f); if ($case -eq 'late') { throw 'record failed' } }
)
foreach ($case in 'first', 'message', 'ledger', 'late', 'clean') {
    $script:Ledger = [pscustomobject]@{ invocations = @([pscustomobject]@{ nonce = 'n'; status = 'pass'; cleanupErrors = @() }) }
    $script:LedgerFails = $case -eq 'ledger'
    $script:Harness = if ($case -ne 'message') { @{ Nonce = 'n'; ReadOnly = $false } } else { $null }
    $script:Ran = [Collections.Generic.List[string]]::new()
    $failure = if ($case -in 'first', 'message', 'ledger') { Fail 'first failed' } else { $null }
    $thrown = ''
    $same = $false
    try { Invoke-HarnessFinish $failure $steps } catch { $thrown = $_.Exception.Message; $same = $null -ne $failure -and [object]::ReferenceEquals($_.Exception, $failure.Exception) }
    $invocation = $script:Ledger.invocations[0]
    [pscustomobject]@{ name = $case; observed = '{0} | {1} | {2} | {3} | {4}' -f $thrown, (@($invocation.cleanupErrors) -join '; '), $invocation.status, ($script:Ran -join ', '), $same }
}
'@)
        $observed = @($shell.Invoke())
        foreach ($problem in $shell.Streams.Error) { "${common}:1: FinishStep: the finish step check failed to run: $problem" }
    } finally {
        $shell.Dispose()
    }
    $expected = [ordered]@{
        first = 'first failed | cleanup failed; receipt failed | fail | cleanup=first failed, receipt=first failed, record=first failed | True'
        message = 'first failed Later errors: cleanup failed; receipt failed |  | pass | cleanup=first failed, receipt=first failed, record=first failed | False'
        ledger = 'first failed Later errors: cleanup failed; receipt failed; ledger failed |  | pass | cleanup=first failed, receipt=first failed, record=first failed | False'
        late = 'receipt failed | record failed | fail | cleanup=, receipt=, record=receipt failed | False'
        clean = ' |  | pass | cleanup=, receipt=, record= | False'
    }
    foreach ($name in $expected.Keys) {
        $row = @($observed | Where-Object { $_.name -eq $name })
        if ($row.Count -ne 1 -or $row[0].observed -cne $expected[$name]) { '{0}:1: FinishStep: in the {1} case every step must run, the first error must be thrown and later errors appended; expected "{2}", observed "{3}".' -f $common, $name, $expected[$name], $row.observed }
    }
}

function Get-ProgramDataFailures([string]$Root) {
    $common = 'backend/scripts/BrandCompatibility.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    $function = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-RooIndustriesProgramData' }, $true)
    $hive = '[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)'
    $windows = "[Environment]::GetFolderPath('Windows')"
    if (-not $function -or ($function.Extent.Text.Split($hive).Count - 1) -ne 1 -or ($function.Extent.Text.Split($windows).Count - 1) -ne 1) { return "${common}:1: ProgramData: Get-RooIndustriesProgramData must read ProfileList through one OpenBaseKey call and the Windows folder once." }
    $cases = [ordered]@{ 'C:\ProgramData' = $true; 'z:/Data' = $true; '\\server\share' = $true; '\\?\C:\ProgramData' = $true; 'C:ProgramData' = $false; '\ProgramData' = $false; "$([char]0x212A):\ProgramData" = $false; "$([char]0x0130):\ProgramData" = $false; "$([char]0x0131):\ProgramData" = $false }
    foreach ($culture in 'en-US', 'tr-TR') {
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("param(`$Culture, `$Values)`n" + $function.Extent.Text.Replace($hive, 'Get-FakeMachine').Replace($windows, "'C:\Windows'") + "`n" + @'
[Threading.Thread]::CurrentThread.CurrentCulture = $Culture
function Get-FakeMachine {
    $key = [pscustomobject]@{} | Add-Member -PassThru ScriptMethod GetValue { $script:Value } | Add-Member -PassThru ScriptMethod Dispose { }
    [pscustomobject]@{ Key = $key } | Add-Member -PassThru ScriptMethod OpenSubKey { $this.Key } | Add-Member -PassThru ScriptMethod Dispose { }
}
foreach ($value in $Values) { $script:Value = $value; [pscustomobject]@{ value = $value; kept = (Get-RooIndustriesProgramData) -ceq $value } }
'@).AddArgument($culture).AddArgument([string[]]$cases.Keys)
            $observed = @($shell.Invoke())
            foreach ($problem in $shell.Streams.Error) { "${common}:1: ProgramData: the ProfileList check failed to run under ${culture}: $problem" }
        } finally {
            $shell.Dispose()
        }
        foreach ($value in $cases.Keys) {
            $row = @($observed | Where-Object { $_.value -ceq $value })
            if ($row.Count -ne 1 -or $row[0].kept -ne $cases[$value]) { '{0}:1: ProgramData: under {1}, ProfileList ProgramData "{2}" must be {3} like Path.IsPathFullyQualified on Windows, but it was {4}.' -f $common, $culture, $value, $(if ($cases[$value]) { 'used' } else { 'refused' }), $(if ($row.Count -eq 1 -and $row[0].kept) { 'used' } else { 'refused' }) }
        }
    }
}

function Get-UserFolderFailures([string]$Root) {
    $common = 'backend/scripts/BrandCompatibility.Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $common), [ref]$tokens, [ref]$parseErrors)
    $function = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-RooIndustriesUserFolder' }, $true)
    $fakes = [ordered]@{ '[IO.Directory]::Exists(' = '[FakeIO]::Exists('; '[IO.Path]::GetFullPath(' = '[FakeIO]::GetFullPath('; '[IO.DriveInfo]::new(' = '[FakeIO]::Drive('; '[IO.DirectoryInfo]::new(' = '[FakeIO]::Folder(' }
    if (-not $function -or @($fakes.Keys | Where-Object { -not $function.Extent.Text.Contains($_) }).Count) { return "${common}:1: UserFolder: Get-RooIndustriesUserFolder must check folders through $($fakes.Keys -join ', ')." }
    $text = $function.Extent.Text
    foreach ($name in $fakes.Keys) { $text = $text.Replace($name, $fakes[$name]) }
    $letters = [ordered]@{ 'C' = $true; 'z' = $true; "$([char]0x212A)" = $false; "$([char]0x0130)" = $false; "$([char]0x0131)" = $false }
    foreach ($culture in 'en-US', 'tr-TR') {
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("param(`$Culture, `$Letters)`n" + $text + "`n" + @'
class FakeIO {
    static [bool] Exists([string]$Path) { return $true }
    static [string] GetFullPath([string]$Path) { return $Path }
    static [object] Drive([string]$Root) { return [pscustomobject]@{ DriveType = 'Fixed' } }
    static [object] Folder([string]$Path) { return [pscustomobject]@{ Attributes = [IO.FileAttributes]::Directory; Parent = $null } }
}
[Threading.Thread]::CurrentThread.CurrentCulture = $Culture
$script:RooIndustriesInstallRoot = 'C:\Program Files\Roo Industries'
function Get-Item([string]$LiteralPath) {
    if (-not $LiteralPath.EndsWith('User Shell Folders')) { return 'hive' }
    if ($null -eq $script:Local) { return $null }
    [pscustomobject]@{} | Add-Member -PassThru ScriptMethod GetValue { $script:Local } | Add-Member -PassThru ScriptMethod GetValueKind { 'String' }
}
foreach ($letter in $Letters) {
    foreach ($where in 'profile', 'local') {
        $script:Local = if ($where -eq 'local') { $letter + ':\Data' } else { $null }
        $profile = if ($where -eq 'profile') { $letter + ':\Users\a' } else { 'C:\Users\a' }
        [pscustomobject]@{ letter = $letter; where = $where; kept = $(try { $null = Get-RooIndustriesUserFolder -Sid 'S-1-5-21-1' -Profile $profile; $true } catch { $false }) }
    }
}
'@).AddArgument($culture).AddArgument([string[]]$letters.Keys)
            $observed = @($shell.Invoke())
            foreach ($problem in $shell.Streams.Error) { "${common}:1: UserFolder: the user folder check failed to run under ${culture}: $problem" }
        } finally {
            $shell.Dispose()
        }
        foreach ($letter in $letters.Keys) {
            foreach ($where in 'profile', 'local') {
                $row = @($observed | Where-Object { $_.letter -ceq $letter -and $_.where -eq $where })
                if ($row.Count -ne 1 -or $row[0].kept -ne $letters[$letter]) { '{0}:1: UserFolder: under {1}, a {2} on drive "{3}" must be {4} like the app''s C# rule (ASCII drive letters only), but it was {5}.' -f $common, $culture, $where, $letter, $(if ($letters[$letter]) { 'used' } else { 'refused' }), $(if ($row.Count -eq 1 -and $row[0].kept) { 'used' } else { 'refused' }) }
            }
        }
    }
}

function Test-OldReleaseEndControls {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('old-release-check-' + [Guid]::NewGuid().ToString('N'))
    $common = 'tools/validation/Update/Harness.Common.ps1'
    $fixture = 'tools/validation/Update/Untaken.ps1'
    try {
        [void][IO.Directory]::CreateDirectory((Join-Path $temporary 'tools/validation/Update'))
        [IO.File]::Copy((Join-Path $root $common), (Join-Path $temporary $common))
        [IO.File]::WriteAllText((Join-Path $temporary $fixture), "switch (`$step) { 'p2' { if (`$false) { Set-HarnessOldReleaseEnd `$old -Press }; `$script:installPressed = [DateTime]::UtcNow } }`nCompare-HarnessDefender")
        if (-not @(Get-OldReleaseEndFailures -Root $temporary -Files @($common, $fixture) | Where-Object { $_ -like "${fixture}:1: OldReleaseEnd: *without Set-HarnessOldReleaseEnd -Press*" }).Count) { "Negative control failed: a -Press call in a branch that may not run counted for the setup start after it" }
        [IO.File]::WriteAllText((Join-Path $temporary $fixture), "switch (`$step) { 'p2' { for (;; Set-HarnessOldReleaseEnd `$old -Press) { `$script:installPressed = [DateTime]::UtcNow; break } } }`nCompare-HarnessDefender")
        if (-not @(Get-OldReleaseEndFailures -Root $temporary -Files @($common, $fixture) | Where-Object { $_ -like "${fixture}:1: OldReleaseEnd: *without Set-HarnessOldReleaseEnd -Press*" }).Count) { "Negative control failed: a -Press call in a for loop's iterator counted for the setup start in its body" }
    } finally {
        if ([IO.Directory]::Exists($temporary)) { [IO.Directory]::Delete($temporary, $true) }
    }
}

function Test-GovernorGateFixtureControls {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('governor-gate-check-' + [Guid]::NewGuid().ToString('N'))
    $copied = @('backend/scripts/GovernorOwnership.Common.ps1', 'tools/validation/Background/RestoreSimulation.Common.ps1')
    $cases = @(
        @{ File = 'backend/scripts/Caller.ps1'; Source = 'function Invoke-Caller { $gate = Enter-RooIndustriesGovernorGate; try {} finally { $gate.Close() } }'; Expected = '*the backend calls Close on the governor gate*' },
        @{ File = 'tools/validation/Fake.ps1'; Source = 'function Enter-RooIndustriesGovernorGate { return [pscustomobject]@{} }'; Expected = 'tools/validation/Fake.ps1:1: GovernorGateFixture: *' }
    )
    try {
        foreach ($relative in @($copied + @($cases | ForEach-Object { $_.File }))) { [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName((Join-Path $temporary $relative))) }
        foreach ($relative in $copied) { [IO.File]::Copy((Join-Path $root $relative), (Join-Path $temporary $relative)) }
        foreach ($case in $cases) {
            [IO.File]::WriteAllText((Join-Path $temporary $case.File), $case.Source, [Text.UTF8Encoding]::new($false))
            $observed = @(Get-GovernorGateFixtureFailures -Root $temporary -Files @($copied + $case.File))
            if (-not @($observed | Where-Object { $_ -like $case.Expected }).Count) {
                "Negative control failed: $($case.File) did not produce $($case.Expected)"
            }
        }
    } finally {
        if ([IO.Directory]::Exists($temporary)) { [IO.Directory]::Delete($temporary, $true) }
    }
}

$failures = [Collections.Generic.List[string]]::new()
$parsed = 0
$analyzed = 0
try {
    try {
        Import-Module PSScriptAnalyzer -RequiredVersion 1.25.0 -ErrorAction Stop
    } catch {
        throw 'PSScriptAnalyzer 1.25.0 is required. Install-Module PSScriptAnalyzer -RequiredVersion 1.25.0 -Scope CurrentUser -Force'
    }
    $listed = @(& git -C $root ls-files -z -- '*.ps1' '*.psm1' '*.psd1') -join "`n"
    if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed while collecting PowerShell sources.' }
    $files = @($listed.Split([char[]]@([char]0), [StringSplitOptions]::RemoveEmptyEntries))
    if (-not $files.Count) { throw 'git ls-files returned no PowerShell sources.' }
    foreach ($relative in $files) {
        $parsed++
        $analyzed++
        try {
            Get-PowerShellFailures -Path (Join-Path $root $relative) -Relative $relative -Analyze | ForEach-Object { $failures.Add($_) }
        } catch {
            $failures.Add(('{0}:1: PowerShell analysis failed: {1}' -f $relative, $_.Exception.Message))
        }
    }
    Test-PowerShellControls | ForEach-Object { $failures.Add($_) }
    Get-GovernorGateFixtureFailures -Root $root -Files $files | ForEach-Object { $failures.Add($_) }
    Test-GovernorGateFixtureControls | ForEach-Object { $failures.Add($_) }
    Get-OldReleaseEndFailures -Root $root -Files $files | ForEach-Object { $failures.Add($_) }
    Test-OldReleaseEndControls | ForEach-Object { $failures.Add($_) }
    Get-DrainRecordFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-RefusalDrainFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-DrainBackstopFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-FinishStepFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-ProgramDataFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-UserFolderFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Get-LanguageGuardFailures -Root $root | ForEach-Object { $failures.Add($_) }
    Test-LanguageGuardControls | ForEach-Object { $failures.Add($_) }
} catch {
    $failures.Add($_.Exception.Message)
}
foreach ($failure in $failures) { Write-Output $failure }
Write-Output ('PowerShell check: {0} files parsed, {1} analyzed, {2} failures' -f $parsed, $analyzed, $failures.Count)
if ($failures.Count) { exit 1 }
exit 0
