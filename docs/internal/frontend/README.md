# Performance Vertex Utility WinUI frontend

The Windows desktop app uses WinUI 3. System changes run through the existing
backend review, apply, and restore operations.

## Build and verify

On Windows, from the repository root:

```powershell
./tools/scripts/Test-Frontend.ps1 -DotNetPath "$env:USERPROFILE/.dotnet/dotnet.exe"
```

This runs the physical-memory display regressions and builds the backend helper
and WinUI app. It does not launch the app or change system settings.
`tools/scripts/Build-Frontend.ps1` remains available for builds alone.

With the app closed, these open a built app in the signed-in desktop. Both need
a disposable test machine and refuse to start on any other. The first checks the
menu, tabs, Home and page edges. It also changes real settings: it applies and
undoes two graphics settings in the Windows review, and sets one memory integrity
value in the registry, then puts the old values back. Run it elevated. With
`-Part moves`, `-Part edges` or `-Part layout` it changes no settings. It makes
the CPU read fail by adding a line to `BackgroundPlacement.Common.ps1`, and puts
the file back. The second checks the columns inside each page and applies
nothing:

```powershell
./tools/validation/AppSweepUi/Test-NavigationUi.ps1 -App <path to the built .exe>
./tools/validation/AppSweepUi/Invoke-PagesUi.ps1 -App <path to the built .exe>
```

`Test-RowAlignment.ps1` checks that the rows on Games and Undo share their
columns. It starts and undoes a boost on its own test programs, so build the
helper together with its session program first:

```powershell
./backend/scripts/Build-OptimizerHost.ps1
./tools/validation/AppSweepUi/Test-RowAlignment.ps1 -App <path to the built .exe> -OutRoot <folder for results>
```

## Interface

- **Home:** opens the FPS preset for review, shows your hardware and any running game, and links to the next steps.
- **Games:** separate Boost a game, Running apps, and Background limits tabs.
- **Clean up:** Apps, Leftovers, and Startup & services tabs. Leftovers and Startup & services show with advanced options.
- **Hardware > Graphics:** your hardware and where to get the newest graphics driver. The NVIDIA profiles section is hidden (`x:Load="False"`) until Profile Inspector ships with the installer.
- **Hardware > Memory:** physical RAM use, largest processes, and diagnostic tools.
- **Hardware > BIOS (experimental):** BIOS settings you can review and change.
- **Hardware > Timer & cache:** timer and shader-cache actions, with expandable performance readings. Shows with advanced options.
- **Tools:** official tool names, logos, search, and categories.
- **Undo:** saved settings and operation history.
- **Settings:** appearance and app information.

Navigation and app-owned icons use the packaged SVG files in `Assets/Icons`.
Third-party tools retain their official logo assets. Blue and gold accents use
shared flat surfaces and spacing. The navigation collapses on smaller windows;
`AdaptivePanel` reflows cards and controls to fit their available width.

Game setup reveals its settings after a launcher is selected. Its CPU cores are
an All cores checkbox plus one checkbox per core, numbered from 1; cores the
launcher can't use are disabled, and Review lists cores by number, never as a
mask. Review then Start is the approval: the review says when other apps the
launcher opens get the same cores, disk priority or memory priority. Saved
process rules are expandable. Each action keeps its existing backend command
and review requirements. Changing a selection invalidates its review.
The Games tab offers Competitive, Balanced and Streaming launch presets. Picking
one fills the priority settings, leaves omitted settings on Keep current, and
keeps the chosen CPU cores. Any priority edit shows Custom. Any priority or core
edit requires a new review. Review names the selected preset. Saved launch
settings keep the reviewed values and show a preset name when those priorities
match the catalog; their saved format and restore behavior stay the same.
The Games and Running apps tabs refresh live status every 2 seconds only while the
app window is in front. Behind another window or minimized they start no reads,
and a read already running when the window goes behind starts no follow-on
helper; when the window comes back they read once, then resume.

Physical RAM use is calculated from total physical capacity and available bytes.
Missing or inconsistent readings display as unavailable. Reserved memory is
not used as physical RAM usage.

## Runtime

`ROO_INDUSTRIES_BACKEND_ROOT` selects the backend repository or packaged root.
`LiveDataService` reads local inventory and hardware data. Catalogs and some
feature metadata still use `SampleDataService`; they are not live measurements.
Local preferences and recovery data use the root selected by
`BrandCompatibility.LocalDataRoot`, including existing legacy installations.
