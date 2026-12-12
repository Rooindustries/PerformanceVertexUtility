using namespace System.Management.Automation.Language

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$remove = '^(Remove-Item|ri|rm|del|erase|rd|rmdir)$'
$enumerate = '^(Get-ChildItem|gci|dir|ls)$'

function Get-CommandLeaf($Command) {
    $name = $Command.GetCommandName()
    if (!$name) { $name = $Command.CommandElements[0].Extent.Text.TrimEnd("')`"") }
    ($name -split '[\\/]')[-1]
}

function Test-Deletion($Node) {
    ($Node -is [CommandAst] -and (Get-CommandLeaf $Node) -match $remove) -or
        ($Node -is [InvokeMemberExpressionAst] -and $Node.Member.Value -eq 'Delete')
}

function Get-Removal($Text, $Offset) {
    $tree = [Parser]::ParseInput($Text, [ref]$null, [ref]$null)
    $nodes = $tree.FindAll({
        param($node)
        ($node -is [InvokeMemberExpressionAst] -and $node.Member.Value -eq 'Delete') -or
            $node -is [CommandAst] -or ($node -is [StringConstantExpressionAst] -and
            $node.StringConstantType -like '*HereString') -or ($node -is [ExpandableStringExpressionAst] -and
            $node.StringConstantType -like '*HereString')
    }, $true)
    $embedded = 'Delete|Remove-Item|\b(ri|rm|del|erase|rd|rmdir|icacls|Get-ChildItem|gci|dir|ls)\b'
    $covered = @{}
    foreach ($node in $nodes) {
        $line = $Offset + $node.Extent.StartLineNumber
        if ($node -is [InvokeMemberExpressionAst]) {
            if (!$node.Arguments.Count -or ($node.Static -and $node.Arguments.Count -lt 2)) { continue }
            $recursive = $node.Arguments[-1].Find({
                param($arg)
                ($arg -is [VariableExpressionAst] -and $arg.VariablePath.UserPath -eq 'true') -or
                    ($arg -is [ConstantExpressionAst] -and $arg.Value -is [int] -and $arg.Value -eq 1 -and
                        $arg.Parent -isnot [IndexExpressionAst])
            }, $true)
            if ($recursive) {
                @{file=$file;line=$line;statement=$node.Extent.Text} | ConvertTo-Json -Compress
            }
            continue
        }
        if ($node -isnot [CommandAst]) {
            if ($node.Value -match $embedded) {
                Get-Removal $node.Value $line
            }
            continue
        }
        if ($covered[$node.Extent.StartOffset]) { continue }
        $name = Get-CommandLeaf $node
        if ($name -match '^cmd(\.exe)?$' -and $node.Extent.Text -match '\s/[ck]\s+["'']?(?:rd|rmdir)\s') {
            if ($node.Extent.Text -match '/s\b|@\w+') {
                @{file=$file;line=$line;statement=$node.Extent.Text} | ConvertTo-Json -Compress
            }
            continue
        }
        if ($name -notmatch $remove -and $name -notmatch $enumerate -and $name -notmatch 'icacls(\.exe)?$') {
            continue
        }
        $argsText = foreach ($arg in $node.CommandElements | Select-Object -Skip 1) {
            if ($arg -is [CommandParameterAst]) { '-' + $arg.ParameterName }
            elseif ($arg -is [StringConstantExpressionAst]) { $arg.Value }
            else { $arg.Extent.Text }
        }
        $argsText = @($argsText)
        $splat = $node.CommandElements.Splatted -contains $true
        $recursive = $splat -or ($argsText -match '^-(r|re|rec|recu|recur|recurs|recurse)(:|$)')
        $statement = $node.Extent.Text
        if ($name -match $remove) {
            if (!$recursive -and !($name -match '^(rd|rmdir)$' -and $argsText -contains '/s')) { continue }
            if ($statement -match "^Remove-Item\s+-LiteralPath\s+\('(?:HKCU|HKLM|Registry):") { continue }
        } elseif ($name -match $enumerate) {
            if (!$recursive) { continue }
            $pipeline = $node.Parent
            $deletion = $pipeline.Find({
                param($n)
                $n.Extent.StartOffset -ge $node.Extent.EndOffset -and (Test-Deletion $n)
            }, $true)
            if ($deletion) {
                $statement = $pipeline.Extent.Text
                $covered[$deletion.Extent.StartOffset] = $true
            } else {
                $owner = $pipeline.Parent
                while ($owner -and $owner -isnot [ForEachStatementAst] -and $owner -isnot [AssignmentStatementAst]) {
                    $owner = $owner.Parent
                }
                if ($owner -is [AssignmentStatementAst]) {
                    $variable = $owner.Left.Extent.Text
                    $owner = $tree.Find({
                        param($n)
                        $n -is [ForEachStatementAst] -and $n.Condition.Extent.Text -eq $variable -and
                            $n.Extent.StartOffset -gt $node.Extent.EndOffset -and
                            $n.Body.Find({param($item) Test-Deletion $item}, $true)
                    }, $true)
                }
                if (!$owner -or !$owner.Body.Find({param($n) Test-Deletion $n}, $true)) { continue }
                $statement += ' ' + $owner.Body.Extent.Text
            }
        } else {
            if ((!$splat -and $argsText -notcontains '/T') -or $argsText -contains '/L') { continue }
            $statement = $statement -replace 'S-1-[\d-]+', '<group>'
        }
        @{file=$file;line=$line;statement=$statement} | ConvertTo-Json -Compress
    }
}

foreach ($file in ([Console]::In.ReadToEnd() | ConvertFrom-Json)) {
    Get-Removal ([IO.File]::ReadAllText($file)) 0
}
