function Remove-RooIndustriesFixtureTree([string]$Path) {
    $ErrorActionPreference = 'Stop'
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Missing fixture path' }
    if (-not $Path.StartsWith('\\?\')) {
        $Path = [IO.Path]::GetFullPath($Path)
        if ($Path.StartsWith('\\')) { $Path = 'UNC\' + $Path.Substring(2) }
        $Path = '\\?\' + $Path
    }
    $Path = $Path.TrimEnd('\')
    $parent = [IO.Path]::GetDirectoryName($Path)
    if (-not $parent) { throw 'A fixture cannot be a volume root' }
    $ancestors = [Collections.Generic.Stack[string]]::new()
    while ($parent) {
        $ancestors.Push($parent)
        $parent = [IO.Path]::GetDirectoryName($parent)
    }
    foreach ($ancestor in $ancestors) {
        if ([IO.File]::GetAttributes($ancestor) -band [IO.FileAttributes]::ReparsePoint) {
            throw "Fixture cleanup refuses a linked parent: $ancestor"
        }
    }
    $pending = [Collections.Generic.Stack[string]]::new()
    $directories = [Collections.Generic.Stack[string]]::new()
    $files = [Collections.Generic.List[string]]::new()
    $pending.Push($Path)
    while ($pending.Count) {
        $entry = $pending.Pop()
        $attributes = [IO.File]::GetAttributes($entry)
        $directory = $attributes -band [IO.FileAttributes]::Directory
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($directory) { [IO.Directory]::Delete($entry) }
            else { [IO.File]::Delete($entry) }
        } elseif ($directory) {
            $directories.Push($entry)
            foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($entry)) { $pending.Push($child) }
        } else {
            $files.Add($entry)
        }
    }
    foreach ($file in $files) {
        $attributes = [IO.File]::GetAttributes($file)
        if ($attributes -band [IO.FileAttributes]::ReadOnly) {
            [IO.File]::SetAttributes($file, ($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
        }
        [IO.File]::Delete($file)
    }
    foreach ($directory in $directories) { [IO.Directory]::Delete($directory) }
}
