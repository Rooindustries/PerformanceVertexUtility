param([Parameter(Mandatory = $true)][string]$RequestPath)
$ErrorActionPreference = 'Stop'
$request = Get-Content -LiteralPath $RequestPath -Raw | ConvertFrom-Json
$hole = [string][char]0
$pathPiece = [string][char]1
$self = [string][char]2
$block = [string][char]3
$root = [string][char]4
$facts = [Collections.Generic.List[object]]::new()
$fixed = @('true', 'false', 'null', 'PSScriptRoot', 'PSCommandPath')
$engine = @('SessionState', 'SessionStateProxy', 'InvokeCommand', 'InvokeProvider', 'Runspace', 'PSVariable', 'PreCommandLookupAction', 'PostCommandLookupAction', 'CommandNotFoundAction', 'LocationChangedAction')
$modules = @('Microsoft.PowerShell.Core', 'Microsoft.PowerShell.Utility', 'Microsoft.PowerShell.Management', 'Microsoft.PowerShell.Security')
$launches = @{
    'Start-Process' = @{ program = 'FilePath'; arguments = 'ArgumentList'; allowed = @('FilePath', 'ArgumentList', 'Wait', 'PassThru', 'NoNewWindow', 'WindowStyle', 'RedirectStandardOutput', 'RedirectStandardError', 'WorkingDirectory') }
    'New-ScheduledTaskAction' = @{ program = 'Execute'; arguments = 'Argument'; allowed = @('Execute', 'Argument', 'WorkingDirectory') }
}

function Get-Name($Variable) { $Variable.VariablePath.UserPath -replace '^(global|script|local|private|using):' }

function Get-Owner($Node) {
    for ($at = $Node.Parent; $null -ne $at; $at = $at.Parent) { if ($at -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $at } }
    return $script:tree
}

function Get-Scope($Owner) {
    if ($script:scopes.ContainsKey($Owner)) { return $script:scopes[$Owner] }
    $parameters = @(if ($Owner -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Owner.Parameters) { $Owner.Parameters } elseif ($Owner.Body.ParamBlock) { $Owner.Body.ParamBlock.Parameters } elseif ($Owner.ParamBlock) { $Owner.ParamBlock.Parameters })
    $info = @{ local = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); blocks = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); assigned = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
    foreach ($parameter in $parameters) { $name = Get-Name $parameter.Name; [void]$info.local.Add($name); if ($parameter.StaticType -eq [scriptblock]) { [void]$info.blocks.Add($name) } }
    [void]$info.local.Add('args'); [void]$info.local.Add('input')
    foreach ($node in $Owner.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -or $args[0] -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)) {
        $target = if ($node -is [System.Management.Automation.Language.ForEachStatementAst]) { $node.Variable } else { $node.Left }
        foreach ($variable in $target.FindAll({ $args[0] -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) { $name = Get-Name $variable; [void]$info.local.Add($name); [void]$info.assigned.Add($name) }
    }
    $script:scopes[$Owner] = $info
    return $info
}

function Test-Block($Variable) {
    $info = Get-Scope (Get-Owner $Variable)
    $name = Get-Name $Variable
    return $info.blocks.Contains($name) -and -not $info.assigned.Contains($name)
}

function Test-Varied($Ast, $Owner) {
    if ($Ast -isnot [System.Management.Automation.Language.Ast]) { return $false }
    $local = (Get-Scope $Owner).local
    return $null -ne $Ast.Find({ $args[0] -is [System.Management.Automation.Language.VariableExpressionAst] -and $local.Contains((Get-Name $args[0])) -and -not (Test-Block $args[0]) }, $true)
}

function Add-Fact($Node, [string]$Kind, [string]$Name, $Arguments = $null, [hashtable]$Extra = @{}, $Program = $null, $Given = $null) {
    $fact = [ordered]@{ file = $script:file; line = $Node.Extent.StartLineNumber + $script:offset; offset = $Node.Extent.StartOffset; text = $Node.Extent.StartScriptPosition.Line; kind = $Kind; name = $Name; args = $Arguments }
    foreach ($key in $Extra.Keys) { $fact[$key] = $Extra[$key] }
    if ($Kind -in 'command', 'unreadable') {
        for ($at = $Node.Parent; $null -ne $at -and $at -isnot [System.Management.Automation.Language.FunctionDefinitionAst]; $at = $at.Parent) { }
        $within = if ($null -ne $at) { $at.Name } elseif ($script:scriptParameters) { '<script>' } else { $null }
        if ($within) {
            $owner = if ($null -ne $at) { $at } else { $script:tree }
            $parts = if ($null -ne $Given) { @($Given) } elseif ($Node -is [System.Management.Automation.Language.CommandAst]) { @($Node.CommandElements) } else { @($Node) }
            $fact.within = $within
            $fact.fromParameter = @($parts | Where-Object { Test-Varied $_ $owner }).Count -gt 0
            $first = if ($null -ne $Program) { $Program } elseif ($Node -is [System.Management.Automation.Language.CommandAst]) { $Node.CommandElements[0] } else { $Node }
            $fact.programFromParameter = Test-Varied $first $owner
        }
    }
    $facts.Add([pscustomobject]$fact)
}

function Join-Place([string[]]$Parts) {
    $out = ''
    for ($index = 0; $index -lt $Parts.Count; $index++) {
        $part = $Parts[$index]
        if ($index -gt 0) { $out += '\' }
        $out += $part
    }
    return $out
}

function Get-Place($Node) {
    if ($null -eq $Node) { return $hole }
    switch ($Node.GetType().Name) {
        'StringConstantExpressionAst' { return $Node.Value }
        'ExpandableStringExpressionAst' {
            $value = $Node.Value
            $out = ''
            $at = 0
            foreach ($nested in $Node.NestedExpressions) {
                $index = $value.IndexOf($nested.Extent.Text, $at, [StringComparison]::Ordinal)
                if ($index -lt 0) { return $hole }
                $out += $value.Substring($at, $index - $at) + (Get-Place $nested)
                $at = $index + $nested.Extent.Text.Length
            }
            return $out + $value.Substring($at)
        }
        'VariableExpressionAst' {
            $name = Get-Name $Node
            if ($name -eq 'PSScriptRoot') { return $root }
            if ($name -eq 'PSCommandPath') { return $self }
            if ($name -match '^env:') { return $pathPiece }
            if (Test-Block $Node) { return $block }
            return $hole
        }
        'ParenExpressionAst' { return Get-Place $Node.Pipeline }
        'PipelineAst' { if ($Node.PipelineElements.Count -eq 1) { return Get-Place $Node.PipelineElements[0] } }
        'CommandExpressionAst' { return Get-Place $Node.Expression }
        'SubExpressionAst' { if ($Node.SubExpression.Statements.Count -eq 1) { return Get-Place $Node.SubExpression.Statements[0] } }
        'ArrayExpressionAst' { if ($Node.SubExpression.Statements.Count -eq 1) { return Get-Place $Node.SubExpression.Statements[0] } }
        'BinaryExpressionAst' { if ($Node.Operator -eq 'Plus') { return (Get-Place $Node.Left) + (Get-Place $Node.Right) } }
        'ScriptBlockExpressionAst' { return $block }
        'MemberExpressionAst' {
            if ($Node.Extent.Text -match '^\$MyInvocation\.MyCommand\.(Path|Definition)$') { return $self }
            if ($Node.Static -and $Node.Extent.Text -match '^\[(System\.)?Environment\]::SystemDirectory$') { return $pathPiece }
        }
        'InvokeMemberExpressionAst' {
            if ($Node.Static -and $Node.Expression.TypeName.FullName -match '^(System\.)?IO\.Path$') {
                $given = @(if ($Node.Arguments) { $Node.Arguments })
                switch ($Node.Member.Value) {
                    'Combine' { return Join-Place @(foreach ($part in $given) { Get-Place $part }) }
                    'Join' { return Join-Place @(foreach ($part in $given) { Get-Place $part }) }
                    'GetFullPath' { if ($given.Count -eq 1) { return (Get-Place $given[0]).Replace($hole, $pathPiece) } }
                    'GetTempPath' { return $pathPiece }
                    'GetDirectoryName' { return $pathPiece }
                }
            }
            if ($Node.Static -and $Node.Expression.TypeName.FullName -match '^(System\.)?Environment$' -and $Node.Member.Value -eq 'GetFolderPath') { return $pathPiece }
        }
        'CommandAst' {
            $name = $Node.GetCommandName()
            $named = @($Node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })
            if ($name -eq 'Join-Path' -and -not @($named | Where-Object { $_.ParameterName -notin 'Path', 'ChildPath', 'AdditionalChildPath' -or $_.Argument }).Count) {
                return Join-Place @($Node.CommandElements | Select-Object -Skip 1 | Where-Object { $_ -isnot [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { Get-Place $_ })
            }
            if ($name -eq 'Split-Path' -and $named.Count -eq 1 -and $named[0].ParameterName -eq 'Parent' -and $Node.CommandElements.Count -eq 3) {
                $value = Get-Place @($Node.CommandElements | Where-Object { $_ -isnot [System.Management.Automation.Language.CommandParameterAst] })[1]
                if ([string]::Equals($value, $self, [StringComparison]::Ordinal)) { return $root }
                if ($value.StartsWith($root, [StringComparison]::Ordinal)) { return $value + '\..' }
                return $pathPiece
            }
        }
    }
    return $hole
}

function Get-Element($Element) {
    if ($Element -is [System.Management.Automation.Language.CommandParameterAst]) {
        $parameter = [ordered]@{ param = $Element.ParameterName }
        if ($Element.Argument) { $parameter.value = Get-Place $Element.Argument }
        return [pscustomobject]$parameter
    }
    if ($Element -is [System.Management.Automation.Language.VariableExpressionAst] -and $Element.Splatted) { return [pscustomobject]@{ splat = $true } }
    if ($Element -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return [pscustomobject]@{ block = $true } }
    if ($Element -is [System.Management.Automation.Language.ArrayLiteralAst]) { return [pscustomobject]@{ many = @($Element.Elements | ForEach-Object { Get-Place $_ }) } }
    return [pscustomobject]@{ pieces = (Get-Place $Element) }
}

function Get-Bound($Command, [string]$Name, [int]$Position) {
    $elements = $Command.CommandElements
    $positional = 0
    for ($index = 1; $index -lt $elements.Count; $index++) {
        $element = $elements[$index]
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            if ($element.ParameterName -eq $Name) { if ($element.Argument) { return $element.Argument }; return $elements[$index + 1] }
            if (-not $element.Argument -and $index + 1 -lt $elements.Count -and $elements[$index + 1] -isnot [System.Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -notin 'Wait', 'PassThru', 'NoNewWindow') { $index++ }
            continue
        }
        if ($positional -eq $Position) { return $element }
        $positional++
    }
    return $null
}

function Resolve-TypeName([string]$Name) {
    $type = $Name -as [type]
    if ($type) { return $type.FullName -replace '`\d+', '' -replace '\[.*$', '' }
    return ($Name -replace '\[.*$', '')
}

function Read-Launch($Node, $Rule) {
    $named = @($Node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })
    if (@($named | Where-Object { $_.ParameterName -notin $Rule.allowed }).Count -or @($Node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted }).Count) {
        Add-Fact $Node 'unreadable' ($Node.GetCommandName() + ' is given a parameter or splat the check has no rule for')
        return
    }
    $program = Get-Bound $Node $Rule.program 0
    $list = Get-Bound $Node $Rule.arguments 1
    $items = @(if ($null -eq $list) { } elseif ($list -is [System.Management.Automation.Language.ArrayLiteralAst]) { $list.Elements } else { $list })
    $argumentsOut = @($items | ForEach-Object { [pscustomobject]@{ line = (Get-Place $_) } })
    Add-Fact $Node 'command' '' $argumentsOut @{ pieces = (Get-Place $program); operator = $Node.GetCommandName() } $program @($program, $list)
}

function Read-Command($Node) {
    $name = $Node.GetCommandName()
    if ($name -match '^([A-Za-z][\w.]*)\\(.+)$') {
        if ($Matches[1] -notin $modules) { Add-Fact $Node 'unreadable' 'this names a command through a module the check does not read'; return }
        $name = $Matches[2]
    }
    $arguments = @($Node.CommandElements | Select-Object -Skip 1 | ForEach-Object { Get-Element $_ })
    $operator = [string]$Node.InvocationOperator
    if (-not $name) {
        $first = $Node.CommandElements[0]
        if ($first -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return }
        $value = Get-Place $first
        if ([string]::Equals($value, $block, [StringComparison]::Ordinal) -or [string]::Equals($value, $self, [StringComparison]::Ordinal)) { return }
        Add-Fact $Node 'command' '' $arguments @{ pieces = $value; operator = $operator }
        return
    }
    if ($launches.ContainsKey($name)) { Read-Launch $Node $launches[$name]; return }
    if ($name -in 'Select-Object', 'select') {
        $at = [array]::FindIndex([object[]]$Node.CommandElements, [Predicate[object]] { param($e) $e -is [System.Management.Automation.Language.CommandParameterAst] -and $e.ParameterName.Length -ge 3 -and 'ExpandProperty'.StartsWith($e.ParameterName, [StringComparison]::OrdinalIgnoreCase) })
        $expanded = if ($at -lt 0) { $null } elseif ($Node.CommandElements[$at].Argument) { $Node.CommandElements[$at].Argument } else { $Node.CommandElements[$at + 1] }
        if ($at -ge 0 -and ($expanded -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $expanded.Value -in $engine)) { Add-Fact $Node 'unreadable' 'Select-Object -ExpandProperty must name a literal property that is not part of PowerShell''s session state'; return }
    }
    switch -regex ($name) {
        '^(Invoke-Expression|iex)$' { Add-Fact $Node 'unreadable' 'Invoke-Expression runs text as code'; return }
        '^Add-Type$' { Add-Fact $Node 'unreadable' 'Add-Type compiles or loads code the check does not read'; return }
        '^(ForEach-Object|%|foreach)$' {
            $member = Get-Bound $Node 'MemberName' 0
            if ($member -and $member -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
                if ($member -is [System.Management.Automation.Language.StringConstantExpressionAst]) { Add-Fact $Node 'method' ('.' + $member.Value.ToLowerInvariant()) $null }
                else { Add-Fact $Node 'unreadable' 'the member name is built from values the check cannot read' }
                return
            }
        }
        '^New-Object$' {
            $com = Get-Bound $Node 'ComObject' -1
            if ($com) { if ($com -is [System.Management.Automation.Language.StringConstantExpressionAst]) { Add-Fact $Node 'call' ('com:' + $com.Value) @() } else { Add-Fact $Node 'unreadable' 'the COM class is built from values the check cannot read' }; return }
            $type = Get-Bound $Node 'TypeName' 0
            if ($type -is [System.Management.Automation.Language.StringConstantExpressionAst]) { Add-Fact $Node 'call' ((Resolve-TypeName $type.Value) + '..ctor') @() }
            else { Add-Fact $Node 'unreadable' 'the type name is built from values the check cannot read' }
            return
        }
    }
    Add-Fact $Node 'command' $name $arguments @{ operator = $operator; piped = ($Node.Parent -is [System.Management.Automation.Language.PipelineAst] -and $Node.Parent.PipelineElements.IndexOf($Node) -gt 0) }
}

function Test-Reflected($Node) {
    return $Node -is [System.Management.Automation.Language.MemberExpressionAst] -and $Node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Node.Member.Value -in 'Properties', 'Members', 'Methods' -and
        $Node.Expression -is [System.Management.Automation.Language.MemberExpressionAst] -and $Node.Expression.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Node.Expression.Member.Value -eq 'PSObject'
}

function Test-Conversion($TypeName) {
    $name = $TypeName.FullName
    if ($TypeName -is [System.Management.Automation.Language.ArrayTypeName]) { return Test-Conversion $TypeName.ElementType }
    if ($TypeName -is [System.Management.Automation.Language.GenericTypeName]) { return (Test-Conversion $TypeName.TypeName) -and -not @($TypeName.GenericArguments | Where-Object { -not (Test-Conversion $_) }).Count }
    if ($request.types -contains $name.ToLowerInvariant()) { return $true }
    $type = $name -as [type]
    return $null -ne $type -and ($type.IsEnum -or $request.types -contains $type.FullName.ToLowerInvariant())
}

$understood = @('ArrayExpressionAst', 'ArrayLiteralAst', 'AssignmentStatementAst', 'AttributeAst', 'AttributedExpressionAst', 'BinaryExpressionAst', 'BlockStatementAst', 'BreakStatementAst', 'CatchClauseAst',
    'CommandAst', 'CommandExpressionAst', 'CommandParameterAst', 'ConstantExpressionAst', 'ContinueStatementAst', 'ConvertExpressionAst', 'DataStatementAst', 'DoUntilStatementAst', 'DoWhileStatementAst',
    'ExitStatementAst', 'ExpandableStringExpressionAst', 'FileRedirectionAst', 'ForEachStatementAst', 'ForStatementAst', 'FunctionDefinitionAst', 'FunctionMemberAst', 'HashtableAst', 'IfStatementAst',
    'IndexExpressionAst', 'InvokeMemberExpressionAst', 'MemberExpressionAst', 'MergingRedirectionAst', 'NamedAttributeArgumentAst', 'NamedBlockAst', 'ParamBlockAst', 'ParameterAst', 'ParenExpressionAst',
    'PipelineAst', 'PipelineChainAst', 'PropertyMemberAst', 'ReturnStatementAst', 'ScriptBlockAst', 'ScriptBlockExpressionAst', 'StatementBlockAst', 'StringConstantExpressionAst', 'SubExpressionAst',
    'SwitchStatementAst', 'TernaryExpressionAst', 'ThrowStatementAst', 'TrapStatementAst', 'TryStatementAst', 'TypeConstraintAst', 'TypeDefinitionAst', 'TypeExpressionAst', 'UnaryExpressionAst',
    'UsingExpressionAst', 'UsingStatementAst', 'VariableExpressionAst', 'WhileStatementAst')

function Read-Ast($Ast) {
    if ($Ast.ScriptRequirements -and ($Ast.ScriptRequirements.RequiredModules.Count -or $Ast.ScriptRequirements.RequiredAssemblies.Count)) { Add-Fact $Ast 'unreadable' 'a #requires line loads a module or assembly the check does not read' }
    foreach ($node in $Ast.FindAll({ $true }, $true)) {
        if ($node.GetType().Name -notin $understood) { Add-Fact $node 'unreadable' ('the check has no rule for the PowerShell construct ' + $node.GetType().Name); continue }
        switch ($node.GetType().Name) {
            'TypeDefinitionAst' { Add-Fact $node 'type' $node.Name $null; if ($node.BaseTypes.Count) { Add-Fact $node 'unreadable' 'a class that derives from another type runs code of that type the check does not see' } }
            'FunctionDefinitionAst' { Add-Fact $node 'define' $node.Name $null }
            'CommandAst' { Read-Command $node }
            'VariableExpressionAst' {
                $name = Get-Name $node
                if ($name -match '^(PSDefaultParameterValues|ExecutionContext)$') { Add-Fact $node 'unreadable' ('this uses $' + $name + ', which changes what later commands do'); continue }
                if ($name -match '^env:(GITHUB_ENV|GITHUB_PATH)$') { Add-Fact $node 'unreadable' ('this reaches ' + $Matches[1] + ', a file whose lines set the environment or program search path of later workflow steps'); continue }
                if ($name -match ':' -and $name -notmatch '^env:') { Add-Fact $node 'unreadable' ('this reaches a variable through the ' + $name.Split(':')[0] + ': drive, which can change what a command name runs'); continue }
                $target = $node
                while ($target.Parent -is [System.Management.Automation.Language.ConvertExpressionAst] -or $target.Parent -is [System.Management.Automation.Language.AttributedExpressionAst]) { $target = $target.Parent }
                $written = ($target.Parent -is [System.Management.Automation.Language.AssignmentStatementAst] -and [object]::ReferenceEquals($target.Parent.Left, $target)) -or ($target.Parent -is [System.Management.Automation.Language.UnaryExpressionAst] -and $target.Parent.TokenKind -match 'PlusPlus|MinusMinus')
                if ($written -and $name -match '^env:(.+)$' -and $request.environment -notcontains $Matches[1]) { Add-Fact $node 'unreadable' ('this sets the environment variable ' + $Matches[1] + ', which is not on the safe list of names'); continue }
                if ($written -and $name -in 'PSScriptRoot', 'PSCommandPath') { Add-Fact $node 'unreadable' ('this changes $' + $name + ', which the check reads as this script''s own folder'); continue }
            }
            'MemberExpressionAst' {
                if ($node.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { Add-Fact $node 'unreadable' 'a member named by an expression cannot be classified'; continue }
                if (-not $node.Static) { if ($node.Member.Value -in $engine) { Add-Fact $node 'unreadable' ('the member ' + $node.Member.Value + ' reaches PowerShell''s own session state') }; continue }
                if ($node.Expression -isnot [System.Management.Automation.Language.TypeExpressionAst]) { Add-Fact $node 'unreadable' 'a static member of a value names no type the check can classify'; continue }
                Add-Fact $node 'call' ((Resolve-TypeName $node.Expression.TypeName.FullName) + '.' + $node.Member.Value) $null
            }
            'IndexExpressionAst' {
                if ((Test-Reflected $node.Target) -and ($node.Index -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $node.Index.Value -in $engine)) { Add-Fact $node 'unreadable' 'a member reached by name through PSObject must be named by a literal that is not part of PowerShell''s session state' }
            }
            'ConvertExpressionAst' {
                if ($node.Type.TypeName.Name -eq 'scriptblock') { if ($node.Child -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { Add-Fact $node 'unreadable' 'this turns text into a script block' }; continue }
                if (-not (Test-Conversion $node.Type.TypeName)) { Add-Fact $node 'unreadable' ('this converts a value to [' + $node.Type.TypeName.FullName + '], a type whose conversion the check has no rule for') }
            }
            'TypeConstraintAst' {
                if ($node.Parent -is [System.Management.Automation.Language.CatchClauseAst] -or $node.Parent -is [System.Management.Automation.Language.ConvertExpressionAst]) { continue }
                if (-not (Test-Conversion $node.TypeName)) { Add-Fact $node 'unreadable' ('this converts a value to [' + $node.TypeName.FullName + '], a type whose conversion the check has no rule for') }
            }
            'BinaryExpressionAst' {
                if ($node.Operator -eq 'As' -and -not ($node.Right -is [System.Management.Automation.Language.TypeExpressionAst] -and (Test-Conversion $node.Right.TypeName))) { Add-Fact $node 'unreadable' 'this converts a value with -as to a type whose conversion the check has no rule for' }
            }
            'UsingStatementAst' {
                if ($node.UsingStatementKind -eq 'Module') { Add-Fact $node 'command' 'Import-Module' @([pscustomobject]@{ pieces = $node.Name.Value }) @{ operator = '' } }
                elseif ($node.UsingStatementKind -ne 'Namespace') { Add-Fact $node 'unreadable' 'a using statement loads code the check does not read' }
            }
            'InvokeMemberExpressionAst' {
                if ($node.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { Add-Fact $node 'unreadable' 'a member named by an expression cannot be classified'; continue }
                $given = @(if ($node.Arguments) { $node.Arguments })
                $arguments = @(for ($index = 0; $index -lt $given.Count; $index++) {
                    $argument = $given[$index]
                    if ($argument -is [System.Management.Automation.Language.ConstantExpressionAst]) { [pscustomobject]@{ i = $index; value = $argument.Value } }
                    elseif ($argument -is [System.Management.Automation.Language.VariableExpressionAst] -and $argument.VariablePath.UserPath -in 'true', 'false') { [pscustomobject]@{ i = $index; value = ($argument.VariablePath.UserPath -eq 'true') } }
                    elseif ($argument -is [System.Management.Automation.Language.MemberExpressionAst] -and $argument.Static -and $argument.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and $argument.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [pscustomobject]@{ i = $index; value = $argument.Member.Value } }
                    else { [pscustomobject]@{ i = $index } }
                })
                $member = $node.Member.Value
                if ((Test-Reflected $node.Expression) -and -not ($member -in 'Remove', 'Add' -and $given.Count -ge 1 -and $given[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $given[0].Value -notin $engine)) { Add-Fact $node 'unreadable' 'a member reached by name through PSObject must be named by a literal that is not part of PowerShell''s session state'; continue }
                if (-not $node.Static -and $member -eq 'Start') { Add-Fact $node 'unreadable' 'this starts what a value holds through its Start method, so the check cannot read the program' $null @{} $node.Expression (@($node.Expression) + $given); continue }
                if (-not $node.Static) { Add-Fact $node 'method' ('.' + $member.ToLowerInvariant()) $arguments; continue }
                if ($node.Expression -isnot [System.Management.Automation.Language.TypeExpressionAst]) { Add-Fact $node 'unreadable' 'a static call on a value names no type the check can classify'; continue }
                $type = Resolve-TypeName $node.Expression.TypeName.FullName
                if ($type -eq 'System.Diagnostics.Process' -and $member -eq 'Start') {
                    if ($given.Count -eq 2) { Add-Fact $node 'command' '' @([pscustomobject]@{ line = (Get-Place $given[1]) }) @{ pieces = (Get-Place $given[0]); operator = 'Process.Start' } $given[0] $given }
                    else { Add-Fact $node 'unreadable' 'the program this starts comes from start settings made elsewhere, which the check does not follow' }
                    continue
                }
                if ($type -eq 'System.Management.Automation.ScriptBlock' -and $member -eq 'Create') { Add-Fact $node 'unreadable' 'this builds a script block from text'; continue }
                Add-Fact $node 'call' ($type + '.' + $(if ($member -eq 'new') { '.ctor' } else { $member })) $arguments
            }
        }
    }
}

$functions = @{}
$aliases = @{}
$starts = @{}
function Get-Renamed($Node, [switch]$Drive) {
    if ($Node -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { return '*' }
    $pattern = if ($Drive) { '^(?:Microsoft\.PowerShell\.Core\\)?(?:function|alias):+(?:(?:script|global|local|private):)?\\?([^\\/*?\[\]]+)$' } else { '^([^*?\[\]]+)$' }
    if ($Node.Value -match $pattern) { return $Matches[1] }
    return '*'
}

function Add-Definitions([string]$File, $Tree) {
    $functions[$File] = @($Tree.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object {
            $container = $_.Parent.Parent
            , @($_.Name, ($_.Parent -is [System.Management.Automation.Language.NamedBlockAst] -and $container -is [System.Management.Automation.Language.ScriptBlockAst]), $_.Extent.StartOffset, $container.Extent.StartOffset, $container.Extent.EndOffset, [object]::ReferenceEquals($container, $Tree)) })
    $starts[$File] = @(@($Tree.BeginBlock, $Tree.ProcessBlock, $Tree.EndBlock) | Where-Object { $_ } | ForEach-Object { $_.Statements } | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Find({ $args[0] -is [System.Management.Automation.Language.CommandAst] -or $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) } | ForEach-Object { $_.Extent.StartOffset } | Select-Object -First 1) + @($Tree.Extent.EndOffset) | Select-Object -First 1
    $aliases[$File] = @($Tree.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -in 'Set-Alias', 'New-Alias', 'sal', 'nal' }, $true) | ForEach-Object { Get-Renamed (Get-Bound $_ 'Name' 0) }) +
        @($Tree.FindAll({ ($args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $args[0] -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $args[0].Value -match '^(?:Microsoft\.PowerShell\.Core\\)?(function|alias):' }, $true) | ForEach-Object {
            $whole = $_
            while ($whole.Parent -is [System.Management.Automation.Language.BinaryExpressionAst] -or $whole.Parent -is [System.Management.Automation.Language.ParenExpressionAst] -or ($whole.Parent -is [System.Management.Automation.Language.PipelineAst] -and $whole.Parent.PipelineElements.Count -eq 1) -or $whole.Parent -is [System.Management.Automation.Language.CommandExpressionAst]) { $whole = $whole.Parent }
            if ($whole.Parent -isnot [System.Management.Automation.Language.CommandAst] -or $whole.Parent.GetCommandName() -notin 'Get-Item', 'gi', 'Test-Path', 'Get-ChildItem', 'gci', 'dir', 'Get-Content', 'gc', 'type') { Get-Renamed $whole -Drive } }) +
        @($Tree.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $args[0].Left -is [System.Management.Automation.Language.VariableExpressionAst] -and (Get-Name $args[0].Left) -match '^(function|alias):' }, $true) | ForEach-Object { (Get-Name $_.Left) -replace '^\w+:' })
}

foreach ($definition in @($request.definitions)) {
    $tokens = $null
    $errors = $null
    Add-Definitions $definition ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $request.root $definition), [ref]$tokens, [ref]$errors))
}
$items = @($request.files | ForEach-Object { [pscustomobject]@{ file = $_; source = $null; line = 1 } }) + @($request.texts)
foreach ($item in $items) {
    $script:file = $item.file
    $script:offset = $item.line - 1
    $tokens = $null
    $errors = $null
    $ast = if ($null -eq $item.source) { [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $request.root $item.file), [ref]$tokens, [ref]$errors) } else { [System.Management.Automation.Language.Parser]::ParseInput($item.source, [ref]$tokens, [ref]$errors) }
    if ($errors.Count) {
        $facts.Add([pscustomobject]@{ file = $item.file; line = $errors[0].Extent.StartLineNumber + $script:offset; text = $errors[0].Extent.StartScriptPosition.Line; kind = 'unreadable'; name = 'PowerShell cannot read this: ' + $errors[0].Message; args = $null })
        continue
    }
    $script:scriptParameters = $null -ne $ast.ParamBlock -and $ast.ParamBlock.Parameters.Count -gt 0
    $script:tree = $ast
    $script:scopes = [Collections.Generic.Dictionary[object, object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
    if ($null -eq $item.source) { Add-Definitions $item.file $ast }
    Read-Ast $ast
}
[pscustomobject]@{ facts = $facts; functions = $functions; aliases = $aliases; starts = $starts } | ConvertTo-Json -Depth 8 -Compress
