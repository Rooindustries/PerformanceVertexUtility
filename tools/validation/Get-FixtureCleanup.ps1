using namespace System.Management.Automation.Language
using namespace Microsoft.CodeAnalysis.CSharp
using namespace Microsoft.CodeAnalysis.CSharp.Syntax

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$remove = '^(Remove-Item|ri|rm|del|erase|rd|rmdir)$'
$deleteToken = '(?<![\w$(-])(Remove-Item|ri|rm|del|erase|rd|rmdir)(?:\.exe)?(?![\w-])|(?:\.|::)\s*Delete\s*\('
$recurse = '^-(r|re|rec|recu|recur|recurs|recurse)(:|$)'
$reference = [Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile([object].Assembly.Location)
$imports = [CSharpSyntaxTree]::ParseText('global using System.IO; global using System.Collections.Generic;')
$stack = [Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile([Collections.Generic.Stack[int]].Assembly.Location)
$compilation = [CSharpCompilation]::Create('Cleanup').AddReferences($reference,$stack).AddSyntaxTrees($imports)
$declarations = @{}
$folders = "$PSScriptRoot/../../backend/native/Optimizer.Core", "$PSScriptRoot/OptimizerCore"
foreach ($source in (Get-ChildItem -LiteralPath $folders -Filter '*.cs' -File).FullName) {
    $code = [IO.File]::ReadAllText($source)
    if ($code -match '\bvoid\s+Delete\(') {
        $declarations[$source] = [CSharpSyntaxTree]::ParseText($code)
        $compilation = $compilation.AddSyntaxTrees($declarations[$source])
    }
}

function Write-Site($Line, $Owner, $Statement, $Operation, $Target, $Sources = @()) {
    @{file=$file; line=$Line; owner=$Owner; statement=$Statement; operation=$Operation; target=$Target;
        sources=$Sources} |
        ConvertTo-Json -Compress
}

function Test-DeleteToken($Text) {
    $Text = $Text -replace "Remove-Item\s+(?:-LiteralPath\s+)?\(?['`"]?(?:Env|Function):", ''
    $Text -match $deleteToken -or ($Text -match '\brobocopy\b' -and $Text -match '/(MIR|PURGE)\b')
}

function Get-CSharpRemoval($Text, $Offset, $Context, $Targets) {
    $expanded = $Text -replace '(?m)^[ \t]*#(?:if|else|elif|endif)\b[^\n]*', { ' ' * $_.Length }
    $variants = if ($expanded -cne $Text) { $Text, $expanded } else { $Text }
    foreach ($source in $variants) {
        $tree = [CSharpSyntaxTree]::ParseText($source)
        $errors = @($tree.GetDiagnostics() | Where-Object Severity -eq 'Error')
        foreach ($problem in $errors) {
            $line = $Offset + $problem.Location.GetLineSpan().StartLinePosition.Line + 1
            @{file=$file; line=$line; error=$problem.GetMessage()} | ConvertTo-Json -Compress
        }
        if ($errors) { return }
    }
    $root = $tree.GetRoot()
    $local = $compilation
    $existing = $declarations[[IO.Path]::GetFullPath($file)]
    if ($existing) { $local = $local.RemoveSyntaxTrees($existing) }
    $model = $local.AddSyntaxTrees($tree).GetSemanticModel($tree)
    $walks = @{}
    $pattern = '\b(?:Delete|Start|\w*(?:(?:Delete|Remove)\w*Recurs|Recurs\w*(?:Delete|Remove))\w*)\b'
    foreach ($site in @($Targets) + [regex]::Matches($expanded, $pattern, 'IgnoreCase')) {
        if (!$site) { continue }
        $token = $root.FindToken($site.index, $false)
        $ancestors = @($token.Parent.AncestorsAndSelf())
        $owner = $Context
        foreach ($parent in $ancestors) {
            if ($parent -is [TypeDeclarationSyntax] -or $parent -is [MethodDeclarationSyntax] -or
                $parent -is [LocalFunctionStatementSyntax] -or $parent -is [ConstructorDeclarationSyntax]) {
                $owner = "$($parent.Identifier.ValueText)/$owner"
            }
        }
        $statement = $ancestors.Where({ $_ -is [StatementSyntax] }, 'First')[0]
        $line = $Offset + $token.GetLocation().GetLineSpan().StartLinePosition.Line + 1
        if ($site.target) {
            Write-Site $line $owner "$statement" '' $site.target
            continue
        }
        if ($token.ValueText -ne $site.Value) { continue }
        $call = $ancestors.Where({ $_ -is [InvocationExpressionSyntax] }, 'First')[0]
        if (!$call -or $call.Expression.GetLastToken().SpanStart -ne $token.SpanStart) { continue }
        $receiver = $call.Expression.Expression
        $values = $call.ArgumentList.Arguments
        if ($site.Value -eq 'Start') {
            if ("$receiver" -notmatch '\bProcess$') { continue }
            $launch = "$call"
            foreach ($arg in $values) {
                if ($arg.Expression -isnot [IdentifierNameSyntax]) { continue }
                $symbol = $model.GetSymbolInfo($arg.Expression).Symbol
                foreach ($reference in $symbol.DeclaringSyntaxReferences) {
                    $launch += ' ' + $reference.GetSyntax([Threading.CancellationToken]::None)
                }
            }
            if ($launch -match '-EncodedCommand\s+([^"\s]+)') {
                try {
                    $launch += ' ' + [Text.UnicodeEncoding]::new($false,$false,$true).GetString(
                        [Convert]::FromBase64String($Matches[1]))
                } catch {
                    Write-Site $line $owner "$statement" "$call"
                    continue
                }
            }
            if (!(Test-DeleteToken $launch) -and $launch -notmatch '\brobocopy\b') { continue }
        } elseif ($site.Value -eq 'Delete') {
            $declaring = $model.GetSymbolInfo($call).Symbol.ContainingType.Name
            if ($declaring -and $declaring -notin 'Directory','DirectoryInfo','FileSystemInfo') { continue }
            if (!$receiver -and $call.Expression -is [IdentifierNameSyntax] -and !$declaring -and
                $model.GetSymbolInfo($call).CandidateSymbols.ContainingType.Name -notcontains 'Directory') { continue }
            if (!$receiver -and $call.Expression -is [MemberBindingExpressionSyntax]) {
                $receiver = $call.Parent.Expression
            }
            $type = if ($receiver) { $model.GetTypeInfo($receiver).Type.Name }
            if (!$type -and $receiver) { $type = $model.GetSymbolInfo($receiver).Symbol.Name }
            if ($type -eq 'FileSystemInfo' -or $declaring -eq 'FileSystemInfo') {
                $loop = $ancestors.Where({ $_ -is [ForEachStatementSyntax] }, 'First')[0]
                if ($loop) {
                    if ($walks[$loop.SpanStart]) { continue }
                    $walks[$loop.SpanStart] = $true
                    $statement = $loop
                }
            } else {
                $named = $values.Where({ $_.NameColon.Name.Identifier.ValueText -eq 'recursive' }, 'First')
                if (!$named.Count -and (!$values.Count -or $type -eq 'File' -or
                    ($declaring -eq 'Directory' -and $values.Count -eq 1) -or
                    ("$receiver" -match '(^|\.)(File|Directory)$' -and $values.Count -eq 1))) { continue }
                $value = if ($named.Count) { $named[0].Expression } else { $values[$values.Count - 1].Expression }
                while ($value -is [ParenthesizedExpressionSyntax]) { $value = $value.Expression }
                if ($value.Kind() -eq 'FalseLiteralExpression') { continue }
            }
        }
        Write-Site $line $owner "$statement" "$call"
    }
}

function Get-VariableKey($Node, $Name = $Node.VariablePath.UserPath) {
    if ($Node.Parent -is [UsingExpressionAst]) { $Name = "using:$Name" }
    if ($Name -match '^script:') { $Node = $tree }
    $Name = $Name -replace '^(local|private|script):', ''
    while ($Node -and $Node -isnot [ScriptBlockAst]) { $Node = $Node.Parent }
    "$($Node.Extent.StartOffset)/$Name"
}

function Get-Statement($Node) {
    $statement = $Node
    $boundary = $false
    for ($p = $Node.Parent; $p; $p = $p.Parent) {
        if ($p -is [FunctionDefinitionAst]) { break }
        if (!$boundary -and $p -is [StatementAst]) { $statement = $p }
        if ($p -is [NamedBlockAst]) {
            $block = $p.Parent.Parent
            if ($block -isnot [ScriptBlockExpressionAst] -or $block.Parent -isnot [CommandAst] -or
                $block.Parent.Parent.PipelineElements.Count -lt 2) { break }
            $boundary = $false
        } elseif ($p -is [StatementBlockAst] -and $p.Parent -isnot [ArrayExpressionAst] -and
            $p.Parent -isnot [SubExpressionAst]) { $boundary = $true }
    }
    $statement
}

function Get-Owner($Node) {
    $owner = $Context
    $blocks = @()
    for ($p = $Node.Parent; $p; $p = $p.Parent) {
        if ($p -is [FunctionDefinitionAst]) { $owner += "/$($p.Name)" }
        if ($p -is [ScriptBlockExpressionAst]) {
            $container = Get-Statement $p
            $blocks += '/block:' + $container.Extent.Text.Substring(0,
                $p.Extent.StartOffset - $container.Extent.StartOffset).Trim()
        }
        if ($p -is [StatementBlockAst] -and $p.Parent -is [IfStatementAst]) {
            foreach ($clause in $p.Parent.Clauses) {
                if ($clause.Item2 -eq $p) { $blocks += '/block:if ' + $clause.Item1.Extent.Text }
            }
            if ($p.Parent.ElseClause -eq $p) { $blocks += '/block:else ' + $p.Parent.Clauses[0].Item1.Extent.Text }
        }
        if ($p -is [ForEachStatementAst]) { $blocks += '/block:foreach ' + $p.Condition.Extent.Text }
        if ($p -is [StatementBlockAst] -and $p.Parent -is [TryStatementAst] -and
            $p.Parent.Finally -eq $p) { $owner += '/finally' }
    }
    $owner + ($blocks -join '')
}

function Get-Binding($Node) {
    if (!$Node) { return }
    foreach ($var in $Node.FindAll({param($n) $n -is [VariableExpressionAst]}, $true)) {
        $key = Get-VariableKey $var
        if ($bindings.ContainsKey($key)) { $bindings[$key] }
    }
}

function Get-EnumerationSource($Node, $Assigned) {
    $walk = '(?s)\b(Get-ChildItem|gci|ls|dir)\b.*\s-r'
    $assignments = @($Assigned)
    for ($p = $Node.Parent; $p; $p = $p.Parent) {
        if ($p -isnot [ForEachStatementAst]) { continue }
        if ($p.Condition.Extent.Text -match $walk) { $p.Condition.Extent.Text }
        $assignments += @(Get-Binding $p.Condition)
    }
    foreach ($assignment in $assignments) {
        if ($assignment.Right.Extent.Text -match $walk) { $assignment.Extent.Text }
    }
}

function Get-Removal($Text, $Offset, $Context, $Targets) {
    $errors = $null
    $tree = [Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
    if ($errors) {
        foreach ($problem in $errors) {
            @{file=$file; line=$Offset + $problem.Extent.StartLineNumber; error=$problem.Message} |
                ConvertTo-Json -Compress
        }
        return
    }
    $bindings = @{}
    $literals = @{}
    $scriptBlocks = @{}
    foreach ($a in $tree.FindAll({param($n) $n -is [AssignmentStatementAst]}, $true)) {
        $left = $a.Left
        while ($left -is [AttributedExpressionAst]) { $left = $left.Child }
        if ($left -isnot [VariableExpressionAst]) { continue }
        $key = Get-VariableKey $left
        $bindings[$key] += @($a)
        $right = $a.Right
        if ($right -is [PipelineAst] -and $right.PipelineElements.Count -eq 1) {
            $right = $right.PipelineElements[0]
        }
        if ($right -isnot [CommandExpressionAst]) { continue }
        $value = $right.Expression
        if ($value -is [ScriptBlockExpressionAst]) { $scriptBlocks[$a] = $true }
        if ($value.StringConstantType -match 'Quoted$') { $literals[$key] += @($value.Value) }
    }
    foreach ($site in $Targets) {
        $node = $tree.FindAll({
            param($n)
            ($n -is [CommandAst] -or $n -is [InvokeMemberExpressionAst] -or $n -is [StringConstantExpressionAst]) -and
                $n.Extent.StartOffset -le $site.index -and $n.Extent.EndOffset -gt $site.index
        }, $true)[-1]
        $statement = Get-Statement $node
        $sources = @(Get-EnumerationSource $node (Get-Binding $statement))
        Write-Site $site.line (Get-Owner $node) $statement.Extent.Text '' $site.target $sources
    }
    $nodes = $tree.FindAll({
        param($n)
        $n -is [CommandAst] -or ($n -is [InvokeMemberExpressionAst] -and $n.Member.Value -in 'Delete','Invoke') -or
            (($n -is [StringConstantExpressionAst] -or $n -is [ExpandableStringExpressionAst]) -and
                $n.StringConstantType -like '*HereString')
    }, $true)
    foreach ($node in $nodes) {
        $line = $Offset + $node.Extent.StartLineNumber
        if ($node -is [CommandAst]) {
            $name = ($node.GetCommandName() -split '[\\/]')[-1]
            if ($node.CommandElements[0] -is [ScriptBlockExpressionAst]) { continue }
            if ($node.CommandElements[0] -is [VariableExpressionAst]) {
                $commands = $bindings[(Get-VariableKey $node.CommandElements[0])]
                if ($commands -and !$commands.Where({ !$scriptBlocks[$_] }, 'First')) { continue }
            }
            if (!$name -and $node.CommandElements[0].Extent.Text -match 'icacls(\.exe)?') { $name = 'icacls' }
            $shell = '^(cmd|pwsh|powershell|Start-Process|saps|start|iex|Invoke-Expression)(\.exe)?$'
            $dynamic = !$name -or $name -match $shell
            if (!$dynamic -and $name -notmatch $remove -and $name -notmatch '^(icacls|robocopy)(\.exe)?$') { continue }
        } elseif ($node -is [InvokeMemberExpressionAst]) {
            $dynamic = $node.Member.Value -eq 'Invoke'
            $name = ''
        } else {
            if ($node.Value -match '^\s*(using System|namespace |public (static )?class )' -or
                $node.Value -match '^\s*(?:System\.IO\.)?Directory\.Delete') {
                Get-CSharpRemoval $node.Value $line "$(Get-Owner $node)/embedded" @()
            } elseif ((Test-DeleteToken $node.Value) -or $node.Value -match '-EncodedCommand') {
                Get-Removal $node.Value $line "$(Get-Owner $node)/embedded" @()
            }
            continue
        }
        $statement = Get-Statement $node
        $operation = $node.Extent.Text -replace 'S-1-[\d-]+', '<group>'
        $owner = Get-Owner $node
        $assigned = @(Get-Binding $statement)
        if ($dynamic -and $node -is [CommandAst]) {
            $assigned = $assigned.Where({ !$scriptBlocks[$_] })
        }
        $sources = @(Get-EnumerationSource $node $assigned)
        $evidence = $assigned.Right.Extent.Text
        if ($dynamic) {
            $textToCheck = $statement.Extent.Text + ' ' + ($evidence -join ' ')
            $payload = $null
            if ($name -in 'iex','Invoke-Expression') {
                $payload = $node.CommandElements[-1]
            } elseif ($node -is [CommandAst]) {
                $elements = $node.CommandElements
                for ($i = 1; $i -lt $elements.Count; $i++) {
                    if ($elements[$i].Extent.Text -match '^-(Command|c)$') { $payload = $elements[$i+1] }
                }
            }
            $nested = @()
            if ($payload -is [VariableExpressionAst]) {
                $key = Get-VariableKey $payload
                foreach ($literal in $literals[$key]) {
                    $nested += @(Get-Removal $literal ($line - 1) "$owner/command" @())
                }
            } elseif ($payload.StringConstantType -match 'Quoted$') {
                $nested = @(Get-Removal $payload.Value ($line - 1) "$owner/command" @())
            }
            if ($nested.Count) { $nested; continue }
            $encoded = '(?i)(?:^|[\s"''])--?EncodedCommand\b["'']?[\s,]*["'']?([^\s,"'')]+)?'
            if ($operation -match $encoded -or ($evidence -join ' ') -match $encoded) {
                $argument = ([string]$Matches[1]).Trim('+')
                $variable = '\$(?:\{(?<name>[^}]+)\}|(?<name>[\w:]+))'
                if ($argument -match ('^' + $variable + '$')) {
                    $values = $bindings[(Get-VariableKey $node $Matches.name)]
                    $argument = ($values.Right.Extent.Text -join ' ').Trim("'`"")
                }
                $textToCheck += ' ' + $argument
                if ($argument -match '^\(?\[Convert\]::ToBase64String\(' -and
                    $textToCheck -match '\[Text\.Encoding\]::Unicode\.GetBytes\(') {
                    if ($textToCheck -match ('Unicode\.GetBytes\(' + $variable)) {
                        $values = $bindings[(Get-VariableKey $node $Matches.name)]
                        $textToCheck += ' ' + ($values.Right.Extent.Text -join ' ')
                    }
                    if (Test-DeleteToken $textToCheck) {
                        Write-Site $line $owner $statement.Extent.Text $operation -Sources $sources
                    }
                    continue
                }
                try {
                    $decoded = [Text.UnicodeEncoding]::new($false,$false,$true).GetString(
                        [Convert]::FromBase64String($argument))
                } catch {
                    Write-Site $line $owner $statement.Extent.Text $operation -Sources $sources
                    continue
                }
                $nested = @(Get-Removal $decoded ($line - 1) "$owner/encoded" @())
                if ($nested.Count) { $nested }
                elseif (!$decoded -or (Test-DeleteToken $decoded)) {
                    Write-Site $line $owner $statement.Extent.Text $operation -Sources $sources
                }
                continue
            }
            if (!(Test-DeleteToken $textToCheck)) { continue }
        } elseif ($name -match '^icacls(\.exe)?$') {
            if ($operation -match '/L\b' -or $operation -notmatch '/T\b|@\w+') { continue }
        } elseif ($name -match '^robocopy(\.exe)?$') {
            if (!(Test-DeleteToken ($operation + ' ' + ($evidence -join ' ')))) { continue }
        } else {
            if ($operation -match "^Remove-Item\s+-LiteralPath\s+\('(?:HKCU|HKLM|Registry):") { continue }
            $unsafe = $statement.Find({
                param($n)
                ($n -is [CommandParameterAst] -and ('-' + $n.ParameterName) -match $recurse) -or
                    ($n -is [StringConstantExpressionAst] -and $n.Value -match $recurse) -or
                    ($n -is [VariableExpressionAst] -and ($n.Splatted -or (Get-VariableKey $n) -match '^\d+/true$')) -or
                    ($n -is [HashtableAst]) -or
                    ($n -is [CommandAst] -and !$n.GetCommandName())
            }, $true)
            if (!$unsafe -and !$sources.Count -and $operation -notmatch '/s\b' -and
                !($node.Arguments.Count -gt [int]$node.Static -and $node.Arguments[-1].Extent.Text -ne '$false')) {
                continue
            }
        }
        Write-Site $line $owner $statement.Extent.Text $operation -Sources $sources
    }
}

foreach ($request in ([Console]::In.ReadToEnd() | ConvertFrom-Json)) {
    $file = $request.file
    $source = [IO.File]::ReadAllText($file).Replace("`r`n", "`n")
    if ($file -like '*.cs') { Get-CSharpRemoval $source 0 'script' $request.targets }
    else { Get-Removal $source 0 'script' $request.targets }
}
