param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\Harness.Common.ps1'))
$nonce=Initialize-HarnessInvocation 'tour-preflight' $OutRoot
Ensure-HarnessOutputDirectory $OutRoot
$failure=$null
try{
 Add-Type -AssemblyName System.Drawing,System.Windows.Forms
 Add-Type -Path (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Tour\TourCapture.cs')) -ReferencedAssemblies System.Drawing,System.Windows.Forms,Accessibility
 [RooIndustriesTour.Desktop]::SetProcessDPIAware()|Out-Null
 $area=[Windows.Forms.Screen]::PrimaryScreen.WorkingArea;$ffmpeg=Get-Command ffmpeg -ErrorAction SilentlyContinue
 $receipt=@{status='pass';sessionId=(Get-Process -Id $PID).SessionId;workArea=$area.ToString();width=$area.Width;height=$area.Height;ffmpeg=if($ffmpeg){$ffmpeg.Source}else{$null};nativeCaptureCompiled=$true}
}catch{$failure=$_}
Invoke-HarnessFinish $failure @({param($f) if((Complete-HarnessInvocation $(if($f){'fail'}else{'pass'}) -Cleanup) -ne 'pass' -and -not$f){throw 'The harness invocation completed as fail.'}},{param($f) if(-not$f){Write-HarnessResult $OutRoot 'receipt.json' $receipt|Out-Null}})
