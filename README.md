# OrclSSDFlash

Installs a Microsoft Surface recovery image directly onto an M.2 NVMe SSD connected to a
Windows PC, so the SSD can go straight into an SSD-less Surface Laptop and boot to Windows setup.
Primary target: **Surface Laptop 7 (Snapdragon X, ARM64)** with an **M.2 2230 NVMe** SSD.

> [!WARNING]
> This tool **erases the disk you select**. The disk running Windows is locked, but every other disk can be wiped.
> Check the model and serial in the confirmation dialog. Use at your own risk. See [LICENSE](LICENSE).

## Download and run

Get `OrclSSDFlash.exe` from [Releases](../../releases). It's a single file that needs no install and asks for
administrator rights (needed to write disks). It needs Windows 10/11 with Windows PowerShell 5.1 and .NET Framework 4.x (both built in).
It runs natively on x64 and ARM64 PCs.

1. **Find / Download...**
   - *Search Microsoft servers*: click **Sign in to Microsoft**. A Microsoft Edge window opens on
     Microsoft's recovery-image page; sign in there with your Microsoft account. That window runs without
     admin rights, and the app never sees your password. The product list is read from Microsoft, with
     Surface Laptop 7 pre-selected. Enter the device serial, click **Search**, select a result and click
     **Download selected**. The download lands in the work folder and is loaded automatically.
   - *Recovery images on this PC*: ZIPs, extracted folders and recovery USB drives found on this PC.
2. **Load image** reads the image (and extracts it from the ZIP into the work folder, ~15-20 GB).
3. **Target SSD**: every disk is drawn as a Disk Management-style schematic of its current partitions.
   Click the SSD to select it. A second schematic shows the layout **after flashing**. Locked disks are greyed out.
4. Type `ERASE` and click **Erase and Flash SSD**.
5. When it's done, put the SSD in the Surface Laptop and power on. Windows setup starts on first boot.

The **PowerShell** pane at the bottom shows every command the app runs (DISM, diskpart, bcdboot,
reagentc, storage cmdlets) and their output, live.

To flash several SSDs, keep the app open. The loaded image is reused.

## What it writes

GPT disk, Microsoft reference UEFI layout:

| # | Partition | Size | Notes |
|---|-----------|------|-------|
| 1 | EFI System (FAT32) | 260 MB | `bcdboot /s /f UEFI` (+ `\EFI\Boot\bootaa64.efi` fallback) |
| 2 | MSR | 16 MB | |
| 3 | Windows (NTFS) | rest | `DISM /Apply-Image` (split `.swm` supported) |
| 4 | Recovery (NTFS) | 1024 MB | WinRE, type `de94bba4-...`, attributes `0x8000000000000001` |

`bcdboot /s` never touches this PC's own UEFI boot entries. If the PC's bcdboot can't service the
ARM64 image, the boot store is built manually with `bcdedit`.

## Safety

- The Windows system/boot disk, the page-file disk, dynamic disks and the disks holding the image or work folder are locked.
- USB enclosures that report 4K sectors are refused, because the Surface could not read the partition table.
- Disks are never auto-selected. The disk identity (unique ID + serial + size) is re-checked right before wiping.
- Typing `ERASE` plus a final confirmation is required.
- The SSD is taken offline at the end, so it's safe to unplug.

## Files on your PC

- Logs: `%LOCALAPPDATA%\OrclSSDFlash\logs`
- Settings: `%LOCALAPPDATA%\OrclSSDFlash\settings.json`
- Microsoft sign-in (Edge profile): `%LOCALAPPDATA%\OrclSSDFlash\msedge-profile`. Use **Forget sign-in** to delete it.
- Default work folder: `%LOCALAPPDATA%\OrclSSDFlash\work` (keep it out of OneDrive)

## Build from source

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File build.ps1
```

It uses the C# compiler included with .NET Framework 4.x, so no SDK or downloads are needed. The exe is written to the
**parent folder** of this repository (`..\OrclSSDFlash.exe`), which keeps the working folder clean. The GUI
(`src/OrclSSDFlash.ps1`) and the engine (`src/FlashEngine.psm1`) are embedded in the exe and run from memory.

Tests (Pester 3.4+, which ships with Windows):

```bash
powershell -NoProfile -Command "Invoke-Pester .\tests"
```

For a safe end-to-end test without a real SSD, create a VHDX (Disk Management -> Action -> Create VHD,
64 GB+), attach it, tick **Advanced -> List virtual disks** and flash that.

## Disclaimer

Not affiliated with or endorsed by Microsoft. Surface and Windows are trademarks of Microsoft Corporation.
Recovery images are downloaded from Microsoft by the user, under Microsoft's terms.

## Device profiles

The profile checks CPU architecture. Confirm the exact model and serial with Microsoft before flashing.
Hardware boot tests are pending. Surface Go tablets with soldered storage cannot use this SSD workflow.
See [Microsoft service guides](https://learn.microsoft.com/en-us/surface/surface-service-and-repair) for the applicable replacement procedure.
To extend the list independently, save a UTF-8 array in `%LOCALAPPDATA%\OrclSSDFlash\devices.json` and restart:

```json
[{"Name":"My Surface","Architecture":"arm64"}]
```

Use `arm64` or `x64`. Hover over a profile for storage notes.
