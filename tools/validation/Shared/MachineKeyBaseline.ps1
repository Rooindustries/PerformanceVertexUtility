function Get-RooIndustriesMissingMachineKeys {
    $missing=New-Object System.Collections.Generic.List[string]
    foreach($path in @('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots','SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove')){
        $prefix=''
        foreach($part in $path.Split('\')){
            $prefix=if($prefix){$prefix+'\'+$part}else{$part}
            $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($prefix)
            if($key){$key.Dispose()}elseif(-not $missing.Contains($prefix)){$missing.Add($prefix)}
        }
    }
    return ,[string[]]@($missing|Sort-Object {$_.Split('\').Count} -Descending)
}

function Remove-RooIndustriesEmptyMachineKeys([string[]]$Missing) {
    foreach($path in @($Missing)){
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path)
        if(-not $key){continue}
        try{$empty=$key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0}finally{$key.Dispose()}
        if($empty){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($path,$false)}
    }
}
