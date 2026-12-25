# SCEWIN acquisition

Verified 2026-09-20 and 2026-12-24. This investigation downloaded and unpacked vendor archives on Linux. It did not execute SCEWIN, install its drivers, change firmware, or restart Windows.

## Working source

The official [MSI Center download](https://download.msi.com/uti_exe/desktop/MSI-Center.zip) contains SCEWIN and its matching drivers. The request redirects to `download-2.msi.com`. MSI replaces the file at this address: it was MSI Center **2.0.74.0** (584,849,764 bytes) in September and **2.0.78.0** (595,884,420 bytes) since 2026-12-22. MSI presents Center on its [product page](https://www.msi.com/Landing/MSI-Center). Acquisition can download this archive and extract the required files without installing MSI Center.

The names below are from 2.0.74.0. In 2.0.78.0 the order is the same, with `Engine Lib_3.0.0.77.exe`. The extraction chain is:

| Container | Selected child |
| --- | --- |
| `MSI-Center.zip` | `MSI Center_2.0.74.0.exe` |
| Center Inno installer | `app/c54a62653fbb4312b004df3acb7283a3.appxbundle` |
| Appx bundle | `MSI%20Center_2.0.74.0_x64.appx` |
| x64 Appx | `DCv2/Package/MSI%20Center%20SDK.exe` |
| SDK Inno installer | `tmp/PrePackage/Engine Lib_3.0.0.74.exe` |
| Engine Lib Inno installer | `app/Lib/SCEWIN/5.05.01.0002/` |

Only these three files are needed from the final directory:

| File | Bytes | SHA-256 |
| --- | ---: | --- |
| `SCEWIN_64.exe` | 684,912 | `2d78e7bb62fcab44c54fe853f51e8836ada45ea374027423bcb6d7a5db46502b` |
| `amifldrv64.sys` | 29,056 | `e7cbfb16261de1c7f009431d374d90e9eb049ba78246e38bc4c8b9e06f324b6f` |
| `amigendrv64.sys` | 35,200 | `ffc72f0bde21ba20aa97bee99d9e96870e5aa40cce9884e44c612757f939494f` |

The same directory also contains `BIOSData.db`, `BIOSData.txt`, and `SCEWIN.bat`. These are vendor-supplied data/scripts. They must not be treated as the current computer's backup or imported into its BIOS. Roo Industries must create its own original export.

All three required files have an x64 PE machine type (`0x8664`). On the the i5-14600K test PCXT machine, `Get-AuthenticodeSignature` returned **Valid** for all three, with hashes matching the table. SCEWIN's publisher is `AMI US HOLDINGS INC`, issued by COMODO RSA Extended Validation Code Signing CA. Both drivers' publisher is `American Megatrends, Inc.`, issued by DigiCert EV Code Signing CA (SHA2). This establishes signature validation on that Windows installation, not whether Memory Integrity permits loading those drivers or whether this firmware supports the helper.

## Extraction

The app unpacks the package itself while it downloads, in managed code, and starts no other program for that. It stops the download as soon as it has the three files: after 146 MB of 596 MB in 2.0.78.0. Checking the signatures afterwards starts Windows PowerShell. The outer installer uses Inno Setup 5.4.2; in 2.0.78.0 the SDK installer uses 6.7.0 and the Engine Lib installer 7.1.1. The reader (`ScewinPackage.cs`) doesn't depend on those versions:

1. It finds the installer in the zip and the SDK installer in the app package by their zip entry headers.
2. It finds the compressed blocks in an installer by their `zlb\x1a` marker and unpacks them as LZMA (`LzmaStream.cs`).
3. It undoes the call-address filter Inno Setup uses on programs.
4. In the Engine Lib contents it takes a program only when its size and SHA-256 match one of the three files above.

This stops working if MSI changes the compression, the nesting or the SDK installer's name in the app package, or ships another SCEWIN version. Setup then fails with a message that points to **Pick package folder**.

## Version handling

`MSI-Center.zip` is a mutable vendor URL. In September its outer SHA-256 was `fbfa35a0cd8b4a71f6f0cac5090c50a97d082e1f5f93d5b95493526a34032e96`. It is now `60cad87acf03234bf24b602d1e72ddb1a63830c7e525be3b219e0b78ee0a0e3a`. The three SCEWIN files are identical in both. Nested hashes in 2.0.74.0:

| Container | SHA-256 |
| --- | --- |
| `MSI Center_2.0.74.0.exe` | `95e6be38ed8f1a0ad5055c9831dab057f2b0bba0eb33a25eb60a9486fd0d3ebd` |
| `MSI%20Center%20SDK.exe` | `fd8847f2ec110863a8bb69e98e5fe13edd2e5ffa48e55d88d5372db1c2ebdc36` |
| `Engine Lib_3.0.0.74.exe` | `b0891826df80c988c6502c8cc78761247e7b75d7aef9716c481790b738361525` |

The Engine Lib installer in the September package (2.0.74.0) is 32,399,704 bytes, but a usable direct official download URL was not found. Versioned MSI Center archive candidates and exact Engine Lib names under the observed MSI download/update bases returned HTTP 404. This is a bounded search result, not proof that no smaller source exists.

The app pins the three SCEWIN files (size, SHA-256, valid signature, publisher), not the archive. It caches only a complete, validated package and never reuses a partly extracted one. A cancel at the very last moment can still leave the finished, complete package installed.

### What someone who controls the download can do

At most, make the setup fail. A changed SCEWIN file doesn't match its SHA-256, so it is never installed or started. Nothing else from the archive is run, and no name from it is used for a file on disk. A hostile archive can waste time and temporary space within fixed limits: 1 GB for the download, the size of the download for the part of the SDK installer it stores, 512 MB for everything unpacked while searching that installer (2.0.78.0 needs 253 MB), 64 MB for an LZMA dictionary, two minutes without any new data, and five minutes of unpacking between two reads. The total time has no limit, but Cancel works at any point. Setup starts writing only if the drive has the download's size free, or 1 GB when the server doesn't state the size. The temporary folder is removed afterwards. If the app is closed during setup, the folder stays and the next setup tries to remove it. Redirects are followed only over HTTPS to msi.com and its subdomains.

## Motherboard compatibility

AMI documents that AMISCE exports the machine's setup questions and imports edited NVRAM settings. AMI also offers platform-locked versions, so an AMI BIOS name alone cannot establish compatibility. See [AMI Aptio Utilities](https://f.hubspotusercontent10.net/hubfs/9443417/Data_Sheets/Firmware_Tools_and_Utilities/Aptio_Utilities_Data_Sheet_PUB.pdf).

The [Gigabyte B760M DS3H WIFI6E DDR4 GEN5 support page](https://www.gigabyte.com/ca/Motherboard/B760M-DS3H-WIFI6E-DDR4-GEN5/support) identifies the board and F4 release. No board-specific Windows SCEWIN download was found in this investigation. The MSI source proves package provenance; it does not prove Gigabyte endorsement or successful access to this motherboard's firmware.

The app should determine compatibility through an original export using the intact package, then validate and bind that export to the current motherboard, BIOS revision, and package fingerprint. Preserve the existing import review, HII CRC check, recovery files, and separate restart action. Driver trust, export success, import success, and post-restart verification are distinct outcomes.

Intel's [AMISCE download](https://www.intel.com/content/www/us/en/download/19551/amisce-ami-setup-control-environment-utility-for-m10jnp2sb.html) is explicitly for the M10JNP2SB server board. It is not evidence of compatibility with this Gigabyte board. Intel also publishes the [AMI user guide](https://downloadmirror.intel.com/29468/eng/ami_aptio_5.x_sce_user_guide_nda.pdf), which distinguishes export (`/o /s`) from import (`/i /s`) and documents `/r` as the HII CRC check. This app should continue to avoid automatic import or reboot during setup.

## Distribution terms

Public download availability is not a redistribution license. [MSI's terms](https://www.msi.com/page/website-terms-of-use) describe personal, non-commercial use of MSI software, restrict redistribution without permission, and state that third-party software is separately licensed by its owner. No grant to redistribute AMI's SCEWIN binaries as part of a Roo Industries release was established here. Keep vendor binaries out of the source repository and release package; retain source/provenance records and applicable notices for downloads. Commercial distribution rights remain a separate release consideration.

The Intel download page's displayed agreement includes product-specific and confidentiality terms. It was not selected as an automatic fallback.

## Evidence

The private acquisition evidence directory contains the downloaded MSI archive, extracted containers/components, `source-hashes.json`, and installer file lists. The integration task's `signatures.json` records the Windows results. Linux extraction, PE inspection, and Windows Authenticode validation are verified. In the subsequent approved integration test, SCEWIN exported the actual Gigabyte BIOS with exit status zero while Secure Boot and Memory Integrity stayed enabled; no AMI driver services remained afterward. The original export contains 4,693 supported settings. No actual BIOS import or restart was performed.
