# OrclSSDFlash 2.0

Prepare an NVMe SSD on a Windows PC for installation in a compatible Microsoft Surface.
The primary target is Surface Laptop 7 (Snapdragon X, ARM64). The app applies the Windows
image from recovery media and configures a GPT disk for UEFI boot. It does not replay
manufacturer-specific recovery scripts. Physical first boot remains unverified.

[Download the portable EXE](https://github.com/Oracooll/OrclSSDFlash/releases/latest/download/OrclSSDFlash.exe) · [SHA-256](https://github.com/Oracooll/OrclSSDFlash/releases/latest/download/SHA256SUMS.txt) · [Release history](CHANGELOG.md)

> **Flashing permanently erases the selected disk.** Back up its contents first.
> Confirm its model, size, serial number and partition map before typing `ERASE`.
> A dry run performs preliminary checks. It cannot guarantee that the hardware will boot.

## Quick start

1. Use Windows 10 or 11 with Windows PowerShell 5.1 and .NET Framework 4.x. The unsigned executable requires administrator rights. Compare `Get-FileHash .\OrclSSDFlash.exe` to the release checksum.
2. Select the exact model and processor. Get the correct [Microsoft recovery image](https://support.microsoft.com/en-us/surface-recovery-image) with the serial number. You can also use the app's Edge sign-in, or open a local ZIP, folder, WIM, ESD or SWM set.
3. Choose a work folder with space for the extracted image and click **Load image**. Check the edition and architecture. Keep the work folder and source off the target disk.
4. Connect the SSD, choose its row and compare the current layout with the preview. **Health** displays counters exposed by the device and USB bridge. Its optional read check samples three areas.
5. Click **Dry run** and review the plan. To rehearse on a disposable disk, enable **Expert**, create a 64 GB expandable test VHDX, then explicitly select that virtual disk. Reserve enough space for its full contents. Detach it in Disk Management when finished.
6. Only when ready to erase the selected drive, type `ERASE`, use **Erase and Flash SSD** and confirm. Interrupting deployment can leave an incomplete installation.
7. Review the report and use Windows safe removal before disconnecting. Resolve failed checks before installing the SSD. Follow the [device service guide](https://learn.microsoft.com/en-us/surface/surface-service-and-repair) and verify first boot on the Surface.

## Interface

The screenshots use fictional storage and image details in the app's preview mode.

![Light interface with a sample SSD](docs/light.png)

![Expert options in dark mode](docs/dark.png)

## Recovery images and downloads

Filter the image library by filename, model, architecture, build or language. Add local or network
folders to the scan. Duplicate checking reads matching sets in full. Metadata inferred from a
filename is provisional until DISM reads the image. Keep split SWM files together.
BITS transfers support pause and resume. If the server requires the Edge session, the browser
transfer has different controls. Provide a trusted SHA-256 when available. Archive readability
and a locally calculated hash alone do not authenticate the publisher.

## Deployment and service

OrclSSDFlash creates a 260 MB FAT32 EFI partition, a 16 MB MSR, Windows and a final WinRE
partition (1024 MB by default). It checks Windows files, boot architecture, BCD entries,
recovery registration and GPT layout. A partial result needs review. Reports describe offline
checks. For a failed or cancelled operation, also check the log.

Enable **Expert** and open **Service center** for settings profiles, deployment history, HTML,
JSON or CSV export and a diagnostic ZIP. Profiles omit disk selection and erase consent.
For multiple drives, reuse the loaded image and select each new target separately.
Offline inspection, driver export and boot or WinRE repair require a compatible four-partition
layout and an accessible Windows volume. Repairs modify the selected drive. Back it up first.

## Local data

Settings, work files, reports, logs and the dedicated Edge profile live under
`%LOCALAPPDATA%\OrclSSDFlash`. Use **Forget sign-in** to remove the sign-in profile.
Review logs before sharing. The support ZIP contains system and tool versions, deployment
summaries and log counts. The optional GitHub check verifies downloaded files against
GitHub's asset SHA-256. Run the new file manually after closing the old version.

## Build and test

From the repository root in Windows PowerShell 5.1:

```powershell
.\build.ps1
Invoke-Pester .\tests
```

The build embeds the UI, engine modules and translations in `..\OrclSSDFlash.exe`.
The automated tests use temporary files and simulated disk operations. Start with Pester 3.4.0
for the same test environment as the build workflow.

## Device profiles

The profile checks CPU architecture. Confirm the exact model and serial with Microsoft before flashing.
Hardware boot tests are pending. Surface Go tablets with soldered storage cannot use this SSD workflow.
See [Microsoft service guides](https://learn.microsoft.com/en-us/surface/surface-service-and-repair) for the applicable replacement procedure.
To extend the list independently, save a UTF-8 array in `%LOCALAPPDATA%\OrclSSDFlash\devices.json` and restart:

```json
[{"Name":"My Surface","Architecture":"arm64"}]
```

Use `arm64` or `x64`. Hover over a profile for storage notes.


Independent project by Oracooll. Surface and Windows are trademarks of Microsoft Corporation.
