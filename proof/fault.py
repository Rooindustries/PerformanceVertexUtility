import pathlib, sys

arm = sys.argv[1]
policies = pathlib.Path('backend/native/Optimizer.Core/ProcessPolicies.cs')
enforcement = pathlib.Path('backend/scripts/GovernorScenarios/Enforcement.ps1')
hardening = pathlib.Path('backend/scripts/GovernorScenarios/Hardening.ps1')
claims = pathlib.Path('backend/scripts/GovernorScenarios/Claims.ps1')


def swap(path, old, new):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        sys.exit(f'{arm}: anchor not found once in {path}: {old[:60]!r}')
    path.write_text(text.replace(old, new), encoding='utf-8')


hit = '        if (_hashes.TryGetValue(key, out var hash)) return hash;\n'
counted = '        hash = OperationFiles.HashFile(path, Progress, () => _hashReads++);\n'
if arm == 'late':
    swap(enforcement, "        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n",
         "            Start-Sleep -Milliseconds 450\n        } finally {[RooIndustriesGovernorScenarioOracle]::Resume($worker.Handle)}\n        Start-Sleep -Milliseconds 450\n        $null=Wait-Field $probe 'cpuPriority' 'AboveNormal' 20\n")
    swap(enforcement, "    $second=[IO.File]::ReadAllBytes($file)\n    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 10 20)) 'The governor read the second version and paused before parsing it'\n",
         "    $second=[IO.File]::ReadAllBytes($file)\n    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 10 20)) 'The governor read the second version and paused before parsing it'\n    Start-Sleep -Seconds 3\n")
    swap(enforcement, "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n",
         "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n    Start-Sleep -Seconds 3\n")
    swap(enforcement, "    $check=if($null -ne $applied){Get-AppliedCheck $found 'cpuPriority'}\n",
         "    Start-Sleep -Seconds 8\n    $check=if($null -ne $applied){Get-AppliedCheck $found 'cpuPriority'}\n")
    swap(claims, "    $clock=[Diagnostics.Stopwatch]::StartNew()\n    Core 'policy-pause' @{paused=$true}|Out-Null\n",
         "    $clock=[Diagnostics.Stopwatch]::StartNew()\n    Start-Sleep -Milliseconds 4100\n    Core 'policy-pause' @{paused=$true}|Out-Null\n")
    swap(claims, "    $clock.Restart()\n    Save-ClaimsRule $rule|Out-Null\n    $disableMs=$clock.ElapsedMilliseconds\n",
         "    $clock.Restart()\n    Start-Sleep -Milliseconds 4100\n    Save-ClaimsRule $rule|Out-Null\n    $disableMs=$clock.ElapsedMilliseconds\n")
if arm == 'late':
    swap(hardening, "    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n", "    Start-Sleep -Milliseconds 3500\n    $secondCall=Invoke-HostLater 'rule-save' @{rule=$second}\n")
if arm == 'fault-secondnowait':
    swap(policies, '        using var lease = LockRules();\n#if GOVERNOR_TEST_HOOKS\n        if (int.TryParse(Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_LOCKED_PAUSE_MS")',
         '        using var lease = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_LOCKED_PAUSE_MS") is null ? null : LockRules();\n#if GOVERNOR_TEST_HOOKS\n        if (int.TryParse(Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_LOCKED_PAUSE_MS")')
if arm == 'fault-cache':
    swap(policies, hit, '        _hashes.Clear();\n' + hit)
if arm == 'fault-reread':
    swap(policies, hit, '        if (_hashes.TryGetValue(key, out var hash)) { OperationFiles.HashFile(path, Progress, () => _hashReads++); return hash; }\n')
if arm == 'fault-reread-latency':
    swap(policies, hit, '        if (_hashes.TryGetValue(key, out var hash)) { OperationFiles.HashFile(path, Progress, () => _hashReads++); return hash; }\n')
    swap(enforcement, "    Assert ($counts.hashAttempts -eq 3 -and $counts.hashReads -eq 1) 'A pinned 1.5 GB executable is read once and every start is checked against that hash'\n", '')
if arm == 'fault-latecheck':
    swap(policies, '                Progress();\n                var gate = GetGate(running);\n',
         '                Progress();\n                if (_launches.TryGetValue(Key(running), out var launch) && launch.Check == _check) continue;\n                var gate = GetGate(running);\n')
if arm == 'fault-deniedcount':
    swap(policies, counted, '        _hashReads++;\n        hash = OperationFiles.HashFile(path, Progress);\n')
if arm == 'fault-latesave':
    swap(enforcement, "    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n",
         "    Start-Sleep -Seconds 16\n    $rule.controls.cpuPriority='Idle'\n    Save-Rule $rule|Out-Null\n")
    swap(enforcement, "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n",
         "    Assert ($null -ne (Wait-Until {-not (Test-Path -LiteralPath $pause)} 5 20)) 'The governor is inside a check that read the rule with that write time'\n    Start-Sleep -Seconds 21\n")
if arm == 'fault-pausegate':
    swap(policies, '        using var gate = paused ? null : Gate();\n', '        using var gate = Gate();\n')
if arm == 'fault-disablegate':
    swap(policies, '        using var gate = rule.Enabled ? Gate() : null;\n', '        using var gate = Gate();\n')
if arm == 'fault-enableskip':
    swap(policies, '        using var gate = rule.Enabled ? Gate() : null;\n', '        using var gate = (IDisposable?)null;\n')
