function Test-OrclSplitImage {
    param([string]$Path)
    # The WIM header includes the image-set GUID, one-based part and total count.
    $folder = Split-Path -Parent $Path
    $stem = [IO.Path]::GetFileNameWithoutExtension($Path)
    $expected = @{}
    $total = 1
    for ($i = 1; $i -le $total; $i++) {
        $leaf = if ($i -eq 1) { "$stem.swm" } else { "$stem$i.swm" }
        Test-OrclCancel
        $expected[$leaf] = $true
        $file = Join-Path $folder $leaf
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($file))
        try {
            $header = $reader.ReadBytes(44)
            if ($header.Length -lt 44 -or [Text.Encoding]::ASCII.GetString($header,0,5) -ne 'MSWIM') { throw "Invalid split image header: $leaf" }
            $id = [BitConverter]::ToString($header,24,16)
            $count = [BitConverter]::ToUInt16($header,42)
            if ($i -eq 1) { $setId = $id; $total = $count }
            if ($count -lt 1 -or $count -ne $total -or $id -ne $setId -or [BitConverter]::ToUInt16($header,40) -ne $i) {
                throw "Mismatched split image part: $leaf"
            }
        }
        finally { $reader.Dispose() }
    }
    # DISM consumes the whole wildcard. An extra stale segment must not be used.
    foreach ($candidate in @(Get-ChildItem -LiteralPath $folder -Filter "$stem*.swm" -File -Force -ErrorAction Stop)) {
        if (-not $expected.ContainsKey($candidate.Name)) { throw "Unexpected split image part: $($candidate.Name)" }
    }
}

function Get-OrclPreflight {
    param($Source, $Image, $Disk, [string]$RequiredArch, [int]$RecoverySizeMB, [switch]$UseBootEx, [switch]$Verify)
    Assert-OrclAdmin
    foreach ($name in 'diskpart.exe','dism.exe','bcdboot.exe','bcdedit.exe','reagentc.exe') {
        $null = Get-OrclSystemTool $name
    }
    if ($UseBootEx) {
        $help = Invoke-OrclNative (Get-OrclSystemTool 'bcdboot.exe') '/?' -Quiet -AllowFailure
        if ($help.Output -notmatch '/bootex') { throw 'This PC does not support BCDBoot /bootex.' }
    }
    Test-OrclCancel
    if ($Source.SwmPattern) {
        $pattern = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Source.ImageFile),[IO.Path]::GetFileNameWithoutExtension($Source.ImageFile)) + '*.swm'
        if ($Source.SwmPattern -ne $pattern) { throw 'Split image pattern changed. Reload the selected image.' }
        Test-OrclSplitImage $Source.ImageFile
    }
    $fresh = Get-OrclImageInfo $Source.ImageFile | Where-Object Index -eq $Image.Index
    if (-not $fresh -or $fresh.SizeBytes -le 0 -or $fresh.SizeBytes -ne $Image.SizeBytes -or
        $fresh.Architecture -ne $Image.Architecture -or $fresh.Name -ne $Image.Name) { throw 'Image changed or unreadable. Reload the image.' }
    if (-not (Test-OrclArchitecture $RequiredArch $fresh.Architecture)) { throw 'Image architecture mismatch.' }
    if ($fresh.Architecture -notin 'arm64','amd64','x64','x86') { throw 'Unknown image architecture.' }
    $required = $fresh.SizeBytes + ([long]$RecoverySizeMB + 276) * 1MB + 4GB
    if ($Disk.Size -lt $required) { throw 'Insufficient target capacity.' }
    $layout = @(Get-OrclPlannedLayout -DiskSize $Disk.Size -RecoverySizeMB $RecoverySizeMB -ImageBytes $fresh.SizeBytes)
    if (($layout.Role -join ',') -ne 'efi,msr,windows,recovery' -or $layout[2].Size -lt $fresh.SizeBytes) { throw 'Invalid partition plan.' }
    if ($Disk.PSObject.Properties['BusType'] -and $Disk.BusType -eq 'File Backed Virtual') {
        $vhd = Get-DiskImage -DevicePath "\\.\PhysicalDrive$($Disk.Number)" -ErrorAction Stop
        if (-not $vhd.Attached -or $vhd.Number -ne $Disk.Number) { throw 'Virtual disk attachment changed.' }
        $volume = Get-Volume -FilePath $vhd.ImagePath -ErrorAction Stop
        if ($volume.SizeRemaining + $vhd.FileSize -lt $required) { throw 'Insufficient backing volume capacity for the virtual disk.' }
    }
    Test-OrclCancel
    $letters = @(Get-OrclFreeDriveLetter -Count 3)
    $diskpart = New-OrclDiskpartScript $Disk.Number $letters[0] $letters[1] $letters[2] -RecoverySizeMB $RecoverySizeMB
    $apply = 'DISM /English /Apply-Image /ImageFile:"{0}" /Index:{1} /ApplyDir:{2}:\' -f $Source.ImageFile,$fresh.Index,$letters[1]
    if ($Source.SwmPattern) { $apply += ' /SWMFile:"{0}"' -f $Source.SwmPattern }
    if ($Verify) { $apply += ' /Verify' }
    $boot = 'bcdboot {0}:\Windows /s {1}: /f UEFI' -f $letters[1],$letters[0]
    if ($UseBootEx) { $boot += ' /bootex' }
    Write-OrclEvent log 'Preflight passed: tools, image metadata, architecture, split parts, capacity and GPT layout.'
    "Disk $($Disk.Number) - $($Disk.FriendlyName) | $($fresh.Architecture)`n`n$diskpart`n`n$apply`n$boot`nRegister WinRE and finalize disk."
}

function New-OrclTestDisk {
    param([string]$Directory)
    Assert-OrclAdmin
    $folder = Get-Item -LiteralPath $Directory -ErrorAction Stop
    if (-not $folder.PSIsContainer) { throw 'Choose a directory for the VHDX.' }
    $root = $folder.FullName
    if ($root -notmatch '^[A-Za-z]:\\' -or $root -match '["\r\n]|[^\x20-\x7e]') { throw 'Choose a local folder with an ASCII path for DiskPart.' }
    $volume = Get-Volume -FilePath $root -ErrorAction Stop
    if ($volume.SizeRemaining -lt 2GB) { throw 'At least 2 GB free space is required to create a test VHDX.' }
    Test-OrclCancel
    $path = Join-Path $root ('Orcl-test-' + [guid]::NewGuid().ToString('N') + '.vhdx')
    $commands = @("create vdisk file=`"$path`" maximum=65536 type=expandable","select vdisk file=`"$path`"",'attach vdisk','exit')
    Write-OrclEvent log "Creating test disk $path"
    Invoke-OrclDiskpart ($commands -join "`r`n") | Out-Null
    $image = Get-DiskImage -ImagePath $path -ErrorAction Stop
    if (-not $image.Attached -or $image.Size -ne 64GB) { throw "Could not confirm test disk attachment. Check Disk Management for $path." }
    $path
}
