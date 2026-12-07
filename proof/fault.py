import pathlib, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
checks = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicyChecks.cs')
enforcement = pathlib.Path('backend/scripts/GovernorScenarios/Enforcement.ps1')
hardening = pathlib.Path('backend/scripts/GovernorScenarios/Hardening.ps1')
claims = pathlib.Path('backend/scripts/GovernorScenarios/Claims.ps1')
old = arm.endswith('-old')


def swap(path, old_text, new_text):
    text = path.read_text(encoding='utf-8')
    if text.count(old_text) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}: {old_text[:70]!r}')
    path.write_text(text.replace(old_text, new_text), encoding='utf-8')


def after(path, anchor, added):
    swap(path, anchor, anchor + added)


def before(path, anchor, added):
    swap(path, anchor, added + anchor)


if arm == 'late':
    swap(enforcement, "        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n",
         "            Start-Sleep -Milliseconds 450\n        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n        Start-Sleep -Milliseconds 450\n")
    after(enforcement, "    $published=Resume-GovernorPause $pause\n", "    Start-Sleep -Seconds 16\n")
    after(enforcement, "    $edited=Resume-GovernorPause $pause\n", "    Start-Sleep -Seconds 21\n")
    before(enforcement, "    $check=if($null -ne $applied){Get-AppliedCheck $found 'cpuPriority'}\n", "    Start-Sleep -Seconds 8\n")
    after(claims, "    $paused=[Diagnostics.Stopwatch]::GetTimestamp()\n", "    Start-Sleep -Milliseconds 4100\n")
    after(claims, "    $disabled=[Diagnostics.Stopwatch]::GetTimestamp()\n", "    Start-Sleep -Milliseconds 4100\n")
    after(claims, "    $rule.enabled=$true\n    Save-ClaimsRule $rule|Out-Null\n", "    Start-Sleep -Seconds 13\n")
    after(claims, "        $null=Wait-Until {(Test-Path -LiteralPath $blocked) -or $child.process.HasExited} 120 20\n", "        Start-Sleep -Milliseconds 1000\n")
    before(claims, "    $result=Wait-ClaimsChild $child\n    $met=", "    Start-Sleep -Seconds 2\n")
    after(hardening, "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n", "    Start-Sleep -Milliseconds 3500\n")

if arm in ('a-head', 'a-old'):
    after(claims, "$mutex.ReleaseMutex()\n", "Start-Sleep -Milliseconds 500\n")
    after(policies, "        lease.Dispose();\n", "        Thread.Sleep(1000);\n")
    after(policies, '        if (rootLease.Moved) throw new UnauthorizedAccessException("The saved rules folder moved while it was changed.");\n        OperationFiles.Write(Path.Combine(RulesDirectory, rule.RuleId + ".json"), rule);\n',
          '        if (File.Exists(Path.Combine(Root, "publish-lag.request"))) { File.Delete(Path.Combine(Root, "publish-lag.request")); Thread.Sleep(16000); }\n')
    before(enforcement, "    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n", "    [IO.File]::WriteAllText((Join-Path $script:policyRoot 'publish-lag.request'),'')\n")
    after(enforcement, "    Save-Rule $rule|Out-Null\n    [IO.File]::SetLastWriteTimeUtc($file,$stamp)\n", "    Start-Sleep -Seconds 21\n")
    after(checks, 'long started, List<string> applied)\n    {\n' if old else 'long started, List<string> applied, long finished)\n    {\n', '        Thread.Sleep(900);\n')
    if not old:
        after(claims, "function global:Open-ClaimsHostState {\n", "    if($args[0] -like '*\\host.json'){Start-Sleep -Milliseconds 550}\n")

if arm == 'b-apply':
    after(policies, "    private List<string> Apply(SavedProcessRule rule, string hash, RunningProcess identity, List<(string Field, string Key)> fields)\n    {\n", "        Thread.Sleep(1030);\n")

if arm == 'b-edit':
    before(enforcement, "    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n", "    Start-Sleep -Seconds 27\n")
    after(enforcement, "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n", "    Start-Sleep -Seconds 27\n")

if arm == 'b-gate':
    swap(policies, '        using var gate = rule.Enabled ? Gate() : null;\n',
         '        using var gate = (IDisposable?)null;\n        if (rule.Enabled) Thread.Sleep(13000);\n')

if arm == 'b-lock':
    swap(policies, '        TestRulesRefused = TestRulesAcquired = TestGateAcquired = 0;\n#endif\n        using var lease = LockRules();\n',
         '        TestRulesRefused = TestRulesAcquired = TestGateAcquired = 0;\n#endif\n        using var lease = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_BYPASS_LOCK") is null ? LockRules() : null;\n        if (lease is null) Thread.Sleep(8000);\n')
    swap(policies, '        lease.Dispose();\n', '        lease?.Dispose();\n')
    swap(hardening, "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n", "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second} @{ROO_INDUSTRIES_TEST_BYPASS_LOCK='1'}\n")

if arm == 'b-read':
    swap(claims, "        $null=Wait-Until {(Test-Path -LiteralPath $blocked) -or $child.process.HasExited} 120 20\n", "        Start-Sleep -Milliseconds 300\n")
    swap(claims, "Wait-Signal $goPath 120\n$applied=", "Wait-Signal $goPath 120\nStart-Sleep -Milliseconds 1500\n$applied=")
