import pathlib, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
enforcement = pathlib.Path('backend/scripts/GovernorScenarios/Enforcement.ps1')
hardening = pathlib.Path('backend/scripts/GovernorScenarios/Hardening.ps1')
claims = pathlib.Path('backend/scripts/GovernorScenarios/Claims.ps1')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}: {old[:70]!r}')
    path.write_text(text.replace(old, new), encoding='utf-8')


def after(path, anchor, added):
    swap(path, anchor, anchor + added)


if arm == 'late':
    swap(enforcement, "        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n",
         "            Start-Sleep -Milliseconds 450\n        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n        Start-Sleep -Milliseconds 450\n")
    after(enforcement, "    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n", "    Start-Sleep -Seconds 16\n")
    after(enforcement, "    $edited=[Diagnostics.Stopwatch]::GetTimestamp()\n", "    Start-Sleep -Seconds 21\n")
    swap(enforcement, "    $check=if($null -ne $applied){Get-AppliedCheck $found 'cpuPriority'}\n",
         "    Start-Sleep -Seconds 8\n    $check=if($null -ne $applied){Get-AppliedCheck $found 'cpuPriority'}\n")
    after(claims, "    $paused=[Diagnostics.Stopwatch]::GetTimestamp()\n", "    Start-Sleep -Milliseconds 4100\n")
    after(claims, "    $disabled=[Diagnostics.Stopwatch]::GetTimestamp()\n", "    Start-Sleep -Milliseconds 4100\n")
    swap(claims, "    $rule.enabled=$true\n    Save-ClaimsRule $rule|Out-Null\n    $enabled=",
         "    $rule.enabled=$true\n    Save-ClaimsRule $rule|Out-Null\n    Start-Sleep -Seconds 13\n    $enabled=")
    swap(claims, "        [IO.File]::WriteAllText($go,'go')\n        $read=", "        [IO.File]::WriteAllText($go,'go')\n        Start-Sleep -Milliseconds 1000\n        $read=")
    swap(claims, "    $result=Wait-ClaimsChild $child\n    Note ($Name+' apply')", "    Start-Sleep -Seconds 2\n    $result=Wait-ClaimsChild $child\n    Note ($Name+' apply')")
    after(hardening, "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n", "    Start-Sleep -Milliseconds 3500\n")
if arm == 'fault-applyslow':
    after(policies, "    private List<string> Apply(SavedProcessRule rule, string hash, RunningProcess identity, List<(string Field, string Key)> fields)\n    {\n", "        Thread.Sleep(1030);\n")
if arm == 'fault-latesave':
    swap(enforcement, "    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n",
         "    Start-Sleep -Seconds 16\n    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n")
    after(enforcement, "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n", "    Start-Sleep -Seconds 21\n")
if arm == 'fault-enableskip':
    swap(policies, '        using var gate = rule.Enabled ? Gate() : null;\n', '        using var gate = (IDisposable?)null;\n')
if arm == 'fault-secondnowait':
    swap(policies, '        var requested = Stopwatch.GetTimestamp();\n#endif\n        using var lease = LockRules();\n',
         '        var requested = Stopwatch.GetTimestamp();\n#endif\n        using var lease = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_BYPASS_LOCK") is null ? LockRules() : null;\n')
    swap(policies, 'out var held) && held > 0) Thread.Sleep(Math.Min(held, 10000));\n',
         'out var held) && held > 0) { Thread.Sleep(Math.Min(held, 10000)); File.WriteAllText(Path.Combine(Root, "locked-pause.marker"), ""); Thread.Sleep(3000); }\n')
    swap(policies, '        if (rootLease.Moved) throw new UnauthorizedAccessException("The saved rules folder moved while it was changed.");\n        OperationFiles.Write(Path.Combine(RulesDirectory, rule.RuleId + ".json"), rule);\n',
         '        if (lease is null) while (!File.Exists(Path.Combine(Root, "locked-pause.marker"))) Thread.Sleep(20);\n        if (rootLease.Moved) throw new UnauthorizedAccessException("The saved rules folder moved while it was changed.");\n        OperationFiles.Write(Path.Combine(RulesDirectory, rule.RuleId + ".json"), rule);\n')
    swap(policies, '        lease.Dispose();\n', '        lease?.Dispose();\n')
    swap(hardening, "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n", "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second} @{ROO_INDUSTRIES_TEST_BYPASS_LOCK='1'}\n")
if arm == 'fault-rotation':
    swap(enforcement, "        $lines=foreach($path in ($log+'.1'),$log){\n",
         "        $lines=foreach($path in ($log+'.1'),$log){\n            if($try -eq 0 -and $path -eq $log){try {Move-Item -LiteralPath $log -Destination ($log+'.1') -Force;Write-Host 'ROTATED between the two reads'} catch {Write-Host ('ROTATION skipped: '+$_.Exception.Message)}}\n")
if arm == 'fault-readafter':
    swap(claims, "        $read=(Read-RecordedTimes $reading)[0]\n        Start-Sleep -Milliseconds $Milliseconds\n    } finally {& $Release $Setup.hostState $held;$released=[Diagnostics.Stopwatch]::GetTimestamp()}\n",
         "        Start-Sleep -Milliseconds $Milliseconds\n    } finally {& $Release $Setup.hostState $held;$released=[Diagnostics.Stopwatch]::GetTimestamp()}\n    $read=(Read-RecordedTimes $reading)[0]\n")
    swap(claims, "Wait-Signal $goPath 120\n$applied=", "Wait-Signal $goPath 120\nStart-Sleep -Milliseconds 1500\n$applied=")
