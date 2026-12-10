$script:LanguageGuardExempt = 'tools/validation/language-guard-exempt.txt'

function Test-LanguageGuardConstant($Node) {
    $allowed = 'ConstantExpressionAst', 'StringConstantExpressionAst', 'ExpandableStringExpressionAst', 'ArrayLiteralAst', 'ArrayExpressionAst', 'StatementBlockAst', 'PipelineAst', 'CommandExpressionAst', 'UnaryExpressionAst', 'ParenExpressionAst', 'VariableExpressionAst'
    foreach ($child in $Node.FindAll({ $true }, $true)) {
        if ($allowed -notcontains $child.GetType().Name) { return $false }
        if ($child -is [System.Management.Automation.Language.UnaryExpressionAst] -and [string]$child.TokenKind -match 'PlusPlus|MinusMinus') { return $false }
        if ($child -is [System.Management.Automation.Language.VariableExpressionAst] -and -not ($child.VariablePath.DriveName -eq 'env' -or @('true', 'false', 'null', 'PSScriptRoot') -contains $child.VariablePath.UserPath)) { return $false }
    }
    $true
}

function Get-LanguageGuardFailures([string]$Root, [string]$ExemptRoot = $Root) {
    $stop = "`$ErrorActionPreference = 'Stop'"
    $exempt = @(Get-Content -LiteralPath (Join-Path $ExemptRoot $script:LanguageGuardExempt) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $scripts = @(Get-ChildItem -LiteralPath (Join-Path $Root 'backend/scripts') -Filter '*.ps1' -File | ForEach-Object { 'backend/scripts/' + $_.Name }) + @(Get-ChildItem -LiteralPath $Root -Filter 'LeanClientOptimizer.ps1' -File | ForEach-Object { $_.Name })
    foreach ($name in $exempt) {
        if ($ExemptRoot -eq $Root -and $scripts -notcontains ('backend/scripts/' + $name)) { '{0}: LanguageGuard: {1} is exempt but is not a script in backend/scripts.' -f $script:LanguageGuardExempt, $name }
    }
    foreach ($relative in $scripts) {
        $name = Split-Path $relative -Leaf
        if ($relative -like 'backend/scripts/Test-*.ps1') { continue }
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $relative), [ref]$tokens, [ref]$parseErrors)
        $loads = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -like '*FullLanguage.Common.ps1' }, $true)
        if ($exempt -contains $name) {
            if ($loads) { '{0}:{1}: LanguageGuard: an exempt file does not load FullLanguage.Common.ps1; a shared file or a Constrained Language route that loads it refuses the routes built for that mode.' -f $relative, $loads.Extent.StartLineNumber }
            continue
        }
        $guard = if ($relative -eq 'LeanClientOptimizer.ps1') { ". (Join-Path `$PSScriptRoot 'backend\scripts\FullLanguage.Common.ps1')" } else { ". (Join-Path `$PSScriptRoot 'FullLanguage.Common.ps1')" }
        $blocks = @(@($ast.BeginBlock, $ast.ProcessBlock, $ast.EndBlock) | Where-Object { $_ })
        $first = @($blocks | Select-Object -First 1 | ForEach-Object { $_.Statements } | Select-Object -First 2)
        if ($first.Count -lt 2 -or $first[0].Extent.Text -cne $stop -or $first[1].Extent.Text -cne $guard) {
            '{0}:{1}: LanguageGuard: an entry script starts with $ErrorActionPreference = ''Stop'' and then loads FullLanguage.Common.ps1, or is named in {2}.' -f $relative, $(if ($first.Count) { $first[0].Extent.StartLineNumber } else { 1 }), $script:LanguageGuardExempt
        }
        $early = @()
        if ($ast.DynamicParamBlock) { $early += , @($ast.DynamicParamBlock, 'dynamicparam') }
        foreach ($using in @($ast.UsingStatements | Where-Object { $_.UsingStatementKind -ne 'Namespace' })) { $early += , @($using, 'using module or assembly') }
        if (-not $ast.BeginBlock -and $ast.ProcessBlock) { '{0}:{1}: LanguageGuard: the guard sits in a process block, which an empty pipeline skips; put it first in a begin block.' -f $relative, $ast.ProcessBlock.Extent.StartLineNumber }
        foreach ($requires in @($tokens | Where-Object { $_.Kind -eq 'Comment' -and $_.Text -match '^#requires\s' -and $_.Text -notmatch '^#requires\s+-v[a-z]*\s+[\d.]+\s*$' })) { $early += , @($requires, '#requires other than -Version') }
        foreach ($type in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeDefinitionAst] }, $true))) { $early += , @($type, 'a class or enum') }
        foreach ($trap in @($blocks | ForEach-Object { $_.Traps } | Where-Object { $_ })) { $early += , @($trap, 'a script-level trap') }
        if ($ast.ParamBlock) {
            foreach ($attribute in @($ast.ParamBlock.Attributes) + @($ast.ParamBlock.Parameters | ForEach-Object { $_.Attributes })) {
                if ($attribute.Find({ param($node) $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true)) { $early += , @($attribute, 'an attribute that runs a script block') }
            }
            foreach ($parameter in @($ast.ParamBlock.Parameters | Where-Object { $_.DefaultValue -and -not (Test-LanguageGuardConstant $_.DefaultValue) })) { $early += , @($parameter.DefaultValue, 'a parameter default that is not a constant, $PSScriptRoot or an $env: read') }
        }
        foreach ($item in $early) { '{0}:{1}: LanguageGuard: {2} runs before FullLanguage.Common.ps1 can refuse Constrained Language.' -f $relative, $item[0].Extent.StartLineNumber, $item[1] }
    }
}
