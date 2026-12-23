# Windows settings

The app combines source controls from O&O ShutUp10, Chris Titus Tech
WinUtil, Gaming toggles and WPD into a shared catalog. The current development
catalog contains 1,026 setting resources and 1,255 presets derived from 632
version/control records. These are catalog counts, not a claim that every
upstream action or visible Windows effect has been verified.

`backend/catalogs/sources/` retains the pinned source facts. Run
`python3 tools/catalogs/compile_windows_tweaks.py` to rebuild the catalog and
`windows-tweak-coverage.json`. The coverage file retains unresolved effects,
refresh requirements, Windows applicability and guided actions. Source bundles use the same setting IDs. Deliberate differences from upstream
behavior are recorded on their coverage entries.

The shared engine handles typed registry values, individual fields in a common
value, services, scheduled tasks, managed firewall rules, hibernation, Windows
features, network adapter controls, DNS configuration, system mitigations and
other named Windows controls. Unsupported or unavailable targets report their
actual detection error. Native execution verification varies by adapter; see
below. Unknown value meanings remain advanced settings.

Every setting declares its Windows build range, editions, exact scope, options
and refresh requirement. Some controls also require installed Office or a
specific available device. Device selections resolve to concrete reviewed
targets; missing primary-network evidence cannot become an all-adapter change.
Detection reports observed configuration. It does not establish that a policy
has taken effect in a running app or improved gaming performance.

`backend/catalogs/windows-policy-editions.json` records Microsoft's registry-policy
edition limits. The compiler applies them after combining all sources, so a
wildcard from another source cannot bypass a limit. The legacy harness
(`LeanClientOptimizer.ps1`) skips the same values on the same editions. Home, Pro, Windows 10 S and Windows 11 SE editions no
longer offer **Consumer suggestions and promotions: Blocked** or **Windows spotlight**
turned off, or Windows diagnostic data **Off** (value 0).
Enterprise, Education, IoT Enterprise and Server retain them. A limit can name one
value: Microsoft documents that diagnostic data 0 counts as 1 on other editions,
so both diagnostic data settings also offer **Required diagnostic data** (value 1)
on every edition, listed right after the value it replaces and marked with `replaces`.
A limit can instead name the Windows setting that does the same job where the policy
is ignored, with its own values and editions (`equivalentChoice.changes` and
`equivalentChoice.editions`). The policy and that choice must split every edition
between them. On Home, Pro, Windows 10 S and Windows 11 SE, **Windows tips** offers
**Off for this user**: it turns off this user's own **Get tips and suggestions when
using Windows** switch by setting `SubscribedContent-338389Enabled` and
`SoftLandingEnabled` under `HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager`
to 0. The review lists each of the two values for this user, and Undo restores each
one exactly. A choice like this brings its own **Use Windows default** on the same
editions: it removes the policy and puts this user's two values back the way a new
user profile has them, so switching the row off turns tips back on even when they
were turned off in Windows Settings rather than by the app. A new profile on Windows
11 25H2 keeps `SoftLandingEnabled` at 1 and has no `SubscribedContent-338389Enabled`,
so Use Windows default writes the first back to 1 and removes the second
(`windowsDefault` and `windowsDefaultEvidence` in the policy file; `check_windows_tweaks.py`
fails while the reset deletes a value listed there). Values left at 1 read as
**Windows default**. Where a choice and
its replacement split the editions, the row lists only the one this PC can use, so a
row shows a single **Use Windows default**. When a row's starting choice doesn't apply to this PC, its switch starts
on the choice that replaces it, so on Home and Pro it turns on Required diagnostic data
or turns tips off for this user. Rows without a replacement
keep their starting choice. **Remove this override** remains available, including when the
limited value was set before this catalog update. An unsupported choice is
excluded from the applicable current choices; its raw registry value remains in
the observations when a choice this PC can use writes the same value. Values only
unsupported choices write, such as this user's tips switches on Enterprise, are
left out of the row's reading on that PC. When removing an override is the only choice left for this PC
and nothing is set, the Windows settings page shows the row as
**Not available here**, without Retry, and hides it in simple mode.

Feature update deferral (`DeferFeatureUpdates` and `DeferFeatureUpdatesPeriodInDays`)
and the target version (`TargetReleaseVersion`) are Windows Update client policies.
Microsoft offers those only on Pro, Education, Enterprise and IoT Enterprise, and the
Update CSP lists the same editions from build 14393 for the deferral and build 17134
for the target version, Windows 11 included. Home, Windows 10 S and Windows 11 SE,
and older builds, show these rows as **Not available here**; Server keeps them. A
policy's `minimumBuild` raises each gate of the limited choice to that build. So the
**Gaming toggles · Windows Update · disabled** preset skips those three settings where
Windows ignores them.

The lock screen policy is listed under `unlimited` with its reference: the CSP lists
Pro with no edition note, so every edition keeps it. Third-party spotlight
suggestions keep their existing availability; Microsoft's current reference lists Pro.
Every limited policy names either its `equivalentChoice` or, in `noEquivalent`, why
none exists. `knownEditions` is the list of Windows edition IDs that
`check_windows_tweaks.py` and the native edition checks test every policy against.

Edition gates match exact edition IDs, `*` for every edition, or a trailing `*`
for a family, such as `Enterprise*` or `Server*`. This keeps evaluation, LTSC,
multi-session and Azure variants in their supported families. Pro Education is
part of the Pro family and does not match `Education*`.

Location-aware search and driver exclusion keep their existing availability.
Their Microsoft references describe MDM CSP editions without establishing an
edition limit for the registry policy. The same file records these two explicit
exceptions to the catalog's overlapping-edition-gate check.

`backend/catalogs/windows-default-values.json` lists values that stock Windows
keeps itself, with Microsoft's documented default and a read from the test PC.
Deleting one of these would leave the PC unlike stock Windows, so the compiler
turns a source choice that deletes it into **Windows default**, which writes
Windows' own value back. The choice keeps its ID, so saved choices and profiles
that picked Use Windows default still resolve, and Undo restores whatever the
value was before. Today this covers **Automatic Driver Updates: value** in
Windows' default policy store, which Windows keeps at 0 (driver updates
allowed). `check_windows_tweaks.py` fails while any choice deletes a listed value.

`backend/catalogs/windows-value-types.json` lists values Windows keeps as text or
binary, with Microsoft's reference and a read from the test PC: the keyboard
repeat delay, mouse acceleration speed and thresholds, the Sticky Keys flags as
REG_SZ, and USB, HID and USB storage selective suspend as REG_BINARY. Some sources
write these as DWORD numbers. The compiler writes each number in the type Windows
keeps, such as REG_SZ `"0"` or REG_BINARY `00`, so Windows reads it the same way.
When that makes a choice write exactly what another choice of the row writes, the
converted choice keeps its ID with `sameAs` naming its twin: the app lists only
the twin and shows a saved pick of the hidden choice as the twin, and presets pick
the twin. Saved choices and profiles from before keep working, and Undo puts back
the exact earlier type and data, including a number an older version wrote.
`check_windows_tweaks.py` fails while a choice writes a listed value in another
type, and the read walk fails while a choice writes a different type than the one
recorded from Windows in `tools/validation/TweakReads/known-states.json`.

## One setting, shared ownership

The planner resolves registry handles to their native key identity, with the
value name matched without case sensitivity. Two controls targeting the same
resource and value become one write. Conflicting values are rejected. User and
machine targets remain separate. Registry views merge only when Windows resolves
them to the same native key.

A profile contains selections such as `explorer.file-extensions = show`. Multiple
profiles can request the same value. Removing one profile keeps the shared value
until the last owner releases it. The first original value, its type and bytes,
and originally missing keys remain available throughout that ownership period.
An already matching value does not get written again or replace the original
snapshot. External drift blocks changes to that affected setting; unrelated
profiles can still be restored.

## Commands

Build the native helper:

```powershell
./backend/scripts/Build-OptimizerHost.ps1 -DotNetPath "$env:USERPROFILE/.dotnet/dotnet.exe"
```

Read the catalog and current Windows configuration:

```powershell
./backend/scripts/Invoke-WindowsTweaks.ps1 -Action Catalog
./backend/scripts/Invoke-WindowsTweaks.ps1 -Action Status
```

A selections file is an array of exact setting and option IDs:

```json
[
  { "settingId": "explorer.file-extensions", "optionId": "show" },
  { "settingId": "explorer.hidden-files", "optionId": "show" }
]
```

Create a new preview file, inspect it, then apply its exact SHA-256:

```powershell
./backend/scripts/Invoke-WindowsTweaks.ps1 -Action Preview -ProfileId my-explorer `
  -SelectionsPath ./selection.json -OutputPath ./review.json

./backend/scripts/Invoke-WindowsTweaks.ps1 -Action Apply -PreviewPath ./review.json `
  -ReviewHash (Get-FileHash ./review.json -Algorithm SHA256).Hash -ConfirmApply
```

`-PresetId explorer-details` can replace `-SelectionsPath`. The original presets `privacy-basics` and `activity-history-off` remain available. Generated source presets are included only when every required setting effect has an executor. Presets are named
selections of the same controls, with no separate execution bodies.

Strict source presets mark edition-limited choices in `optionalSelections`: they
skip them on Home, Pro, Windows 10 S and Windows 11 SE and report them in `skipped`.
Their other choices remain required, and a read failure still refuses the preset.
Edition-limited choices also remain required when the edition supports them. Presets already marked
`availableOnly` keep their existing filtering. A preset with no available choices
is refused without changing an existing profile. Saved choices can retain an
unavailable selection for another edition, but cannot apply it here. Existing
applied profiles can still be restored after the catalog changes.

When editing an applied profile, unavailable old choices do not block its other
changes. The review shows the restoration of their original values alongside
the new changes, and approval is still required. Unavailable choices stay saved
for later. Reviewing only unavailable choices saves them without changing the
active profile; restoring that profile remains a separate action.
Only catalog build, edition and expiry limits can make an existing choice
unavailable during an edit. Read errors, pending reads, restarts, remote sessions
and device or product requirements keep it in the plan with its saved original.
The engine must check those requirements again before applying the edit.
If an old choice needs restoring but its target cannot be read, the edit keeps
its backup and offers to save choices only. Unreadable controls, including
permission errors, unavailable providers and unfinished service transitions,
also stop an explicit restore. A confirmed missing or changed target can be
released without touching it so the rest of the profile can be restored.
A renamed catalog option keeps its old backup and allows
saving choices until the user restores that profile.

To restore a profile, create another selections file containing `[]`, preview it
with the same `ProfileId`, then use `-Action Restore` with that review's hash.
Restore requires an empty selection, preserves other active owners, and removes
only the originally absent keys that are still empty and have unchanged
permissions. Retained keys are reported in `notices`. It does not restart
Explorer or force a sign-out.

The capability ID is `system-optimizations.windows-settings`. Its router accepts
`-RequestPath` using the native host request fields:

```json
{
  "schemaVersion": 1,
  "repoRoot": "C:\\RooIndustriesOptimizationSuite",
  "profileId": "my-explorer",
  "presetId": "explorer-details",
  "outputPath": "C:\\RooIndustriesOperations\\review.json"
}
```

For apply/restore, use `previewPath`, `reviewHash`, and `confirm: true` instead of
selection fields, and also supply the router's `-ConfirmApply`. The wrapper binds
the request to its own backend root. The native actions include `tweak-catalog`, `tweak-status`, `tweak-preview`,
`tweak-apply`, `tweak-restore`, `tweak-recovery`, and `tweak-recover`.
`acceptDataLoss: true` (or `-AcceptDataLoss` on the direct wrapper) is additionally
required when the reviewed choices can delete Recall snapshots.

Apply returns `state`, `changed`, `replayed`, and `restorable`. `changed` counts
setting changes, not an ownership-only update. A replay returns the current state
without reapplying an old profile that may already have been restored. Older
reviews outside the retained receipt history are rejected as stale.

## Native recovery

Registry changes and their recovery receipt commit together in a Windows
registry transaction. The receipt is stored at
`HKLM\Software\RooIndustriesOptimizationSuite\Tweaks\<user SID>`, value
`State`. This store requires an administrator token, including for per-user
preferences. The PC, Windows user, store identity, catalog, review hash and
state revision bind each operation.

Non-registry changes use a durable `Pending` journal. Each attempted native
write is recorded before execution and read back afterward. Failure restores
completed changes in reverse order. An external change or failed restoration
retains the journal for recovery instead of reporting success. Registry changes
are committed only after the native phase succeeds. `tweak-recovery` reads the
receipt; `tweak-recover` requires confirmation and its exact pending hash.

Windows feature changes can require a restart. An accepted pending target is
reported separately from a completed change. The journal remains until a fresh
read after restart shows each changed feature's final state. Pending servicing
blocks another feature change or restoration. No automatic restart occurs.
When Windows undid a change during the restart, the check releases that
feature's ownership, keeps the rest of the profile, closes the journal and
adds a notice. A feature Windows no longer lists is released only when a
direct DISM check confirms it is absent or superseded. A partially installed
changed feature keeps the journal and every claim until servicing finishes.
An unrelated partially installed feature does not block normal reads or applies.
A feature in a state this app didn't set, or a restore Windows undid, keeps
the journal and names the feature so the user can set it in Turn Windows
features on or off and check again.

Hibernation uses `powercfg` and captures actual file mode plus five raw power
registry values, including their absence. Hibernation and Fast Startup share
one native resource with separate field ownership. Restoring one profile
preserves another profile's Fast Startup choice. Full hibernation requires S4
support; an unreproducible full-file size fails review before mutation.
Restoration covers configuration, not the contents of an earlier hibernation
image. Full/reduced modes need space for the Windows-managed file.

The file fixture uses the same planner, composition and ownership contract. It
does not change production Windows settings. Create it with `-Action
CreateFixture -FixturePath <new-file> -ConfirmApply`. Fixture reviews cannot
cross into the native Windows store.

## Executed verification

On the 9070XT, Windows build 26200 Professional:

- The approved native registry fixture passed 13 checks for apply, exact
  type/byte restoration, shared ownership, stale review, retries and rollback.
- The approved service/task/firewall/HKLM fixture passed 17 checks, including
  partial failure, interruption recovery and cleanup.
- The approved hibernation round trip exercised full and reduced modes and
  restored the original disabled state and five registry values. The app's
  profile apply/restore path then passed five native checks. No sleep,
  hibernation or restart was invoked; the temporary hibernation file was removed.
- Native temporary files verified exact permission/ownership restore (12 checks),
  hosts content and metadata recovery (6), and absent/existing download blockers (7).
- Native timer checks covered acquisition, release and lost-worker detection (6).
  A separate SSH session proved the worker survived its exited parent and session.
  The approved sign-in task test passed 6 checks for registration, real helper
  acquisition, stop, exact task removal and cleanup.
- Ultimate Performance passed 8 temporary-plan checks, including external selection
  preservation and returning to the captured prior plan from the explicit Off choice.
- The current settings fixture suite passed 136 checks. Public routes, AppX account
  scope, installed-app identity and the disposable bulk-removal queue also passed.
  Native restore-point enumeration succeeded; no new system restore point was created.

The current file-fixture suite also covers ownership composition, field drift,
device selection, missing inputs, dependencies and pending servicing. Run:

```powershell
./backend/scripts/Test-Tweaks.ps1 -DotNetPath "$env:USERPROFILE/.dotnet/dotnet.exe"
```

The separately approved native fixture switches are `--registry-fixture`,
`--controls-fixture`, `--power-fixture`, `--windows-default-fixture` and
`--windows-types-fixture` on
`tools/validation/Tweaks/Tweaks.csproj`. They refuse unexpected baseline state
and clean only their owned test resources. They are not part of the ordinary
file-fixture run. `--feature-restart-fixture` is: it drives the real recovery
store in a disposable current-user key with simulated Windows feature states,
so no feature changes and no restart happens. `--windows-default-fixture` copies
each value in `backend/catalogs/windows-default-values.json` into a disposable
current-user key and runs its real catalog row through apply, readback and Undo.
`--windows-types-fixture` does the same for `windows-value-types.json`, with USB
devices that hold binary, nothing or an older DWORD, and checks each choice writes
Windows' type and Undo puts back the exact earlier type and data. The desktop
suite's `--type-twins <repo>` loads an older app's number choice through the app
and checks it shows and writes as its text twin, and `--review-labels <repo>`
checks the words each review and undo line shows.

Catalog contracts and negative controls run with:

```sh
python3 tools/catalogs/compile_windows_tweaks.py --check
python3 tools/validation/check_baseline.py --contracts-only
```

## Integrated actions and limits

Windows settings includes search, categories, source filters, reusable profiles,
presets, before/after review, apply, restore and interruption recovery. Every
setting remains visible and selectable. Each row separates the current reading
from the proposed change. A value Windows itself sets, such as automatic DNS or
the built-in encrypted DNS entries, reads as Windows default. A per-device setting
whose devices hold different values reads as Varies by device, and an adapter
setting that is on for only some protocols names them, such as On for IPv4 and IPv6.
A choice imported from another tool is named in words, never by that tool's internal
apply or source-default step, and the catalog compiler refuses one that would be.
Defender sample submission reads as Windows default, Never send samples, Always ask
before sending or Send all samples automatically. Defender and exploit protection rows
are named for what they do, and each exploit protection row's details say where Windows
Security shows the same setting, if it does.
With advanced options off, a row's title says what its switch does, such as Turn off
Windows SmartScreen, and text beside the switch appears only when something needs
attention. A category with nothing to show is left out, and the list follows the titles
it shows. Turning advanced options off clears the source and group filters. The review
names the protections its picks turn off. Advanced options show the setting's plain name with a list of its values.
Choose a value, then turn on the row's switch to select that action for review;
turning it back off clears that selection. Before another choice is selected, a row
reads on when Windows has its starting choice, or any of its choices if the row has
a Windows default choice, and the choice beside the switch is the one Windows has.
Turning that row off selects the Windows default for review, or the other value of
a two-value row without one; it does not restore a backup. The row keeps its title
once that is applied, and its switch selects the same choice again. Rows without a Windows
default choice, such as service startup, read on only for their starting choice or
a selected choice Windows already has, because one of their values always matches.
Use Windows default explicitly removes the local override, and another policy may
still control the setting. Where Windows keeps the value
itself, Windows default writes Windows' value instead. Choices for missing components
are saved separately from applied Windows profiles and do not create a recovery
backup. They require a new review before Windows applies them. Backups & history reads
the actual recovery state. An empty list does not become a sample backup.

The section list separates Gaming, Network, Debloat, Apps, Privacy, Windows,
Updates, Devices, Security, and Services. All settings provides a combined search.
Selections and reviewed changes survive switching sections. Network opens first
and describes each preference's purpose, scope and material effects. Registry
paths and native command details stay in the internal review and recovery data.
Debloat links to the existing reviewed app-removal flow.

Section membership and network copy are generated without changing executor
identities or values:

```sh
python3 tools/catalogs/compile_tweak_presentation.py --check
```

The Apps tab in Clean up connects Widgets, Copilot, Edge and OneDrive to the existing
installed-app removal queue. Each remover and subsequent leftover cleanup has
its own review. The other-account option inventories exact installed AppX
registrations by SID; removal does not claim to deprovision future accounts.
WPD custom switches import registry, policy, service and task definitions into
the shared catalog. Importing alone applies nothing.

File ownership review captures one selected file or folder's identity, owner and
DACL. Hosts changes keep a marked block and preserve outside content and metadata;
a known interrupted write can be recovered from the durable journal. Razer and
Logitech download restrictions can create an absent folder, but restore removes
an owned folder only if it remains unchanged and empty.

The timer control owns a separate 0.5 ms request worker; its sign-in option uses
a current-user task. This replaces the gaming toggles' system boot task with an interactive
session lifetime. The control reports the worker's request, not a measured game
benefit or proof that every process uses that interval. Ultimate Performance uses
an owned clone and restores the captured original selection, preserving external
changes and other plans.

Restore-point creation verifies a new Windows sequence and description, including
completion. Enumeration can lag behind completion, so verification polls for the
exact requested point and retains a retryable journal if it has not appeared.
A successful API return alone is insufficient. The optional creation
frequency override uses the same settings recovery engine. Recall snapshot
deletion opens Windows Privacy settings and guides the Windows-owned deletion
flow; opening the page is not reported as deletion success.

Source behavior is normalized where exact-state recovery is more appropriate:
restore preserves unrelated policy values and context menus; FTH changes preserve
learned history; Explorer folder-template changes preserve saved folder views;
WPD Group Policy controls write their documented policy values without claiming
to edit the Local Group Policy database. Edge encrypted DNS is an explicit setting,
not an automatic side effect of changing another Edge policy. Windows dialogs
handle BitLocker, Disk Cleanup and separately requested folder-view resets.

The Windows validation includes reversible tests for documentation-address DoH
entries, disconnected Wi-Fi settings, boot overrides, NTFS, Teredo, reserved
storage, an inactive firewall profile, SysMain and memory compression, ASLR,
TelnetClient and hibernation. Configuration readback and exact restoration are
checked separately. A real restore point was created, verified, replayed without
duplication, and removed while retaining existing points. System mitigation writes
capture raw registry values and change only selected fields; the layout is pinned
to inspected Windows binaries and is not a public mitigation registry ABI.
The sign-in task was created, explicitly run and removed in the approved fixture.
No reboot or actual sign-in cycle was performed.

The choice and preset matrices run every catalog entry through apply, replay,
shared ownership and restore using isolated files. They prove transaction behavior,
not the performance benefit or consumer effect of every Windows policy.

Windows UI state checks use the real view model with an isolated file transaction:

```powershell
dotnet run --project tools/validation/WindowsTweaksUi/WindowsTweaksUi.csproj -c Release -- .
```

The Windows Tweaks read walk runs every catalog row through the real detection and
row labels with recorded Windows states, on Linux and in `check_baseline.py`:

```sh
dotnet run --project tools/validation/TweakReads/TweakReads.csproj -c Release -p:EnableWindowsTargeting=true -- .
```

Each row is read with its value absent, with every Windows read recorded in
`tools/validation/TweakReads/known-states.json`, again with the registry keys the
test PC didn't have (`missingKeys`), and after each choice's planned writes from
both, as Home, Pro and Enterprise, and on any other build or edition a choice is
gated to. A state that shows Couldn't check, Custom value or Not read, a choice that
reads as another choice, or a choice the app refuses to plan from a state that reads
fine and offers it, fails unless
`tools/validation/TweakReads/allowlist.json` names that row and state with its cause.
An allowlisted state that now reads correctly fails until its entry is removed.
A choice Windows allows only after another setting, such as memory compression
after SysMain is enabled, is listed under `dependencies` and walked after that
setting's choice. It fails if the app still refuses it there or it reads wrong, and
its entry fails once the app no longer refuses it. `check_baseline.py` stops the walk
and fails if it hasn't finished within 600 seconds; `TWEAK_READS_TIMEOUT` sets a
different limit.

The native fixture modes change system configuration and require approval of their
exact test scopes. The catalog matrices and UI state checks do not change Windows settings.
