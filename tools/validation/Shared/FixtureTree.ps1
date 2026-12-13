function Get-RooIndustriesFixturePath([string]$Path, [switch]$IfPresent) {
    $ErrorActionPreference = 'Stop'
    try {
        if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Missing fixture path' }
        if ($Path.StartsWith('\\?\UNC\')) { $Path = '\\' + $Path.Substring(8) }
        elseif ($Path.StartsWith('\\?\')) { $Path = $Path.Substring(4) }
        $Path = [IO.Path]::GetFullPath($Path)
        if ($Path.StartsWith('\\')) { $Path = 'UNC\' + $Path.Substring(2) }
        $Path = ('\\?\' + $Path).TrimEnd('\')
        $entries = [Collections.Generic.Stack[string]]::new()
        $entries.Push($Path)
        $parent = [IO.Path]::GetDirectoryName($Path)
        if (-not $parent) { throw 'A fixture cannot be a volume root' }
        while ($parent) {
            $entries.Push($parent)
            $parent = [IO.Path]::GetDirectoryName($parent)
        }
        foreach ($entry in $entries) {
            try { $attributes = [IO.File]::GetAttributes($entry) }
            catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
                if ($IfPresent) { return }
                throw
            }
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($entry -eq $Path) { throw 'step=fixture-root-link Refusing a linked fixture root' }
                throw 'step=fixture-ancestor-link Refusing a linked fixture parent'
            }
        }
        $Path
    } catch {
        if ($_.Exception.Message.StartsWith('step=')) { throw }
        throw "step=fixture-path $($_.Exception.Message)"
    }
}

function Remove-RooIndustriesFixtureTree([string]$Path, [switch]$ResetDeny, [switch]$IfPresent) {
    $ErrorActionPreference = 'Stop'
    $root = Get-RooIndustriesFixturePath $Path -IfPresent:$IfPresent
    if (-not $root) { return }
    $step = 'attributes'
    try {
        if ($ResetDeny) {
            $group = [Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid
            $admins = '*' + [Security.Principal.SecurityIdentifier]::new($group, $null).Value
        }
        $pending = [Collections.Generic.Stack[string]]::new()
        $directories = [Collections.Generic.Stack[string]]::new()
        $pending.Push($root)
        while ($pending.Count) {
            $entry = $pending.Pop()
            $step = 'attributes'
            $attributes = [IO.File]::GetAttributes($entry)
            $directory = $attributes -band [IO.FileAttributes]::Directory
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Refusing a changed fixture entry'
            } elseif ($directory) {
                if ($ResetDeny) {
                    $step = 'icacls'
                    icacls.exe $entry /remove:d $admins /L /Q | Out-Null
                    if ($LASTEXITCODE) { throw "icacls exited with $LASTEXITCODE" }
                }
                $directories.Push($entry)
                $step = 'enumerate'
                foreach ($child in ([IO.DirectoryInfo]::new($entry)).GetFileSystemInfos()) {
                    $flags = $child.Attributes
                    if ([int]$flags -eq -1) { throw 'Cannot classify fixture entry' }
                    if ($flags -band [IO.FileAttributes]::ReparsePoint) {
                        if ($ResetDeny) {
                            icacls.exe $child.FullName /remove:d $admins /L /Q | Out-Null
                            if ($LASTEXITCODE) { throw "icacls exited with $LASTEXITCODE" }
                        }
                        $child.Delete()
                    } else { $pending.Push($child.FullName) }
                }
            } else {
                if ($attributes -band [IO.FileAttributes]::ReadOnly) {
                    [IO.File]::SetAttributes($entry, ($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
                }
                $step = 'delete-file'
                [IO.File]::Delete($entry)
            }
        }
        $step = 'delete-directory'
        foreach ($directory in $directories) { [IO.Directory]::Delete($directory) }
    } catch { throw "step=fixture-$step $($_.Exception.Message)" }
}

function Remove-RooIndustriesFixtureLink([string]$Path) {
    $ErrorActionPreference = 'Stop'
    try {
        if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Missing fixture path' }
        $full = [IO.Path]::GetFullPath($Path)
        $parent = [IO.Path]::GetDirectoryName($full)
        if (-not $parent) { throw 'A fixture link cannot be a volume root' }
        [void](Get-RooIndustriesFixturePath $parent)
        $attributes = [IO.File]::GetAttributes($full)
        if (-not ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Refusing a non-link fixture entry'
        }
        (Get-Item -LiteralPath $full -Force).Delete()
    } catch {
        if ($_.Exception.Message.StartsWith('step=')) { throw }
        throw "step=fixture-unlink $($_.Exception.Message)"
    }
}
