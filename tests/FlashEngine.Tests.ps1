# Pester 3.4+ tests for the non-destructive parts of the engine.
# Run: Invoke-Pester .\tests
$ModulePath = Join-Path $PSScriptRoot '..\src\FlashEngine.psm1'
Import-Module $ModulePath -Force

InModuleScope FlashEngine {

    Describe 'ConvertFrom-OrclProgressLine' {
        It 'parses DISM progress bars' {
            ConvertFrom-OrclProgressLine '[==========                 18.0%                          ]' | Should Be 18
            ConvertFrom-OrclProgressLine '[==========================100.0%==========================]' | Should Be 100
            ConvertFrom-OrclProgressLine '[                           0.0%                           ]' | Should Be 0
        }
        It 'ignores normal output' {
            ConvertFrom-OrclProgressLine 'The operation completed successfully.' | Should BeNullOrEmpty
            ConvertFrom-OrclProgressLine 'Applying image' | Should BeNullOrEmpty
        }
    }

    Describe 'ConvertFrom-OrclDismInfo' {
        $summary = @'
Deployment Image Servicing and Management tool
Version: 10.0.26100.1

Details for image : D:\work\sources\install.swm

Index : 1
Name : Windows 11 Home
Description : Windows 11 Home
Size : 17,532,342,123 bytes

The operation completed successfully.
'@
        $detail = @'
Details for image : D:\work\sources\install.swm

Index : 1
Name : Windows 11 Home
Description : Windows 11 Home
Size : 17,532,342,123 bytes
WIM Bootable : No
Architecture : arm64
Hal : <undefined>
Version : 10.0.26100
ServicePack Build : 4061
ServicePack Level : 0
Edition : Core
Installation : Client
Languages :
        en-US (Default)
        de-DE
Created : 1/1/2025 - 1:00:00 AM

The operation completed successfully.
'@
        It 'parses the summary' {
            $r = @(ConvertFrom-OrclDismInfo $summary)
            $r.Count | Should Be 1
            $r[0].Index | Should Be 1
            $r[0].Name | Should Be 'Windows 11 Home'
            $r[0].SizeBytes | Should Be 17532342123
        }
        It 'parses architecture, version and languages from details' {
            $r = @(ConvertFrom-OrclDismInfo $detail)[0]
            $r.Architecture | Should Be 'arm64'
            $r.Version | Should Be '10.0.26100.4061'
            $r.Edition | Should Be 'Core'
            ($r.Languages -join ',') | Should Be 'en-US,de-DE'
        }
        It 'handles multiple indexes' {
            $two = "Index : 1`r`nName : A`r`nSize : 1 bytes`r`n`r`nIndex : 2`r`nName : B`r`nSize : 2 bytes`r`n"
            $r = @(ConvertFrom-OrclDismInfo $two)
            $r.Count | Should Be 2
            $r[1].Name | Should Be 'B'
        }
    }

    Describe 'New-OrclDiskpartScript' {
        $s = New-OrclDiskpartScript -DiskNumber 3 -SystemLetter Z -WindowsLetter Y -RecoveryLetter X -RecoverySizeMB 1024
        It 'targets only the requested disk' {
            ($s -split "`r`n")[0] | Should Be 'select disk 3'
            ([regex]::Matches($s, 'select disk')).Count | Should Be 1
        }
        It 'creates the UEFI layout in order' {
            $s | Should Match '(?s)convert gpt.*create partition efi size=260.*fs=fat32.*letter=Z.*create partition msr size=16.*shrink desired=1024 minimum=1024.*fs=ntfs label="Windows".*letter=Y.*label="Recovery".*letter=X'
        }
    }

    Describe 'Get-OrclPeMachine' {
        function New-FakePe([string]$Path, [uint16]$Machine) {
            $bytes = New-Object byte[] 256
            [BitConverter]::GetBytes([int]0x80).CopyTo($bytes, 0x3C)
            [BitConverter]::GetBytes([uint32]0x00004550).CopyTo($bytes, 0x80)
            [BitConverter]::GetBytes($Machine).CopyTo($bytes, 0x84)
            [IO.File]::WriteAllBytes($Path, $bytes)
        }
        It 'detects ARM64 and x64' {
            $a = Join-Path $TestDrive 'a.efi'; New-FakePe $a 0xAA64
            $x = Join-Path $TestDrive 'x.efi'; New-FakePe $x 0x8664
            Get-OrclPeMachine $a | Should Be 'arm64'
            Get-OrclPeMachine $x | Should Be 'x64'
        }
    }

    Describe 'Recovery ZIP handling' {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $zipPath = Join-Path $TestDrive 'SurfaceLaptop7_ARM64_Win11_26100_test.zip'
        $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
        foreach ($n in 'sources/boot.wim', 'sources/install.swm', 'sources/install2.swm', 'efi/boot/bootaa64.efi', 'other/install.wim') {
            $e = $zip.CreateEntry($n)
            $w = New-Object IO.StreamWriter $e.Open()
            $w.Write("content of $n"); $w.Dispose()
        }
        $zip.Dispose()

        It 'finds the split image set under sources and ignores boot.wim' {
            $hits = @(Find-OrclZipImageEntry $zipPath)
            ($hits | ForEach-Object Name) -join ',' | Should Be 'install.swm,install2.swm'
        }
        It 'extracts and picks install.swm with an SWM pattern' {
            $dest = Join-Path $TestDrive 'out'
            $paths = Expand-OrclZipImage -ZipPath $zipPath -Destination $dest
            @($paths).Count | Should Be 2
            (Get-Content (Join-Path $dest 'install2.swm')) | Should Be 'content of sources/install2.swm'
            $sel = Select-OrclImageFile -Paths $paths
            $sel.ImageFile | Should Be (Join-Path $dest 'install.swm')
            $sel.SwmPattern | Should Be (Join-Path $dest 'install*.swm')
        }
        It 'skips files that are already fully extracted' {
            $dest = Join-Path $TestDrive 'out'
            $before = (Get-Item (Join-Path $dest 'install.swm')).LastWriteTimeUtc
            Start-Sleep -Milliseconds 50
            [void](Expand-OrclZipImage -ZipPath $zipPath -Destination $dest)
            (Get-Item (Join-Path $dest 'install.swm')).LastWriteTimeUtc | Should Be $before
        }
        It 'finds the ZIP with the local recovery image finder' {
            $r = @(Find-OrclRecoveryImage -Roots @([pscustomobject]@{ Path = $TestDrive; Depth = 1 }))
            $hit = $r | Where-Object Kind -eq 'ZIP' | Select-Object -First 1
            $hit.Valid | Should Be $true
            $hit.Architecture | Should Be 'arm64'
            $hit.Model | Should Be 'Surface Laptop 7'
            $hit.Build | Should Be '26100'
        }
        It 'rejects a ZIP without an install image' {
            $bad = Join-Path $TestDrive 'bad.zip'
            $z = [IO.Compression.ZipFile]::Open($bad, 'Create'); [void]$z.CreateEntry('readme.txt'); $z.Dispose()
            { Find-OrclZipImageEntry $bad } | Should Throw
        }
    }

    Describe 'ConvertFrom-OrclImageName' {
        It 'reads common Surface recovery file names' {
            $r = ConvertFrom-OrclImageName 'SurfaceLaptop7_ARM_Win11_26100_25.012.12345.0.zip'
            $r.Model | Should Be 'Surface Laptop 7'
            $r.Architecture | Should Be 'arm64'
            $r.Build | Should Be '26100'
            (ConvertFrom-OrclImageName 'SurfaceLaptop5_Intel_Win11_22621.zip').Architecture | Should Be 'x64'
            (ConvertFrom-OrclImageName 'SurfaceLaptop7_Win11_26100.zip').Architecture | Should BeNullOrEmpty
        }
    }

    Describe 'Select-OrclMsProduct' {
        $products = @(
            [pscustomobject]@{ value = ''; text = 'Select product' }
            [pscustomobject]@{ value = 'a'; text = 'Surface Laptop Go 3' }
            [pscustomobject]@{ value = 'b'; text = 'Surface Laptop 7th Edition with Intel processor' }
            [pscustomobject]@{ value = 'c'; text = 'Surface Laptop, 7th Edition' }
            [pscustomobject]@{ value = 'd'; text = 'Surface Laptop 6' }
            [pscustomobject]@{ value = 'e'; text = 'Surface Pro, 11th Edition' }
        )
        It 'picks Surface Laptop 7 Snapdragon for ARM64' {
            Select-OrclMsProduct -Products $products -Arch arm64 | Should Be 'c'
        }
        It 'returns nothing when no product matches' {
            Select-OrclMsProduct -Products @($products[1], $products[4]) -Arch arm64 | Should BeNullOrEmpty
        }
    }

    Describe 'Layout preview' {
        It 'plans EFI, MSR, Windows, Recovery that fill the disk' {
            $size = 512110190592
            $l = @(Get-OrclPlannedLayout -DiskSize $size -RecoverySizeMB 1024 -ImageBytes 20GB)
            ($l | ForEach-Object Role) -join ',' | Should Be 'efi,msr,windows,recovery'
            $l[0].Size | Should Be (260MB)
            $l[3].Size | Should Be (1024MB)
            $l[3].Offset + $l[3].Size | Should Be ($size - 1MB)
            $l[2].UsedBytes | Should Be (20GB)
            $l[3].Attributes | Should Be '0x8000000000000001'
        }
        It 'reads current partitions and reports unallocated gaps' {
            Mock Get-Disk { [pscustomobject]@{ Size = 100GB; PartitionStyle = 'GPT' } }
            Mock Get-Partition {
                @(
                    [pscustomobject]@{ PartitionNumber = 1; Offset = 1MB; Size = 100MB; GptType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'; DriveLetter = [char]0; IsHidden = $false }
                    [pscustomobject]@{ PartitionNumber = 2; Offset = 10GB; Size = 50GB; GptType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'; DriveLetter = 'E'; IsHidden = $false }
                )
            }
            Mock Get-Volume { throw 'no volume' }
            $l = @(Get-OrclCurrentLayout -DiskNumber 9)
            ($l | ForEach-Object Role) -join ',' | Should Be 'efi,free,data,free'
            $l[2].Letter | Should Be 'E:'
            $l[3].Size | Should Be (40GB)
        }
        It 'shows a RAW disk as one uninitialized block' {
            Mock Get-Disk { [pscustomobject]@{ Size = 256GB; PartitionStyle = 'RAW' } }
            $l = @(Get-OrclCurrentLayout -DiskNumber 9)
            $l.Count | Should Be 1
            $l[0].Name | Should Be 'Not initialized'
        }
    }

    Describe 'Get-OrclDiskCandidate' {
        Mock Get-OrclProtectedDisk { @{ 2 = 'Holds the page file' } }
        Mock Get-Partition { }
        Mock Get-Disk {
            @(
                [pscustomobject]@{ Number = 0; FriendlyName = 'Boot'; SerialNumber = 'A'; BusType = 'NVMe'; Size = 1TB; PartitionStyle = 'GPT'; IsOffline = $false; IsBoot = $true; IsSystem = $true; UniqueId = 'u0'; LogicalSectorSize = 512 }
                [pscustomobject]@{ Number = 1; FriendlyName = 'Target'; SerialNumber = ' B '; BusType = 'USB'; Size = 256GB; PartitionStyle = 'RAW'; IsOffline = $true; IsBoot = $false; IsSystem = $false; UniqueId = 'u1'; LogicalSectorSize = 512 }
                [pscustomobject]@{ Number = 2; FriendlyName = 'Data'; SerialNumber = 'C'; BusType = 'SATA'; Size = 2TB; PartitionStyle = 'GPT'; IsOffline = $false; IsBoot = $false; IsSystem = $false; UniqueId = 'u2'; LogicalSectorSize = 512 }
                [pscustomobject]@{ Number = 3; FriendlyName = 'Stick'; SerialNumber = 'D'; BusType = 'USB'; Size = 16GB; PartitionStyle = 'MBR'; IsOffline = $false; IsBoot = $false; IsSystem = $false; UniqueId = 'u3'; LogicalSectorSize = 512 }
                [pscustomobject]@{ Number = 4; FriendlyName = 'VHD'; SerialNumber = ''; BusType = 'File Backed Virtual'; Size = 64GB; PartitionStyle = 'RAW'; IsOffline = $false; IsBoot = $false; IsSystem = $false; UniqueId = 'u4'; LogicalSectorSize = 512 }
                [pscustomobject]@{ Number = 5; FriendlyName = 'Bridge4K'; SerialNumber = 'E'; BusType = 'USB'; Size = 512GB; PartitionStyle = 'RAW'; IsOffline = $false; IsBoot = $false; IsSystem = $false; UniqueId = 'u5'; LogicalSectorSize = 4096 }
            )
        }
        $d = @(Get-OrclDiskCandidate)
        It 'locks the system disk, page file disk, small disks and VHDs' {
            ($d | Where-Object Eligible | ForEach-Object Number) -join ',' | Should Be '1'
            ($d | Where-Object Number -eq 0).Status | Should Be 'Windows system disk'
            ($d | Where-Object Number -eq 2).Status | Should Be 'Holds the page file'
            ($d | Where-Object Number -eq 3).Status | Should Match 'Too small'
            ($d | Where-Object Number -eq 4).Status | Should Be 'Virtual disk'
            ($d | Where-Object Number -eq 5).Status | Should Match '4096-byte sectors'
        }
        It 'allows VHDs when asked' {
            (@(Get-OrclDiskCandidate -AllowVirtual) | Where-Object Number -eq 4).Eligible | Should Be $true
        }
        It 'trims serials and builds a fingerprint' {
            ($d | Where-Object Number -eq 1).Fingerprint | Should Be ('u1|B|{0}' -f 256GB)
        }
        It 'rejects a disk whose identity changed' {
            { Assert-OrclSafeTarget -DiskNumber 1 -Fingerprint 'u9|X|1' } | Should Throw
            (Assert-OrclSafeTarget -DiskNumber 1 -Fingerprint ('u1|B|{0}' -f 256GB)).Number | Should Be 1
            { Assert-OrclSafeTarget -DiskNumber 0 } | Should Throw
        }
    }
}
