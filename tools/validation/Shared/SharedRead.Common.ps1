function Open-SharedRead([string]$Path){[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))}
function Read-SharedText([string]$Path,[Text.Encoding]$Encoding=[Text.Encoding]::UTF8){$reader=[IO.StreamReader]::new((Open-SharedRead $Path),$Encoding,$true);try{$reader.ReadToEnd()}finally{$reader.Dispose()}}
function Read-SharedContent([string]$Path){$text=Read-SharedText $Path ([Text.Encoding]::Default);if($text.Length){$text}}
function Read-SharedLines([string]$Path,[Text.Encoding]$Encoding=[Text.Encoding]::UTF8){$reader=[IO.StreamReader]::new((Open-SharedRead $Path),$Encoding,$true);try{while($null -ne ($line=$reader.ReadLine())){$line}}finally{$reader.Dispose()}}
function Read-SharedBytes([string]$Path){$stream=Open-SharedRead $Path;try{$copy=[IO.MemoryStream]::new();$stream.CopyTo($copy);,$copy.ToArray()}finally{$stream.Dispose()}}
