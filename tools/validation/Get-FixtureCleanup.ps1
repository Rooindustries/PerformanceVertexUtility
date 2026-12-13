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
            $tail = Get-CommandTail -Text ($launch.Replace('"', ' ').Replace("'", ' ')) -Encoded
            if ($tail) {
                $decoded = Get-EncodedBody $tail.Value
                if (!$decoded) {
                    Write-Site $line $owner "$statement" "$call"
                    continue
                }
                $launch += ' ' + $decoded + ' ' + $tail.Evidence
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

function Get-VariableKey($Node) {
    $Name = $Node.VariablePath.UserPath
    while (($Node.Parent -is [IndexExpressionAst] -and $Node.Parent.Target -eq $Node) -or
        ($Node.Parent -is [MemberExpressionAst] -and $Node.Parent.Expression -eq $Node)) {
        $Node = $Node.Parent
    }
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
        Resolve-Value $var
    }
}

function Resolve-Value($Node, $Seen = @(), $Source = $null, $CanBeBlock = $true,
    $AsText = $false, $ArrayIndex = $null, $Splat = $false, $Items = $null) {
    while ($Node) {
        if ($Node -is [AttributedExpressionAst]) {
            if ($Node -is [ConvertExpressionAst] -and
                $Node.Type.TypeName.FullName -notin 'scriptblock','System.Management.Automation.ScriptBlock') {
                $CanBeBlock = $false
            }
            $Node = $Node.Child
        } elseif ($Node -is [ParenExpressionAst]) { $Node = $Node.Pipeline }
        elseif ($Node -is [SubExpressionAst] -and $Node.SubExpression.Statements.Count -eq 1) {
            $Node = $Node.SubExpression.Statements[0]
        } elseif ($Node -is [PipelineAst] -and $Node.PipelineElements.Count -eq 1) {
            $Node = $Node.PipelineElements[0]
        } elseif ($Node -is [CommandExpressionAst]) { $Node = $Node.Expression }
        else { break }
    }
    if (!$Node) { return }
    if ($Node -is [IndexExpressionAst]) {
        $index = 0
        if ($Node.Index -is [ConstantExpressionAst] -and
            [int]::TryParse([string]$Node.Index.Value, [ref]$index)) {
            Resolve-Value $Node.Target $Seen $Source $CanBeBlock $AsText $index
            return
        }
    }
    if ($Node -is [VariableExpressionAst]) {
        $key = Get-VariableKey $Node
        if ($key -notin $Seen -and $bindings.ContainsKey($key)) {
            foreach ($assignment in $bindings[$key]) {
                $block = $CanBeBlock -and $assignment.CanBeBlock
                Resolve-Value $assignment.Node.Right ($Seen + $key) $assignment.Node $block $AsText $ArrayIndex $Splat
            }
            return
        }
    }
    if ($Splat) {
        foreach ($pair in $Node.KeyValuePairs) {
            if ($pair.Item1.Value -eq 'ArgumentList') { Resolve-Value $pair.Item2 $Seen $Source $CanBeBlock $true }
        }
        return
    }
    if ($Node -is [ArrayExpressionAst] -and $Node.SubExpression.Statements.Count -eq 1) {
        $statement = $Node.SubExpression.Statements[0]
        if ($statement -is [PipelineAst] -and $statement.PipelineElements.Count -eq 1 -and
            $statement.PipelineElements[0].Expression -is [ArrayLiteralAst]) {
            $Node = $statement.PipelineElements[0].Expression
        }
    }
    $array = $null -ne $Items -or $Node -is [ArrayExpressionAst] -or $Node -is [ArrayLiteralAst]
    if ($array) {
        if ($Node -is [ArrayLiteralAst]) { $items = $Node.Elements }
        if ($Node -is [ArrayExpressionAst]) { $items = $Node.SubExpression.Statements }
        if ($null -ne $ArrayIndex -and $ArrayIndex -ge -$items.Count -and $ArrayIndex -lt $items.Count) {
            Resolve-Value $items[$ArrayIndex] $Seen $Source $CanBeBlock $AsText
            return
        }
        if (!$AsText -and $null -eq $ArrayIndex -and $items.Count) {
            foreach ($item in $items) { Resolve-Value $item $Seen $Source $CanBeBlock }
            return
        }
    }
    if ($Node -is [HashtableAst] -and !$AsText -and $null -eq $ArrayIndex) {
        foreach ($pair in $Node.KeyValuePairs) { Resolve-Value $pair.Item2 $Seen $Source $CanBeBlock }
        if ($Node.KeyValuePairs.Count) { return }
    }
    $evidence = $Node.Extent.Text
    if ($Node -is [BinaryExpressionAst] -or $Node -is [UnaryExpressionAst]) {
        foreach ($variable in $Node.FindAll({ param($n) $n -is [VariableExpressionAst] }, $false)) {
            $operands = @(Resolve-Value $variable $Seen $Source $CanBeBlock)
            $evidence += ' ' + ($operands.Evidence -join ' ')
        }
    }
    $values = @($Node)
    $lists = $null
    if ($null -eq $ArrayIndex -and ($array -and $AsText -or $Node -is [ExpandableStringExpressionAst])) {
        $parts = @('')
        if (!$array) {
            $items = $Node.NestedExpressions
            $template = $Node.Extent.Text
            $marker = [guid]::NewGuid().ToString('N')
            for ($i = $items.Count - 1; $i -ge 0; $i--) {
                $extent = $items[$i].Extent
                $start = $extent.StartOffset - $Node.Extent.StartOffset
                $template = $template.Remove($start, $extent.EndOffset - $extent.StartOffset).Insert($start, $marker)
            }
            $tokens = $null
            $null = [Parser]::ParseInput($template, [ref]$tokens, [ref]$null)
            $parts = $tokens[0].Value -split $marker
        }
        $literal = {
            param($text)
            if ($text) {
                [pscustomobject]@{ Evidence = $text
                    Value = [StringConstantExpressionAst]::new($Node.Extent, $text, [StringConstantType]::DoubleQuoted) }
            }
        }
        $texts = @($parts[0])
        $lists = @(,@(& $literal $parts[0]))
        for ($i = 0; $i -lt $items.Count; $i++) {
            $options = @(Resolve-Value $items[$i] $Seen $Source $CanBeBlock $true)
            $evidence += ' ' + ($options.Evidence -join ' ')
            $after = @(& $literal $parts[$i + 1])
            $choices = @(foreach ($option in $options) { if ($option.Pieces) { $option.Pieces } else { ,@($option) } })
            if ($lists.Count * $choices.Count -gt 64) { $lists = @() }
            $lists = @(foreach ($list in $lists) { foreach ($choice in $choices) { ,($list + $choice + $after) } })
            if (!$options.Count -or $texts.Count * $options.Count -gt 64 -or
                $options.Where({ $_.Value -isnot [ConstantExpressionAst] }, 'First').Count) {
                $texts = @()
                continue
            }
            $suffix = $parts[$i + 1]
            if ($array -and $i + 1 -lt $items.Count) { $suffix = ' ' }
            $texts = @(foreach ($prefix in $texts) {
                foreach ($option in $options) { $prefix + [string]$option.Value.Value + $suffix }
            })
        }
        if ($texts.Count) {
            $lists = $null
            $values = foreach ($text in $texts) {
                [StringConstantExpressionAst]::new($Node.Extent, $text, [StringConstantType]::DoubleQuoted)
            }
        }
    }
    foreach ($value in $values) {
        if ($value -ne $Node) { $evidence = $value.Value }
        [pscustomobject]@{
            Value = $value; Source = $Source; Key = $Seen[0]; Evidence = $evidence; Pieces = $lists
            Block = $CanBeBlock -and $value -is [ScriptBlockExpressionAst]
        }
    }
}

function Get-CommandTail($Flag, $Text, [switch]$Encoded, $Pieces) {
    $items = @()
    $evidence = ''
    if ($Flag) {
        $elements = $Flag.Parent.CommandElements
        if ($Flag.Parent -is [ArrayLiteralAst]) { $elements = $Flag.Parent.Elements }
        if ($Flag.Argument) { $items += $Flag.Argument }
        if ($elements) {
            $start = $elements.IndexOf($Flag) + 1
            if ($start -lt $elements.Count) { $items += $elements[$start..($elements.Count - 1)] }
        }
        if ($Flag.ParameterName -in 'ArgumentList','Args') {
            Resolve-Value $items[0] -AsText $true
            return
        }
        if (!$Encoded) {
            if ($items.Count) { Resolve-Value $Flag.Parent -AsText $true -Items $items }
            return
        }
        $Text = $Flag.Value
    }
    foreach ($piece in $Pieces) {
        if ($null -ne $Text) { $items += $piece }
        elseif ($piece.Value -is [StringConstantExpressionAst] -and
            $piece.Value.Value -match '(?:^|\s)--?EncodedCommand\b') { $Text = $piece.Value.Value }
        else { $evidence += ' ' + $piece.Evidence }
    }
    if (!$Encoded) {
        if ($Text -match '(?s)(?:^|\s)--?(Command|c)\b\s+(.+)$') {
            [pscustomobject]@{ Value = $Matches[2] }
        }
        return
    }
    $value = $null
    if ($Text -match '(?s)^(.*?)(?:^|\s)--?EncodedCommand\b\s+([^\s"]+)(.*)$') {
        $value = $Matches[2]
        $evidence = $Matches[1] + ' ' + $Matches[3]
        if ($Flag -is [ExpandableStringExpressionAst]) {
            $argument = $Flag.NestedExpressions.Where({ $_.Extent.Text -eq $value }, 'First')
            if ($argument.Count) { $value = $argument[0] }
            $evidence += ' ' + ((Resolve-Value $Flag).Evidence -join ' ')
        }
    } elseif ($Text -match '(?s)(?:^|\s)--?EncodedCommand\b\s+(.+)$') {
        $value = $Matches[1]
        $evidence += ' ' + $Matches[1]
    } elseif ($Text -match '(?:^|\s)--?EncodedCommand\b\s*$') {
        $part = $Flag
        while ($part.Parent -is [BinaryExpressionAst] -and $part.Parent.Operator -eq 'Plus' -and
            $part.Parent.Right -eq $part) {
            $part = $part.Parent
        }
        if ($part.Parent -is [BinaryExpressionAst] -and $part.Parent.Operator -eq 'Plus') {
            $value = $part.Parent.Right
        }
        if (!$value -and !$items.Count) {
            $value = $Text
            $evidence += ' ' + $Text
        }
    } elseif (!$Flag -and !$items.Count) {
        return
    }
    if (!$value -and $items.Count) {
        $value = $items[0]
        $items = @($items | Select-Object -Skip 1)
    }
    foreach ($item in $items) {
        if ($item -is [Ast]) { $item = @(Resolve-Value $item -AsText $true) }
        $evidence += ' ' + ($item.Evidence -join ' ')
    }
    foreach ($match in [regex]::Matches($evidence, '(?i)(?:^|\s)--?EncodedArguments\b[''"]?\s+[''"]?([a-z0-9+/=]+)')) {
        $evidence += ' ' + (Get-EncodedBody $match.Groups[1].Value)
    }
    if (!$value) { $value = $Flag }
    if ($value -isnot [Ast] -and $value -isnot [string]) { $value = $value.Value }
    if ($value -is [Ast]) {
        foreach ($option in (Resolve-Value $value)) {
            [pscustomobject]@{ Value = $option.Value; Evidence = $evidence }
        }
    } else {
        [pscustomobject]@{ Value = $value; Evidence = $evidence }
    }
}

function Get-EncodedFlag($Node) {
    $Node.FindAll({
        param($n)
        ($n -is [CommandParameterAst] -and $n.ParameterName -match '^-?EncodedCommand$') -or
            (($n -is [StringConstantExpressionAst] -or $n -is [ExpandableStringExpressionAst]) -and
                $n.Value -match '(?:^|\s)--?EncodedCommand\b')
    }, $false)
}

function Get-ProcessArgument($Elements) {
    $hasPath = $Elements.ParameterName -contains 'FilePath'
    for ($i = 1; $i -lt $Elements.Count; $i++) {
        $element = $Elements[$i]
        if ($element.Splatted) {
            Resolve-Value $element -Splat $true
        } elseif ($element -is [CommandParameterAst]) {
            if ($element.ParameterName -in 'Wait','PassThru','NoNewWindow','LoadUserProfile','UseNewEnvironment',
                'WhatIf','Confirm','Verbose','Debug') { continue }
            if ($element.ParameterName -in 'ArgumentList','Args') { Get-CommandTail -Flag $element }
            if (!$element.Argument) { $i++ }
        } elseif (!$hasPath) {
            $hasPath = $true
        } else {
            Resolve-Value $element -AsText $true
        }
    }
}

function Get-EncodedBody($Value) {
    if ($Value -is [StringConstantExpressionAst]) { $Value = $Value.Value }
    if ($Value -is [string]) {
        try {
            [Text.UnicodeEncoding]::new($false,$false,$true).GetString([Convert]::FromBase64String($Value))
        } catch { '' }
        return
    }
    if ($Value -isnot [InvokeMemberExpressionAst] -or $Value.Member.Value -ne 'ToBase64String' -or
        $Value.Arguments.Count -ne 1) { return '' }
    foreach ($resolved in (Resolve-Value $Value.Arguments[0])) {
        $bytes = $resolved.Value
        if ($bytes -isnot [InvokeMemberExpressionAst] -or $bytes.Member.Value -ne 'GetBytes' -or
            $bytes.Arguments.Count -ne 1) { ''; continue }
        foreach ($argument in (Resolve-Value $bytes.Arguments[0])) {
            $body = $argument.Value
            if ($body -is [StringConstantExpressionAst]) { $body.Value }
            else { $argument }
        }
    }
}

function Get-EnumerationSource($Node, $Assigned) {
    $walk = '(?s)\b(Get-ChildItem|gci|ls|dir)\b.*\s-r'
    $values = @($Assigned)
    for ($p = $Node.Parent; $p; $p = $p.Parent) {
        if ($p -isnot [ForEachStatementAst]) { continue }
        if ($p.Condition.Extent.Text -match $walk) { $p.Condition.Extent.Text }
        $values += @(Get-Binding $p.Condition)
    }
    $walks = @($values.Where({ $_.Source -and $_.Value.Extent.Text -match $walk }))
    foreach ($value in $values) {
        if (!$value.Source -or $value.Key -notin $walks.Key) { continue }
        $value.Source.Extent.Text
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
    foreach ($a in $tree.FindAll({param($n) $n -is [AssignmentStatementAst]}, $true)) {
        $left = $a.Left
        $canBeBlock = $true
        while ($left -is [AttributedExpressionAst]) {
            if ($left -is [ConvertExpressionAst] -and
                $left.Type.TypeName.FullName -notin 'scriptblock','System.Management.Automation.ScriptBlock') {
                $canBeBlock = $false
            }
            $left = $left.Child
        }
        if ($left -isnot [VariableExpressionAst]) { continue }
        $key = Get-VariableKey $left
        $bindings[$key] += @([pscustomobject]@{Node=$a; CanBeBlock=$canBeBlock})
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
                $commands = @(Resolve-Value $node.CommandElements[0])
                if ($commands.Count -and !$commands.Where({ !$_.Block }, 'First')) { continue }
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
            } elseif ((Test-DeleteToken $node.Value) -or $node.Value -match '(?:^|\s)--?EncodedCommand\b') {
                Get-Removal $node.Value $line "$(Get-Owner $node)/embedded" @()
            }
            continue
        }
        $statement = Get-Statement $node
        $operation = $node.Extent.Text -replace 'S-1-[\d-]+', '<group>'
        $owner = Get-Owner $node
        $assigned = @(Get-Binding $statement)
        if ($dynamic -and $node -is [CommandAst]) {
            $assigned = $assigned.Where({ !$_.Block })
        }
        $sources = @(Get-EnumerationSource $node $assigned)
        $evidence = $assigned.Evidence
        if ($dynamic) {
            $textToCheck = $statement.Extent.Text + ' ' + ($evidence -join ' ')
            $payloads = @()
            $tails = @()
            if ($name -in 'Start-Process','saps','start') {
                foreach ($argument in (Get-ProcessArgument $node.CommandElements)) {
                    if ($argument.Value -is [StringConstantExpressionAst]) {
                        $payloads += @(Get-CommandTail -Text $argument.Value.Value)
                        $tails += @(Get-CommandTail -Text $argument.Value.Value -Encoded)
                    } else {
                        $textToCheck += ' ' + $argument.Evidence
                        foreach ($list in $argument.Pieces) { $tails += @(Get-CommandTail -Pieces $list -Encoded) }
                    }
                }
            } else {
                if ($node -is [CommandAst]) {
                    $flag = $node.CommandElements.Where({ $_.Extent.Text -match '^-(Command|c)$' }, 'First')
                    if ($name -in 'iex','Invoke-Expression' -and !$flag.Count) { $flag = @($node.CommandElements[0]) }
                    if ($flag.Count) { $payloads = @(Get-CommandTail -Flag $flag[0]) }
                }
                $flags = @(Get-EncodedFlag $node)
                foreach ($assignment in $assigned) { $flags += @(Get-EncodedFlag $assignment.Value) }
                foreach ($flag in $flags) { $tails += @(Get-CommandTail -Flag $flag -Encoded) }
            }
            $nested = @()
            foreach ($payload in $payloads) {
                $body = $payload.Value
                if ($body -is [StringConstantExpressionAst]) { $body = $body.Value }
                if ($body -isnot [string]) {
                    $textToCheck += ' ' + $payload.Evidence
                    continue
                }
                $body = $body.Trim()
                if ($body -match '(?s)^"(.*)"$') { $body = $Matches[1] }
                $nested += @(Get-Removal $body ($line - 1) "$owner/command" @())
            }
            if ($nested.Count) { $nested; continue }
            $unsafe = $false
            foreach ($tail in $tails) {
                if (Test-DeleteToken $tail.Evidence) { $unsafe = $true }
                foreach ($decoded in (Get-EncodedBody $tail.Value)) {
                    if ($decoded -is [pscustomobject]) {
                        $textToCheck += ' ' + $decoded.Evidence
                    } elseif (!$decoded) {
                        $unsafe = $true
                    } else {
                        $nested += @(Get-Removal $decoded ($line - 1) "$owner/encoded" @())
                    }
                }
            }
            if ($nested.Count) { $nested; continue }
            if (!$unsafe -and !(Test-DeleteToken $textToCheck)) { continue }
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
            if ($Context -match '/(command|encoded)$' -and $name -match $remove -and
                (Test-DeleteToken $operation)) { $unsafe = $true }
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
