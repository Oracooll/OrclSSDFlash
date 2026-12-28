function Get-OrclHistory {
    param([string]$Directory = (Join-Path (Get-OrclAppDataDir) 'reports'))
    if (-not [IO.Directory]::Exists($Directory)) { return }
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter 'deployment-*.json' -File | Sort-Object Name -Descending)) {
        try {
            $entry = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
            if ($entry.Status -notin 'Success','Partial','Failed' -or -not $entry.Timestamp) { continue }
            # Ignore paths from user-writable JSON. Only link the corresponding local HTML.
            $entry.ReportPath = [IO.Path]::ChangeExtension($file.FullName, 'html')
            $entry
        }
        catch { Write-OrclEvent warn "Ignoring invalid history entry $($file.Name)." }
    }
}

function Export-OrclHistory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Directory = (Join-Path (Get-OrclAppDataDir) 'reports')
    )
    $history = @(Get-OrclHistory -Directory $Directory)
    $columns = 'Timestamp','DiskNumber','Image','BootArch','RecoveryOk','TakenOffline','Status','Elapsed'
    $lines = switch ([IO.Path]::GetExtension($Path)) {
        '.json' { ConvertTo-Json -InputObject $history -Depth 6 }
        '.csv' {
            if (-not $history) { $columns -join ',' }
            else {
                $history | Select-Object -Property $columns | ForEach-Object {
                    foreach ($key in $columns) {
                        $text = [string]$_.$key
                        if ($text -match '^\s*[=+@-]') { $_.$key = "'" + $text }
                    }
                    $_
                } | ConvertTo-Csv -NoTypeInformation
            }
        }
        '.html' {
            '<!doctype html><html lang="en"><meta charset="utf-8"><title>Deployment history</title>'
            '<style>body{font:15px Segoe UI,sans-serif;margin:2rem;color:#153653}td,th{padding:.6rem;text-align:left;border-bottom:1px solid #ccd9e3}table{border-collapse:collapse}</style>'
            '<h1>OrclSSDFlash deployment history</h1><table><thead><tr>'
            foreach ($column in $columns) { "<th>$column</th>" }
            '</tr></thead><tbody>'
            foreach ($item in $history) {
                '<tr>'
                foreach ($column in $columns) { '<td>' + (ConvertTo-OrclHtml $item.$column) + '</td>' }
                '</tr>'
            }
            '</tbody></table></html>'
        }
        default { throw 'Choose a .csv, .json or .html file.' }
    }
    $temp = "$Path.$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllText($temp, ($lines -join [Environment]::NewLine), [Text.UTF8Encoding]::new($true))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temp,$Path,"$temp.bak")
            [IO.File]::Delete("$temp.bak")
        }
        else { [IO.File]::Move($temp,$Path) }
    }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    $Path
}

function Export-OrclDiagnostics {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Directory = (Get-OrclAppDataDir)
    )
    if ([IO.Path]::GetExtension($Path) -ne '.zip') { throw 'Choose a ZIP file.' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem, System.IO.Compression
    $temp = "$Path.$([guid]::NewGuid()).tmp"
    $archive = [IO.Compression.ZipFile]::Open($temp, 'Create')
    try {
        # Diagnostic exports deliberately exclude raw command lines, images, URLs,
        # device serials, browser state, folder names and personal account data.
        $info = [ordered]@{
            OS = [Environment]::OSVersion.Version.ToString()
            Platform = $env:PROCESSOR_ARCHITECTURE
            PowerShell = $PSVersionTable.PSVersion.ToString()
            Tools = foreach ($tool in 'dism.exe','bcdboot.exe','bcdedit.exe','diskpart.exe','reagentc.exe') {
                $exe = Get-Item -LiteralPath (Join-Path $env:SystemRoot "System32\$tool") -ErrorAction SilentlyContinue
                $version = if ($exe) { $exe.VersionInfo.FileVersion } else { 'Missing' }
                [pscustomobject]@{ Tool=$tool; Version=$version }
            }
        }
        $events = foreach ($entry in @(Get-OrclHistory -Directory (Join-Path $Directory 'reports') | Select-Object -First 20)) {
            $entry | Select-Object Timestamp,Status,BootArch,Elapsed,RecoveryOk,TakenOffline
        }
        $summary = foreach ($log in @(Get-ChildItem -LiteralPath (Join-Path $Directory 'logs') -File -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 10)) {
            $counts = @{warn=0;error=0;status=0;cmd=0}
            foreach ($line in [IO.File]::ReadLines($log.FullName)) {
                if ($line -match '^\[\d\d:\d\d:\d\d\]\s+(warn|error|status|cmd)\s') { $counts[$Matches[1]]++ }
            }
            [pscustomobject]@{ Modified=$log.LastWriteTimeUtc.ToString('o'); Counts=$counts }
        }
        $payloads = @{ 'system.json'=$info; 'deployments.json'=@($events); 'log-summary.json'=@($summary) }
        foreach ($key in $payloads.Keys) {
            $writer = [IO.StreamWriter]::new($archive.CreateEntry($key).Open())
            try { $writer.Write((ConvertTo-Json -InputObject $payloads[$key] -Depth 5)) }
            finally { $writer.Dispose() }
        }
        $archive.Dispose()
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temp,$Path,"$temp.bak")
            [IO.File]::Delete("$temp.bak")
        }
        else { [IO.File]::Move($temp,$Path) }
    }
    finally {
        $archive.Dispose()
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
    $Path
}

function Assert-OrclServiceLayout {
    param([int]$DiskNumber)
    $parts = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Sort-Object PartitionNumber)
    if ($parts.Count -ne 4) { throw 'Service requires an EFI, MSR, Windows and Recovery partition layout.' }
    $types = @('c12a7328-f81f-11d2-ba4b-00a0c93ec93b','e3c9e316-0b5c-4db8-817d-f92df00215ae',
        'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',$script:GptRecovery)
    for ($i=0; $i -lt 4; $i++) {
        $p = $parts[$i]
        if ($p.DiskNumber -ne $DiskNumber -or $p.PartitionNumber -ne ($i+1) -or ([string]$p.GptType).Trim('{}') -ne $types[$i]) {
            throw 'Unexpected partition layout. Service requires a standard GPT disk.'
        }
    }
    if ([string]$parts[2].DriveLetter -notmatch '^[a-z]$') { throw 'The offline Windows partition must be mounted with a drive letter.' }
    $parts
}

function Assert-OrclServicePath {
    param([string]$Path)
    $node = $Path
    while ($node -and $node.Length -gt 3) {
        if (Test-Path -LiteralPath $node -ErrorAction Stop) {
            $item = Get-Item -LiteralPath $node -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Cannot service a redirected path ($node)." }
        }
        $node = [IO.Path]::GetDirectoryName($node)
    }
}

function Invoke-OrclService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Inspect','RepairBoot','RepairRecovery','ExportDrivers')][string]$Action,
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Fingerprint,
        [string]$Destination,
        [string[]]$ProtectedPaths
    )
    Assert-OrclAdmin
    $guard = Enter-OrclDiskLock $DiskNumber
    $addedLetter = $null
    try {
        $protected = @($env:TEMP, (Get-OrclAppDataDir), $Destination) + @($ProtectedPaths)
        $target = @{DiskNumber=$DiskNumber; Fingerprint=$Fingerprint; ProtectedPaths=$protected}
        $disk = Assert-OrclSafeTarget @target
        if ($disk.IsOffline) { throw 'Bring this disk online in Disk Management before servicing.' }
        $parts = @(Assert-OrclServiceLayout $DiskNumber)
        $letter = [string]$parts[2].DriveLetter
        $null = Assert-OrclVolumeOwner $DiskNumber $letter 3
        $root = "$($letter):\"
        $loader = "$($root)Windows\System32\winload.efi"
        Assert-OrclServicePath $loader
        $arch = Get-OrclPeMachine $loader
        if ($arch -notin 'arm64','x64','x86') { throw 'Cannot identify Windows architecture.' }
        $null = Assert-OrclSafeTarget @target
        Test-OrclCancel
        if ($Action -eq 'Inspect') {
            return "Disk $DiskNumber | Windows $arch on $root | GPT: EFI, MSR, Windows, Recovery | $($disk.SizeText)"
        }
        if ($Action -eq 'ExportDrivers') {
            if ($Destination -notmatch '^[A-Za-z]:\\' -or -not [IO.Directory]::Exists($Destination)) { throw 'Choose an existing local export directory.' }
            $destinationRoot = [IO.Path]::GetFullPath($Destination)
            Assert-OrclServicePath $destinationRoot
            $output = Join-Path $destinationRoot ('OrclDrivers-' + [guid]::NewGuid())
            $null = [IO.Directory]::CreateDirectory($output)
            $null = Assert-OrclVolumeOwner $DiskNumber $letter 3
            $argsText = '/English /Image:{0} /Export-Driver /Destination:"{1}"' -f $root, $output
            $null = Invoke-OrclNative (Get-OrclSystemTool 'dism.exe') $argsText
            return "Third-party drivers exported to $output"
        }

        # Repairs write system files. Require the exact same layout and identity
        # immediately before assigning or using the EFI/WinRE mount.
        $null = Assert-OrclSafeTarget @target
        $parts = @(Assert-OrclServiceLayout $DiskNumber)
        if ([string]$parts[2].DriveLetter -ne $letter) { throw 'Windows drive letter changed during service.' }
        $number = if ($Action -eq 'RepairBoot') { 1 } else { 4 }
        $mounted = [string]$parts[$number-1].DriveLetter
        if ($mounted -notmatch '^[a-z]$') {
            $mounted = Get-OrclFreeDriveLetter -Count 1
            $null = Assert-OrclSafeTarget @target
            Add-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $number -AccessPath "$($mounted):\" -ErrorAction Stop | Out-Null
            $addedLetter = $mounted
        }
        $null = Assert-OrclSafeTarget @target
        $null = Assert-OrclVolumeOwner $DiskNumber $letter 3
        $null = Assert-OrclVolumeOwner $DiskNumber $mounted $number
        Test-OrclCancel
        if ($Action -eq 'RepairBoot') {
            $bcd = "$($mounted):\EFI\Microsoft\Boot\BCD"
            Assert-OrclServicePath $bcd
            if (Test-Path -LiteralPath $bcd) {
                $backup = "$bcd.orcl-$([guid]::NewGuid()).bak"
                [IO.File]::Copy($bcd,$backup)
                Write-OrclEvent log "Backed up BCD to $backup"
            }
            Test-OrclCancel
            $null = Assert-OrclSafeTarget @target
            $null = Assert-OrclVolumeOwner $DiskNumber $letter 3
            $null = Assert-OrclVolumeOwner $DiskNumber $mounted 1
            $null = Invoke-OrclNative (Get-OrclSystemTool 'bcdboot.exe') "$($root)Windows /s $($mounted): /f UEFI"
            $null = Assert-OrclVolumeOwner $DiskNumber $mounted 1
            $null = Invoke-OrclNative (Get-OrclSystemTool 'bcdedit.exe') ('/store "{0}" /enum {{default}}' -f $bcd) -Quiet
            $manager = "$($mounted):\EFI\Microsoft\Boot\bootmgfw.efi"
            if ((Get-OrclPeMachine $manager) -ne $arch) { throw 'Boot manager does not match Windows architecture.' }
            $file = @{arm64='bootaa64.efi'; x64='bootx64.efi'; x86='bootia32.efi'}[$arch]
            $fallback = "$($mounted):\EFI\Boot\$file"
            Assert-OrclServicePath $fallback
            if (-not [IO.File]::Exists($fallback)) {
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($fallback))
                [IO.File]::Copy($manager,$fallback)
            }
            if ((Get-OrclPeMachine $fallback) -ne $arch) { throw 'Fallback boot file architecture mismatch.' }
            return "Disk $DiskNumber boot files repaired and BCD checked."
        }

        $reDir = "$($mounted):\Recovery\WindowsRE"
        $winre = "$reDir\Winre.wim"
        Assert-OrclServicePath $winre
        if (-not [IO.File]::Exists($winre)) {
            $source = "$($root)Windows\System32\Recovery\Winre.wim"
            Assert-OrclServicePath $source
            if (-not [IO.File]::Exists($source)) { throw 'No source Winre.wim is available.' }
            $null = [IO.Directory]::CreateDirectory($reDir)
            $temp = "$winre.$([guid]::NewGuid()).tmp"
            try {
                [IO.File]::Copy($source,$temp)
                $null = Test-OrclRecoveryCopy $source $temp
                [IO.File]::Move($temp,$winre)
            }
            finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        }
        $null = Invoke-OrclNative (Get-OrclSystemTool 'dism.exe') ('/English /Get-WimInfo /WimFile:"{0}"' -f $winre) -Quiet
        $null = Assert-OrclSafeTarget @target
        $null = Assert-OrclVolumeOwner $DiskNumber $letter 3
        $null = Assert-OrclVolumeOwner $DiskNumber $mounted 4
        Test-OrclCancel
        $null = Invoke-OrclNative (Get-OrclSystemTool 'reagentc.exe') "/setreimage /path $reDir /target $($root)Windows"
        return "Disk $DiskNumber Windows Recovery image registered."
    }
    finally {
        if ($addedLetter) {
            try {
                $null = Assert-OrclSafeTarget @target
                $null = Assert-OrclVolumeOwner $DiskNumber $addedLetter $number
                Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $number -AccessPath "$($addedLetter):\" -ErrorAction Stop | Out-Null
            }
            catch { Write-OrclEvent warn "Unable to release temporary drive $addedLetter. Check Disk Management." }
        }
        $guard.Dispose()
    }
}

