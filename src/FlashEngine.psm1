#Requires -Version 5.1
# OrclSSDFlash engine: turns a Surface recovery image into a bootable NVMe SSD.
#
# Pipeline: resolve/extract image -> inspect WIM -> partition target (GPT: EFI, MSR,
# Windows, WinRE) -> DISM apply -> bcdboot -> WinRE registration -> finalize.
# All host-facing output goes through Write-OrclEvent so the same code drives the
# GUI (via a queue) and the CLI (via the console).

Set-StrictMode -Version 2.0

$script:Sink = $null      # ConcurrentQueue[object] when hosted by the GUI
$script:Control = $null   # synchronized hashtable; .Cancel = $true requests a stop
$script:OrclProgressState = $null
$script:LogFile = $null

$script:GptRecovery = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac'
$script:GptRecoveryAttributes = '0x8000000000000001'
$script:ImageFilePattern = '^install\d*\.(wim|esd|swm)$'

#region Host plumbing

function Set-OrclHost {
    param($Sink, $Control, [string]$LogFile)
    $script:Sink = $Sink
    $script:Control = $Control
    $script:LogFile = $LogFile
    if ($LogFile) {
        $dir = Split-Path -Parent $LogFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
}

function Get-OrclAppDataDir {
    Join-Path $env:LOCALAPPDATA 'OrclSSDFlash'
}

function Get-OrclDefaultWorkDir {
    Join-Path (Get-OrclAppDataDir) 'work'
}

function New-OrclLogFilePath {
    Join-Path (Join-Path (Get-OrclAppDataDir) 'logs') ('OrclSSDFlash-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
}

function Write-OrclEvent {
    param(
        [Parameter(Mandatory)][ValidateSet('log', 'cmd', 'status', 'progress', 'warn', 'error', 'data')][string]$Kind,
        [string]$Message,
        [double]$Percent = -1,
        $Data
    )
    if ($Kind -eq 'progress' -and $script:OrclProgressState) {
        $metric = Get-OrclDeploymentProgress -State $script:OrclProgressState -Percent $Percent
        $Percent = $metric.Total
        $Message += $metric.Label
    }
    $evt = [pscustomobject]@{ Kind = $Kind; Message = $Message; Percent = $Percent; Data = $Data; Time = Get-Date }
    if ($script:LogFile -and $Message -and $Kind -ne 'progress') {
        $line = '[{0:HH:mm:ss}] {1,-6} {2}' -f $evt.Time, $Kind.ToUpper(), $Message
        try { [IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine) } catch { }
    }
    if ($script:Sink) { $script:Sink.Enqueue($evt); return }
    switch ($Kind) {
        'progress' {
            $pct = [int][math]::Max(0, [math]::Min(100, $Percent))
            Write-Progress -Activity 'OrclSSDFlash' -Status $Message -PercentComplete $pct
        }
        'status' { Write-Host "==> $Message" -ForegroundColor Cyan }
        'cmd' { Write-Host "PS> $Message" -ForegroundColor Yellow }
        'warn' { Write-Warning $Message }
        'error' { Write-Host "ERROR: $Message" -ForegroundColor Red }
        'data' { }
        default { Write-Host "    $Message" }
    }
}

function Test-OrclCancel {
    if ($script:Control -and $script:Control.Cancel) {
        throw (New-Object System.OperationCanceledException 'Cancelled by user.')
    }
}

function Test-OrclAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-OrclAdmin {
    if (-not (Test-OrclAdmin)) { throw 'Administrator rights are required to partition disks and apply images.' }
}

function Enter-OrclNoSleep {
    if (-not ('Orcl.Power' -as [type])) {
        Add-Type -Namespace Orcl -Name Power -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
    }
    # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
    [void][Orcl.Power]::SetThreadExecutionState([uint32]2147483649)
}

function Exit-OrclNoSleep {
    if ('Orcl.Power' -as [type]) { [void][Orcl.Power]::SetThreadExecutionState([uint32]2147483648) }
}

#endregion

function Get-OrclSum {
    param([object[]]$Items, [string]$Property)
    $sum = [long]0
    foreach ($i in @($Items | Where-Object { $_ })) { $sum += [long]$i.$Property }
    $sum
}

#region Native process runner

# Returns the percentage from a DISM-style progress segment such as
# "[=====      10.0%                ]", or $null when the text is not progress.
function ConvertFrom-OrclProgressLine {
    param([string]$Line)
    if ($Line -match '^\s*\[[=\s]*(\d{1,3}(?:[.,]\d+)?)%[=\s]*\]\s*$') {
        return [double]($Matches[1] -replace ',', '.')
    }
    $null
}

function Invoke-OrclNative {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$Arguments = '',
        [string]$ProgressLabel,
        [switch]$Quiet,
        [switch]$AllowFailure
    )
    Write-OrclEvent cmd "$([IO.Path]::GetFileName($FilePath)) $Arguments"
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    Test-OrclCancel
    $proc = [Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()

    $output = New-Object Text.StringBuilder
    $segment = New-Object Text.StringBuilder
    $buffer = New-Object char[] 4096
    $throttle = @{ Last = -1.0 }

    # DISM redraws its progress bar with bare CRs, so split on CR as well as LF.
    $flush = {
        $text = $segment.ToString().Trim()
        [void]$segment.Clear()
        if (-not $text) { return }
        $pct = ConvertFrom-OrclProgressLine $text
        if ($null -ne $pct) {
            if ($ProgressLabel -and ([math]::Abs($pct - $throttle.Last) -ge 0.5 -or $pct -ge 100)) {
                $throttle.Last = $pct
                Write-OrclEvent progress $ProgressLabel -Percent $pct
            }
            return
        }
        [void]$output.AppendLine($text)
        if (-not $Quiet) { Write-OrclEvent log "  $text" }
    }

    try {
        while ($true) {
            $read = $proc.StandardOutput.ReadAsync($buffer, 0, $buffer.Length)
            while (-not $read.IsCompleted) {
                Test-OrclCancel
                Start-Sleep -Milliseconds 100
            }
            $n = $read.GetAwaiter().GetResult()
            if ($n -eq 0) { break }
            for ($i = 0; $i -lt $n; $i++) {
                $c = $buffer[$i]
                if ($c -eq "`r" -or $c -eq "`n") { . $flush } else { [void]$segment.Append($c) }
            }
            if ($script:Control -and $script:Control.Cancel) {
                Stop-OrclProcessTree $proc
                Test-OrclCancel
            }
        }
        . $flush
        while (-not $proc.WaitForExit(100)) { Test-OrclCancel }
    }
    finally {
        if (-not $proc.HasExited) { Stop-OrclProcessTree $proc }
    }

    $stderr = $errTask.Result
    if ($stderr -and -not $Quiet) {
        foreach ($l in ($stderr -split "`r?`n")) { if ($l.Trim()) { Write-OrclEvent log "  $($l.Trim())" } }
    }
    $result = [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $output.ToString(); Error = $stderr }
    if ($proc.ExitCode -ne 0 -and -not $AllowFailure) {
        $tail = (($output.ToString() + "`n" + $stderr).Trim() -split "`r?`n" | Select-Object -Last 6) -join ' | '
        throw ('{0} failed with exit code {1}: {2}' -f [IO.Path]::GetFileName($FilePath), $proc.ExitCode, $tail)
    }
    $result
}

# Kills a process and its children (DISM hands work to DismHost.exe) and waits for them.
function Stop-OrclProcessTree {
    param([Parameter(Mandatory)][Diagnostics.Process]$Process)
    try {
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($Process.Id)" -ErrorAction SilentlyContinue)
        & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $Process.Id /T /F 2>&1 | Out-Null
        [void]$Process.WaitForExit(15000)
        foreach ($c in $children) {
            try { [void](Get-Process -Id $c.ProcessId -ErrorAction Stop).WaitForExit(15000) } catch { }
        }
    }
    catch { }
}

function Get-OrclSystemTool {
    param([Parameter(Mandatory)][string]$Name)
    $path = Join-Path $env:SystemRoot "System32\$Name"
    if (-not (Test-Path -LiteralPath $path)) { throw "Required tool not found: $path" }
    $path
}

#endregion

#region Image source

# Lists install image entries inside a recovery ZIP (install.wim/.esd or the
# install*.swm split set), preferring the copy under "sources/".
function Find-OrclZipImageEntry {
    param([Parameter(Mandatory)][string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $hits = @($zip.Entries | Where-Object { $_.Name -match $script:ImageFilePattern } | ForEach-Object {
                [pscustomobject]@{
                    FullName  = $_.FullName
                    Name      = $_.Name
                    Directory = ($_.FullName.Substring(0, $_.FullName.Length - $_.Name.Length)).TrimEnd('/', '\')
                    Length    = $_.Length
                }
            })
    }
    finally { $zip.Dispose() }
    if (-not $hits) { throw "No install.wim / install.esd / install.swm found inside '$ZipPath'. Is this a Surface recovery image ZIP?" }

    $dirs = @($hits | Select-Object -ExpandProperty Directory -Unique)
    $dir = $dirs | Where-Object { $_ -match '(^|[/\\])sources$' } | Select-Object -First 1
    if (-not $dir) { $dir = $dirs[0] }
    $selected = @($hits | Where-Object { $_.Directory -eq $dir } | Sort-Object Name)
    if (@($selected | Group-Object Name | Where-Object Count -gt 1).Count) { throw 'Duplicate install filenames in archive.' }
    $selected
}

# Picks the primary image file (and SWM pattern) from a set of file names.
function Select-OrclImageFile {
    param([Parameter(Mandatory)][string[]]$Paths)
    $names = $Paths | ForEach-Object { [pscustomobject]@{ Path = $_; Name = [IO.Path]::GetFileName($_) } }
    foreach ($ext in 'wim', 'esd') {
        $hit = $names | Where-Object { $_.Name -ieq "install.$ext" } | Select-Object -First 1
        if ($hit) { return [pscustomobject]@{ ImageFile = $hit.Path; SwmPattern = $null } }
    }
    $first = $names | Where-Object { $_.Name -ieq 'install.swm' } | Select-Object -First 1
    if ($first) {
        $dir = Split-Path -Parent $first.Path
        return [pscustomobject]@{ ImageFile = $first.Path; SwmPattern = (Join-Path $dir 'install*.swm') }
    }
    throw 'Could not identify the primary install image (expected install.wim, install.esd or install.swm).'
}

function Expand-OrclZipImage {
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$Destination
    )
    $entries = Find-OrclZipImageEntry -ZipPath $ZipPath
    $total = Get-OrclSum $entries Length
    if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }

    $pending = @($entries | Where-Object {
            $target = Join-Path $Destination $_.Name
            -not ((Test-Path -LiteralPath $target) -and (Get-Item -LiteralPath $target).Length -eq $_.Length)
        })
    $needed = Get-OrclSum $pending Length
    if ($needed -gt 0) {
        $free = $null
        try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Destination)))).AvailableFreeSpace }
        catch { Write-OrclEvent warn "Cannot check free space on $Destination; continuing." }
        if ($null -ne $free -and $free -lt ($needed + 512MB)) {
            throw ('Not enough free space in {0}: need {1:N1} GB, have {2:N1} GB. Choose another work folder.' -f $Destination, (($needed + 512MB) / 1GB), ($free / 1GB))
        }
    }

    Write-OrclEvent log ('Image files in ZIP: {0} ({1:N2} GB)' -f (($entries | ForEach-Object Name) -join ', '), ($total / 1GB))
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    $done = [long]0
    $lastPct = -1.0
    $buffer = New-Object byte[] (4MB)
    try {
        foreach ($e in $entries) {
            $target = Join-Path $Destination $e.Name
            if ($pending -notcontains $e) {
                Write-OrclEvent log "Already extracted: $($e.Name)"
                $done += $e.Length
                continue
            }
            Write-OrclEvent cmd "[ZipFile]::OpenRead('$ZipPath').GetEntry('$($e.FullName)') -> '$target'"
            $partial = "$target.partial"
            $in = $zip.GetEntry($e.FullName).Open()
            $out = $null
            try {
                $out = [IO.File]::Create($partial)
                while (($n = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $out.Write($buffer, 0, $n)
                    $done += $n
                    $pct = if ($total -gt 0) { 100.0 * $done / $total } else { 100.0 }
                    if ($pct - $lastPct -ge 0.5) {
                        $lastPct = $pct
                        Write-OrclEvent progress ('Extracting image ({0:N1} / {1:N1} GB)' -f ($done / 1GB), ($total / 1GB)) -Percent $pct
                        Test-OrclCancel
                    }
                }
            }
            finally {
                if ($out) { $out.Dispose() }
                $in.Dispose()
            }
            if ((Get-Item -LiteralPath $partial).Length -ne $e.Length) { throw "Incomplete image: $($e.Name)" }
            Move-Item -LiteralPath $partial -Destination $target -Force
        }
    }
    finally { $zip.Dispose() }
    @($entries | ForEach-Object { Join-Path $Destination $_.Name })
}

# Parses "Key : Value" output of DISM /Get-WimInfo (English) into one object per index.
function ConvertFrom-OrclDismInfo {
    param([string]$Text)
    $records = New-Object System.Collections.ArrayList
    $current = $null
    $inLanguages = $false
    foreach ($raw in ($Text -split "`r?`n")) {
        if ($inLanguages -and $current -and $raw -match '^\s+(\S+)(\s+\(Default\))?\s*$') {
            [void]$current.Languages.Add($Matches[1])
            continue
        }
        $inLanguages = $false
        if ($raw -notmatch '^(?<k>[A-Za-z][A-Za-z ]*?)\s+:\s?(?<v>.*)$') { continue }
        $key = $Matches['k'].Trim()
        $value = $Matches['v'].Trim()
        if ($key -eq 'Index') {
            $current = [ordered]@{ Index = [int]$value; Languages = (New-Object System.Collections.ArrayList) }
            [void]$records.Add($current)
            continue
        }
        if (-not $current) { continue }
        if ($key -eq 'Languages') { $inLanguages = $true; continue }
        $current[$key] = $value
    }
    foreach ($r in $records) {
        $size = [long]0
        if ($r.Contains('Size')) { $size = [long](($r['Size'] -replace '[^\d]', '') -as [long]) }
        $version = if ($r.Contains('Version')) { $r['Version'] } else { '' }
        if ($version -and $r.Contains('ServicePack Build')) { $version = "$version.$($r['ServicePack Build'])" }
        [pscustomobject]@{
            Index        = $r.Index
            Name         = if ($r.Contains('Name')) { $r['Name'] } else { "Image $($r.Index)" }
            Description  = if ($r.Contains('Description')) { $r['Description'] } else { '' }
            SizeBytes    = $size
            Architecture = if ($r.Contains('Architecture')) { $r['Architecture'] } else { '' }
            Version      = $version
            Edition      = if ($r.Contains('Edition')) { $r['Edition'] } else { '' }
            Languages    = @($r.Languages)
        }
    }
}

function Get-OrclImageInfo {
    param([Parameter(Mandatory)][string]$ImageFile)
    $dism = Get-OrclSystemTool 'Dism.exe'
    $summary = Invoke-OrclNative $dism "/English /Get-WimInfo /WimFile:`"$ImageFile`""
    $images = @(ConvertFrom-OrclDismInfo $summary.Output)
    if (-not $images) { throw "DISM reported no images in $ImageFile" }
    foreach ($img in $images) {
        Test-OrclCancel
        $detail = Invoke-OrclNative $dism "/English /Get-WimInfo /WimFile:`"$ImageFile`" /Index:$($img.Index)"
        $d = @(ConvertFrom-OrclDismInfo $detail.Output) | Select-Object -First 1
        if (-not $d) { $d = $img }
        $label = '{0}: {1}' -f $d.Index, $d.Name
        if ($d.Architecture) { $label += " ($($d.Architecture))" }
        if ($d.Version) { $label += " $($d.Version)" }
        $d | Add-Member -NotePropertyName Label -NotePropertyValue $label -PassThru
    }
}

# Resolves a ZIP, folder, or image file into a ready-to-apply image and reads its metadata.
function Initialize-OrclImageSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$WorkDir = (Get-OrclDefaultWorkDir)
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "Image source not found: $Path" }
    $item = Get-Item -LiteralPath $Path
    $extracted = $false
    $extractDir = $null
    $paths = @()

    if ($item.PSIsContainer) {
        Write-OrclEvent status "Searching $Path for install image"
        $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match $script:ImageFilePattern })
        if (-not $files) { throw "No install.wim / install.esd / install.swm found under '$Path'." }
        $preferred = @($files | Where-Object { $_.DirectoryName -match '[\\/]sources$' })
        if ($preferred) { $files = $preferred }
        $dir = $files[0].DirectoryName
        $sel = Select-OrclImageFile -Paths @($files | Where-Object { $_.DirectoryName -eq $dir } | ForEach-Object FullName)
    }
    elseif ($item.Extension -ieq '.zip') {
        # Isolate archives even when two ZIPs share the same filename and length.
        $extractDir = Join-Path $WorkDir ('OrclImage-' + [guid]::NewGuid().ToString('N'))
        Write-OrclEvent status 'Extracting install image from recovery ZIP'
        $expected = @(Find-OrclZipImageEntry $item.FullName | ForEach-Object { Join-Path $extractDir $_.Name })
        try {
            $paths = Expand-OrclZipImage -ZipPath $item.FullName -Destination $extractDir
            $sel = Select-OrclImageFile -Paths $paths
        }
        catch {
            Remove-OrclExtractedImage @{Extracted=$true; ExtractDir=$extractDir; ExtractedFiles=$expected}
            throw
        }
        $extracted = $true
    }
    elseif ($item.Name -match '\.(wim|esd|swm)$') {
        $sel = if ($item.Extension -ieq '.swm') {
            $first = $item.FullName
            if ($item.BaseName -match '^(.*?)(\d+)$') {
                $base = Join-Path $item.DirectoryName ($Matches[1] + '.swm')
                if (Test-Path -LiteralPath $base -PathType Leaf) { $first = $base }
            }
            $stem = [IO.Path]::GetFileNameWithoutExtension($first)
            [pscustomobject]@{ ImageFile = $first; SwmPattern = (Join-Path $item.DirectoryName "$stem*.swm") }
        }
        else { [pscustomobject]@{ ImageFile = $item.FullName; SwmPattern = $null } }
    }
    else { throw "Unsupported image source '$($item.Name)'. Use the Surface recovery .zip, its extracted folder, or a .wim/.esd/.swm file." }

    Write-OrclEvent status 'Reading image metadata'
    Write-OrclEvent log "Image file: $($sel.ImageFile)"
    try { $images = @(Get-OrclImageInfo -ImageFile $sel.ImageFile) }
    catch {
        if ($extracted) { Remove-OrclExtractedImage @{Extracted=$true; ExtractDir=$extractDir; ExtractedFiles=$paths} }
        throw
    }
    foreach ($i in $images) { Write-OrclEvent log "Found $($i.Label), $([math]::Round($i.SizeBytes / 1GB, 1)) GB" }
    [pscustomobject]@{
        SourcePath = $item.FullName
        ImageFile  = $sel.ImageFile
        SwmPattern = $sel.SwmPattern
        Extracted  = $extracted
        ExtractDir = $extractDir
        ExtractedFiles = @($paths)
        Images     = $images
    }
}

#endregion

#region Recovery image finder

# Guesses model / architecture / Windows build from a recovery image file or folder name.
function ConvertFrom-OrclImageName {
    param([string]$Name)
    $model = ''
    if ($Name -match 'Surface[\s_.-]*(Laptop|Pro|Go|Book|Studio)[\s_.-]*(SE|Go|\d+)?') {
        $model = ('Surface {0} {1}' -f $Matches[1], $Matches[2]).Trim()
    }
    $arch = ''
    if ($Name -match '(?i)(arm64|aarch64|[_\-.\s]arm[_\-.\s]|snapdragon|_qc_|_sq\d)') { $arch = 'arm64' }
    elseif ($Name -match '(?i)(x64|amd64|intel|_x86)') { $arch = 'x64' }
    $build = ''
    if ($Name -match '(?<!\d)(2[0-9]{4})(?!\d)') { $build = $Matches[1] }
    [pscustomobject]@{ Model = $model; Architecture = $arch; Build = $build }
}

function Get-OrclImageSearchRoot {
    $roots = New-Object System.Collections.ArrayList
    $known = @()
    try { $known += (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path } catch { }
    $known += @((Join-Path $env:USERPROFILE 'Downloads'), [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments'), (Get-OrclDefaultWorkDir))
    foreach ($p in ($known | Where-Object { $_ } | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $p) { [void]$roots.Add([pscustomobject]@{ Path = $p; Depth = 3 }) }
    }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.IsReady -and ([string]$d.DriveType -in 'Fixed', 'Removable')) {
            [void]$roots.Add([pscustomobject]@{ Path = $d.RootDirectory.FullName; Depth = 2 })
        }
    }
    $roots
}

# Lists recovery image candidates (ZIPs, extracted folders, recovery USB drives).
function Find-OrclRecoveryImage {
    [CmdletBinding()]
    param([object[]]$Roots = (Get-OrclImageSearchRoot))
    $skip = '^(Windows|Program Files.*|ProgramData|\$Recycle\.Bin|System Volume Information|AppData|node_modules|\.git)$'
    $recall = 0x400000 -bor 0x40000 -bor 0x1000   # RECALL_ON_DATA_ACCESS | RECALL_ON_OPEN | OFFLINE
    $seen = @{}
    $results = New-Object System.Collections.ArrayList

    foreach ($root in $Roots) {
        $queue = New-Object System.Collections.Queue
        $queue.Enqueue(@($root.Path, 0))
        while ($queue.Count) {
            $pair = $queue.Dequeue()
            $dir = $pair[0]; $depth = $pair[1]
            Test-OrclCancel

            # Extracted image folder or recovery USB drive.
            foreach ($rel in 'sources\install.swm', 'sources\install.wim', 'sources\install.esd') {
                $img = Join-Path $dir $rel
                if ((Test-Path -LiteralPath $img) -and -not $seen.ContainsKey($dir.ToLower())) {
                    $seen[$dir.ToLower()] = $true
                    $label = Split-Path -Leaf $dir.TrimEnd('\')
                    if (-not $label) { $label = $dir }
                    $vol = $null
                    if ($dir -match '^[A-Za-z]:\\?$') {
                        try { $vol = (Get-Volume -DriveLetter $dir[0] -ErrorAction Stop).FileSystemLabel } catch { }
                    }
                    $info = ConvertFrom-OrclImageName "$label $vol"
                    $size = Get-OrclSum @(Get-ChildItem -LiteralPath (Join-Path $dir 'sources') -Filter 'install*' -File -ErrorAction SilentlyContinue) Length
                    [void]$results.Add([pscustomobject]@{
                            Path = $dir; Name = $(if ($vol) { "$vol ($dir)" } else { $label }); Kind = 'Folder'
                            SizeBytes = $size; Modified = (Get-Item -LiteralPath $img).LastWriteTime
                            Model = $info.Model; Architecture = $info.Architecture; Build = $info.Build
                            Valid = $true; Note = "Contains $rel"
                        })
                    break
                }
            }

            try { $entries = [IO.Directory]::EnumerateFileSystemEntries($dir) } catch { continue }
            try {
                foreach ($e in $entries) {
                    $leaf = [IO.Path]::GetFileName($e)
                    $attr = $null
                    try { $attr = [IO.File]::GetAttributes($e) } catch { continue }
                    if ($attr -band [IO.FileAttributes]::Directory) {
                        if ($depth -lt $root.Depth -and $leaf -notmatch $skip -and -not ($attr -band [IO.FileAttributes]::ReparsePoint)) {
                            $queue.Enqueue(@($e, ($depth + 1)))
                        }
                        continue
                    }
                    if ($leaf -notmatch '\.zip$') { continue }
                    $fi = New-Object IO.FileInfo $e
                    if ($leaf -notmatch '(?i)surface|recovery' -and $fi.Length -lt 3GB) { continue }
                    if ($seen.ContainsKey($e.ToLower())) { continue }
                    $seen[$e.ToLower()] = $true
                    $info = ConvertFrom-OrclImageName $leaf
                    $valid = $false
                    $note = ''
                    if (([long]$attr) -band $recall) {
                        $note = 'Cloud-only OneDrive file - make it "Always keep on this device" first'
                    }
                    else {
                        try {
                            $hits = @(Find-OrclZipImageEntry -ZipPath $e)
                            $valid = $true
                            $note = 'Contains ' + (($hits | ForEach-Object Name) -join ', ')
                        }
                        catch { $note = 'Not a Windows recovery image' }
                    }
                    if (-not $valid -and $leaf -notmatch '(?i)surface') { continue }
                    [void]$results.Add([pscustomobject]@{
                            Path = $e; Name = $leaf; Kind = 'ZIP'; SizeBytes = $fi.Length; Modified = $fi.LastWriteTime
                            Model = $info.Model; Architecture = $info.Architecture; Build = $info.Build
                            Valid = $valid; Note = $note
                        })
                }
            }
            catch { }
        }
    }
    $results | Sort-Object @{ Expression = 'Valid'; Descending = $true }, @{ Expression = 'Modified'; Descending = $true }
}

#endregion

#region Microsoft download (Edge + DevTools protocol)
#
# Microsoft only serves recovery images to signed-in users who enter a device serial.
# We open Microsoft's own page in a dedicated Edge window (the user signs in there; this
# code never sees credentials), then drive the product/serial form and the download over
# the Chrome DevTools Protocol.

$script:MsRecoveryUrl = 'https://support.microsoft.com/en-us/surface-recovery-image'

$script:CdpSource = @'
using System;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Diagnostics;
using System.IO;
using System.Net.WebSockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace Orcl
{
    public sealed class CdpSocket : IDisposable
    {
        private readonly ClientWebSocket _ws = new ClientWebSocket();
        private readonly object _sendLock = new object();
        private int _id;
        public readonly ConcurrentQueue<string> Inbox = new ConcurrentQueue<string>();
        public readonly ConcurrentQueue<string> Events = new ConcurrentQueue<string>();
        public string Error;

        public CdpSocket(string url)
        {
            _ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
            if (!_ws.ConnectAsync(new Uri(url), CancellationToken.None).Wait(15000))
                throw new TimeoutException("Timed out connecting to " + url);
            Task.Run(() => ReceiveLoop());
        }

        public bool IsOpen { get { return _ws.State == WebSocketState.Open; } }

        private async Task ReceiveLoop()
        {
            byte[] buf = new byte[1 << 16];
            MemoryStream ms = new MemoryStream();
            try
            {
                while (_ws.State == WebSocketState.Open)
                {
                    WebSocketReceiveResult r = await _ws.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None);
                    if (r.MessageType == WebSocketMessageType.Close) break;
                    ms.Write(buf, 0, r.Count);
                    if (r.EndOfMessage)
                    {
                        Inbox.Enqueue(Encoding.UTF8.GetString(ms.ToArray()));
                        ms.SetLength(0);
                    }
                }
            }
            catch (Exception ex) { Error = ex.Message; }
        }

        // Sends a command built by the caller around {0} = id; returns the raw response JSON.
        public string Call(string jsonTemplate, int timeoutMs)
        {
            int id = Interlocked.Increment(ref _id);
            string json = jsonTemplate.Replace("\"__ID__\"", id.ToString());
            lock (_sendLock)
            {
                _ws.SendAsync(new ArraySegment<byte>(Encoding.UTF8.GetBytes(json)), WebSocketMessageType.Text, true, CancellationToken.None).Wait(15000);
            }
            Regex idRx = new Regex("^\\{\"id\":(\\d+)");
            Stopwatch sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs)
            {
                string m;
                if (Inbox.TryDequeue(out m))
                {
                    Match mm = idRx.Match(m);
                    if (!mm.Success) { Events.Enqueue(m); continue; }
                    if (int.Parse(mm.Groups[1].Value) == id) return m;
                    continue;
                }
                if (!IsOpen) throw new InvalidOperationException("The Microsoft window was closed.");
                Thread.Sleep(15);
            }
            throw new TimeoutException("DevTools call timed out.");
        }

        // Moves pending event messages from the inbox to Events.
        public void Pump()
        {
            string m;
            while (Inbox.TryDequeue(out m)) { if (!m.StartsWith("{\"id\":")) Events.Enqueue(m); }
        }

        public void Dispose()
        {
            try { _ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(2000); } catch { }
            _ws.Dispose();
        }
    }

    // Starts a program with the desktop shell's (non-elevated) token, so a browser opened by
    // this elevated app never runs with administrator rights.
    public static class Unelevated
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
        {
            public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
            public int dwX; public int dwY; public int dwXSize; public int dwYSize; public int dwXCountChars;
            public int dwYCountChars; public int dwFillAttribute; public int dwFlags; public short wShowWindow;
            public short cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

        [DllImport("user32.dll")] private static extern IntPtr GetShellWindow();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool DuplicateTokenEx(IntPtr token, uint access, IntPtr attributes, int impersonationLevel, int tokenType, out IntPtr newToken);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessWithTokenW(IntPtr token, uint logonFlags, string application, string commandLine,
            uint creationFlags, IntPtr environment, string currentDirectory, ref STARTUPINFO startupInfo, out PROCESS_INFORMATION processInfo);
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

        public static int Start(string exe, string arguments)
        {
            IntPtr shell = GetShellWindow();
            if (shell == IntPtr.Zero) throw new InvalidOperationException("No desktop shell (Explorer) is running.");
            uint pid;
            GetWindowThreadProcessId(shell, out pid);
            IntPtr process = OpenProcess(0x1000, false, pid);
            if (process == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            IntPtr token = IntPtr.Zero, primary = IntPtr.Zero;
            try
            {
                if (!OpenProcessToken(process, 0x000A, out token)) throw new Win32Exception(Marshal.GetLastWin32Error());
                using (System.Security.Principal.WindowsIdentity shellUser = new System.Security.Principal.WindowsIdentity(token),
                       me = System.Security.Principal.WindowsIdentity.GetCurrent())
                {
                    if (shellUser.User != me.User)
                        throw new InvalidOperationException("OrclSSDFlash was started with a different administrator account than the signed-in user. Sign in to Windows with the account that runs OrclSSDFlash to use the Microsoft download.");
                }
                if (!DuplicateTokenEx(token, 0x018B, IntPtr.Zero, 2, 1, out primary)) throw new Win32Exception(Marshal.GetLastWin32Error());
                STARTUPINFO si = new STARTUPINFO();
                si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
                PROCESS_INFORMATION pi;
                if (!CreateProcessWithTokenW(primary, 0, exe, "\"" + exe + "\" " + arguments, 0, IntPtr.Zero, null, ref si, out pi))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                return pi.dwProcessId;
            }
            finally
            {
                if (primary != IntPtr.Zero) CloseHandle(primary);
                if (token != IntPtr.Zero) CloseHandle(token);
                CloseHandle(process);
            }
        }
    }
}
'@

function Initialize-OrclCdp {
    if (-not ('Orcl.CdpSocket' -as [type])) {
        Add-Type -TypeDefinition $script:CdpSource -ReferencedAssemblies System, System.Core
    }
}

function Invoke-OrclCdp {
    param(
        [Parameter(Mandatory)]$Socket,
        [Parameter(Mandatory)][string]$Method,
        [hashtable]$Params = @{},
        [int]$TimeoutMs = 15000
    )
    $body = @{ id = '__ID__'; method = $Method; params = $Params } | ConvertTo-Json -Depth 10 -Compress
    $raw = $Socket.Call($body, $TimeoutMs)
    $resp = $raw | ConvertFrom-Json
    if ($resp.PSObject.Properties['error'] -and $resp.error) { throw "DevTools $Method failed: $($resp.error.message)" }
    $resp.result
}

# Runs JavaScript in the page and returns its (JSON-serializable) value.
function Invoke-OrclPageScript {
    param([Parameter(Mandatory)]$Socket, [Parameter(Mandatory)][string]$Expression)
    $r = Invoke-OrclCdp $Socket 'Runtime.evaluate' @{ expression = $Expression; returnByValue = $true; awaitPromise = $true }
    if ($r.PSObject.Properties['exceptionDetails'] -and $r.exceptionDetails) {
        throw "Page script failed: $($r.exceptionDetails.text)"
    }
    if ($r.result.PSObject.Properties['value']) { $r.result.value } else { $null }
}

function ConvertTo-OrclJsString {
    param([string]$Text)
    # JSON string literals are valid JavaScript string literals.
    ConvertTo-Json -InputObject ([string]$Text) -Compress
}

function Get-OrclEdgePath {
    $candidates = @()
    try { $candidates += (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe' -ErrorAction Stop).'(default)' } catch { }
    $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe')
    $candidates += (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
    $hit = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $hit) { throw 'Microsoft Edge was not found. It is needed to sign in to Microsoft and download the image.' }
    $hit
}

function Get-OrclEdgeProfileDir { Join-Path (Get-OrclAppDataDir) 'msedge-profile' }

function Remove-OrclEdgeProfile {
    $dir = Get-OrclEdgeProfileDir
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop }
}

function Start-OrclEdgeSession {
    param([string]$Url = $script:MsRecoveryUrl)
    Initialize-OrclCdp
    $edge = Get-OrclEdgePath
    $profileDir = Get-OrclEdgeProfileDir
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    $portFile = Join-Path $profileDir 'DevToolsActivePort'
    Remove-Item -LiteralPath $portFile -Force -ErrorAction SilentlyContinue

    $edgeArgs = @(
        "--user-data-dir=`"$profileDir`"", '--remote-debugging-port=0', '--no-first-run',
        '--no-default-browser-check', '--disable-features=msEdgeSidebarV2', '--window-size=1100,900', "--app=$Url"
    ) -join ' '
    Write-OrclEvent cmd "msedge.exe $edgeArgs   (started without administrator rights)"
    $edgePid = if (Test-OrclAdmin) { [Orcl.Unelevated]::Start($edge, $edgeArgs) }
    else { (Start-Process -FilePath $edge -ArgumentList $edgeArgs -PassThru).Id }

    # Wait for a complete DevToolsActivePort file: "<port>\n/devtools/browser/<id>".
    $deadline = (Get-Date).AddSeconds(30)
    $port = 0
    $browserPath = $null
    while (-not $browserPath) {
        try {
            $lines = @([IO.File]::ReadAllLines($portFile))
            if ($lines.Count -ge 2 -and [int]::TryParse($lines[0], [ref]$port) -and $port -gt 0 -and $lines[1] -like '/devtools/browser/*') {
                $browserPath = $lines[1]
            }
        }
        catch { }
        if (-not $browserPath) {
            if ((Get-Date) -gt $deadline) { throw 'Edge did not start its DevTools endpoint. Close other OrclSSDFlash Edge windows and try again.' }
            Test-OrclCancel
            Start-Sleep -Milliseconds 300
        }
    }
    $browserWs = "ws://127.0.0.1:$port$browserPath"

    $page = $null
    $deadline = (Get-Date).AddSeconds(20)
    while (-not $page) {
        try {
            $targets = Invoke-RestMethod -Uri "http://127.0.0.1:$port/json/list" -UseBasicParsing -TimeoutSec 5
            $page = @($targets | Where-Object { $_.type -eq 'page' }) | Select-Object -First 1
        }
        catch { }
        if (-not $page) {
            if ((Get-Date) -gt $deadline) { throw 'Could not find the Microsoft page in Edge.' }
            Start-Sleep -Milliseconds 400
        }
    }
    [pscustomobject]@{
        ProcessId = $edgePid
        Port      = $port
        Browser = New-Object Orcl.CdpSocket $browserWs
        Page    = New-Object Orcl.CdpSocket $page.webSocketDebuggerUrl
    }
}

$script:MsStateScript = @'
(() => {
  const q = s => document.querySelector(s);
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const visible = e => !!(e && (e.offsetWidth || e.offsetHeight || e.getClientRects().length));
  const sel = q('#product-name-select');
  const form = q('#product-serial-form');
  const links = [...document.querySelectorAll('#ajax-html a[href]')].map(a => {
    const row = a.closest('tr, li, [role=row], .ocpSection, div');
    return { text: clean(a.innerText || a.textContent), href: a.href, context: clean(row ? row.innerText : '').slice(0, 300) };
  }).filter(l => /^https?:/i.test(l.href));
  const err = q('#error-message');
  const signIn = [...document.querySelectorAll('a, button')].some(e => /^\s*sign in\s*$/i.test(e.textContent || '') && visible(e));
  return JSON.stringify({
    url: location.href,
    host: location.host,
    products: sel ? [...sel.options].map(o => ({ value: o.value, text: clean(o.text) })) : [],
    product: sel ? sel.value : '',
    formReady: !!form,
    serialVisible: !!(form && visible(form)),
    links: links,
    results: clean((q('#ajax-html') || {}).innerText || '').slice(0, 1500),
    error: err && !err.hidden ? clean(err.textContent) : '',
    signInVisible: signIn
  });
})()
'@

function Get-OrclMsPageState {
    param([Parameter(Mandatory)]$Page)
    $json = Invoke-OrclPageScript $Page $script:MsStateScript
    if (-not $json) { return $null }
    $state = $json | ConvertFrom-Json
    $onSupport = $state.host -eq 'support.microsoft.com'
    if (-not $onSupport) {
        # Never trust forms or links from any other site.
        $state.products = @(); $state.links = @(); $state.formReady = $false; $state.results = ''; $state.error = ''
    }
    $phase = if ($onSupport -and ($state.formReady -or @($state.products).Count)) { 'ready' }
    elseif ($state.host -match '^(login\.live\.com|login\.microsoftonline\.com|account\.live\.com|account\.microsoft\.com|signup\.live\.com)$') { 'signing-in' }
    elseif ($onSupport -and $state.signInVisible) { 'signed-out' }
    elseif (-not $onSupport -and $state.host) { 'elsewhere' }
    else { 'loading' }
    $state | Add-Member -NotePropertyName Phase -NotePropertyValue $phase -PassThru | Add-Member -NotePropertyName Json -NotePropertyValue $json -PassThru
}

# Picks the best product option for the device (Surface Laptop 7 on Snapdragon by default).
function Select-OrclMsProduct {
    param([object[]]$Products, [string]$Arch = 'arm64', [string]$Model = 'Laptop 7')
    $modelWord = ($Model -split ' ')[0].ToLower()
    $modelNum = ($Model -split ' ' | Select-Object -Last 1)
    $best = $null
    $bestScore = 0
    foreach ($p in @($Products)) {
        if (-not $p.value) { continue }
        $t = ([string]$p.text).ToLower()
        $score = 0
        if ($t -match "surface\s+$modelWord") { $score += 10 }
        if ($t -match "$modelWord\s*(go|studio|se|book)") { $score -= 30 }
        if ($t -match "(\b$modelNum(st|nd|rd|th)?\b)") { $score += 10 }
        if ($Arch -eq 'arm64') {
            if ($t -match 'snapdragon|arm') { $score += 5 }
            if ($t -match 'intel') { $score -= 15 }
        }
        elseif ($Arch -eq 'x64' -and $t -match 'snapdragon|arm') { $score -= 15 }
        if ($score -gt $bestScore) { $bestScore = $score; $best = $p }
    }
    if ($bestScore -ge 20) { $best.value } else { $null }
}

function Invoke-OrclMsSearch {
    param([Parameter(Mandatory)]$Page, [string]$ProductValue, [Parameter(Mandatory)][string]$Serial)
    if ($ProductValue) {
        $js = "(v => { const s = document.querySelector('#product-name-select'); if (!s) return 'noselect'; s.value = v; " +
        "s.dispatchEvent(new Event('change', { bubbles: true })); if (window.jQuery) jQuery(s).trigger('change'); return 'ok'; })($(ConvertTo-OrclJsString $ProductValue))"
        $r = Invoke-OrclPageScript $Page $js
        Write-OrclEvent log "  product select: $r"
        Start-Sleep -Milliseconds 1200
    }
    $js = @"
(serial => {
  const form = document.querySelector('#product-serial-form');
  if (!form) return 'Serial form not found - finish signing in first.';
  const input = form.querySelector('input[type=text], input[type=search], input:not([type])') ||
                [...form.querySelectorAll('input')].find(i => !/hidden|submit|checkbox|radio|button/i.test(i.type));
  if (!input) return 'Serial field not found on the page.';
  input.focus();
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
  setter.call(input, serial);
  input.dispatchEvent(new Event('input', { bubbles: true }));
  input.dispatchEvent(new Event('change', { bubbles: true }));
  const btn = form.querySelector('[type=submit], button');
  if (btn && !btn.disabled) { btn.click(); return 'submitted'; }
  if (form.requestSubmit) { form.requestSubmit(); return 'submitted'; }
  return 'Submit button not found.';
})($(ConvertTo-OrclJsString $Serial))
"@
    $r = Invoke-OrclPageScript $Page $js
    Write-OrclEvent log "  serial form: $r"
    if ($r -ne 'submitted') { throw $r }
}

function Get-OrclSafeFileName {
    param([string]$Name, [Parameter(Mandatory)][string]$Fallback)
    $n = [string]$Name
    foreach ($c in [IO.Path]::GetInvalidFileNameChars()) { $n = $n.Replace([string]$c, '_') }
    $n = $n.Trim().TrimEnd('.', ' ')
    if ($n -notmatch '^[\w.\- ()]+\.zip$' -or $n -match '^(CON|PRN|AUX|NUL|COM\d|LPT\d)(\.|$)' -or $n -match '^\.') { $n = $Fallback }
    $n
}

# Long-running session: Edge window + command loop. Commands arrive through
# $script:Control.Commands (ConcurrentQueue of @{ Name; ... }).
function Write-OrclDownloadState {
    param([hashtable]$Transfer, [long]$Received, [long]$Total, [string]$State, [switch]$CanPause)
    $now = [datetime]::UtcNow
    if (-not $Transfer['Tick'] -or $State -eq 'paused') {
        $Transfer.Tick = $now
        $Transfer.Bytes = $Received
        $Transfer.Speed = 0.0
    }
    $seconds = ($now - $Transfer.Tick).TotalSeconds
    if ($seconds -ge 1) {
        $Transfer.Speed = [math]::Max(0.0, ($Received - $Transfer.Bytes) / $seconds)
        $Transfer.Bytes = $Received
        $Transfer.Tick = $now
    }
    $eta = -1
    if ($Transfer.Speed -gt 0 -and $Total -gt $Received) {
        $eta = [math]::Ceiling(($Total - $Received) / $Transfer.Speed)
    }
    Write-OrclEvent data 'ms-download' -Data ([pscustomobject]@{
        Name = $Transfer.Name; Received = $Received; Total = $Total; State = $State
        CanPause = [bool]$CanPause; SpeedBps = $Transfer.Speed; EtaSeconds = $eta
    })
}

function Test-OrclRecoveryUrl {
    param([string]$Url)
    $uri = $null
    [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -and
        $uri.Scheme -eq 'https' -and $uri.IsDefaultPort -and -not $uri.UserInfo -and
        $uri.Host -match '(^|\.)microsoft\.com$'
}

function Test-OrclDownloadCancel {
    Test-OrclCancel
    if ($script:Control -and $script:Control.ContainsKey('Commands') -and $script:Control.Commands) {
        $next = $null
        while ($script:Control.Commands.TryPeek([ref]$next) -and $next.Name -in 'show','pause-download','resume-download') {
            # During verification a stale pause/show command must not hide a cancel.
            [void]$script:Control.Commands.TryDequeue([ref]$next)
        }
        if ($script:Control.Commands.TryPeek([ref]$next) -and $next.Name -eq 'cancel-download') {
            [void]$script:Control.Commands.TryDequeue([ref]$next)
            throw [OperationCanceledException]::new('Download cancelled.')
        }
    }
}

function Get-OrclVerifiedDownload {
    param([string]$Path, [string]$ExpectedHash)
    $bytes = New-Object byte[] (1MB)
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($count = $stream.Read($bytes, 0, $bytes.Length)) -gt 0) {
            Test-OrclDownloadCancel
            [void]$sha.TransformBlock($bytes, 0, $count, $null, 0)
        }
        [void]$sha.TransformFinalBlock($bytes, 0, 0)
        $digest = [BitConverter]::ToString($sha.Hash).Replace('-', '')
        if ($ExpectedHash -and $digest -ne $ExpectedHash) { throw 'SHA-256 mismatch. The image was not accepted.' }
        $entries = @(Find-OrclZipImageEntry -ZipPath $Path)
        if (-not ($entries | Where-Object Name -Match '^install\.(swm|esd|wim)$')) { throw 'Missing primary install image.' }
        $archive = [IO.Compression.ZipFile]::OpenRead($Path)
        try {
            foreach ($entry in $archive.Entries) {
                Test-OrclDownloadCancel
                $reader = $entry.Open()
                try {
                    $length = [long]0
                    while (($count = $reader.Read($bytes, 0, $bytes.Length)) -gt 0) {
                        Test-OrclDownloadCancel
                        $length += $count
                        if ($length -gt $entry.Length) { throw 'ZIP length mismatch.' }
                    }
                    if ($length -ne $entry.Length) { throw 'Incomplete ZIP entry.' }
                }
                finally { $reader.Dispose() }
            }
        }
        finally { $archive.Dispose() }
        $digest
    }
    finally { $sha.Dispose(); $stream.Dispose() }
}

function Complete-OrclDownload {
    param([string]$Path, [string]$Directory, [hashtable]$Transfer)
    $length = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length
    Write-OrclDownloadState $Transfer $length $length 'verifying'
    $digest = Get-OrclVerifiedDownload $Path $Transfer.ExpectedHash
    Write-OrclEvent log "Recovery ZIP SHA-256: $digest"
    $name = Get-OrclSafeFileName $Transfer.Name -Fallback "$([guid]::NewGuid()).zip"
    $final = Join-Path $Directory $name
    if ([IO.File]::Exists($final)) {
        if ((Get-FileHash -LiteralPath $final -Algorithm SHA256 -ErrorAction Stop).Hash -eq $digest) {
            [IO.File]::Delete($Path)
            return $final
        }
        $final = Join-Path $Directory ("{0}-{1}.zip" -f [IO.Path]::GetFileNameWithoutExtension($name), [guid]::NewGuid())
    }
    [IO.File]::Move($Path, $final)
    $final
}

# BITS handles transient interruptions and byte ranges. Some recovery URLs require
# the signed-in Edge session, so a failed transport returns control to Edge.
function Receive-OrclBitsImage {
    param([uri]$Uri, [string]$Directory, [hashtable]$Transfer)
    $tmp = Join-Path $Directory "$([guid]::NewGuid()).part"
    $job = $null
    try {
        try {
            $job = Start-BitsTransfer -Source $Uri.AbsoluteUri -Destination $tmp -Asynchronous -Priority Foreground -DisplayName 'OrclSSDFlash recovery image' -RetryInterval 60 -RetryTimeout 240 -ErrorAction Stop
            $spaceChecked = $false
            while ($true) {
                Test-OrclCancel
                $job = Get-BitsTransfer -JobId $job.JobId -ErrorAction Stop
                if ($job.JobState -eq 'Transferred') {
                    Complete-BitsTransfer -BitsJob $job -ErrorAction Stop
                    $job = $null
                    break
                }
                if ($job.JobState -in 'Error','Cancelled','Canceled','Acknowledged') { throw 'Transfer unavailable.' }
                $total = if ([decimal]$job.BytesTotal -gt [long]::MaxValue) { 0 } else { [long]$job.BytesTotal }
                if (-not $spaceChecked -and $total -gt 0 -and $Directory -match '^[a-z]:') {
                    $spaceChecked = $true
                    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Directory))
                    if ($drive.AvailableFreeSpace -lt ($total - [long]$job.BytesTransferred + 1GB)) {
                        throw [IO.IOException]::new('Insufficient download space.')
                    }
                }
                $paused = $job.JobState -eq 'Suspended'
                $state = if ($paused) { 'paused' } else { 'inProgress' }
                Write-OrclDownloadState $Transfer $job.BytesTransferred $total $state -CanPause
                $action = $null
                while ($script:Control.Commands.TryDequeue([ref]$action)) {
                    switch ($action.Name) {
                        'pause-download' { if (-not $paused) { Suspend-BitsTransfer -BitsJob $job -ErrorAction Stop | Out-Null } }
                        'resume-download' { if ($paused) { Resume-BitsTransfer -BitsJob $job -Asynchronous -ErrorAction Stop | Out-Null } }
                        'cancel-download' { throw [OperationCanceledException]::new('Download cancelled.') }
                    }
                }
                Start-Sleep -Milliseconds 500
            }
        }
        catch [OperationCanceledException] { throw }
        catch [IO.IOException] { throw }
        catch { Write-OrclEvent log 'Resumable download unavailable. Switching to Edge.'; return }
        # A sign-in page can arrive with HTTP 200 instead of an archive.
        $file = [IO.File]::OpenRead($tmp)
        try { if ($file.ReadByte() -ne 80 -or $file.ReadByte() -ne 75) { return } }
        finally { $file.Dispose() }
        Complete-OrclDownload $tmp $Directory $Transfer
    }
    finally {
        if ($job) {
            try { Remove-BitsTransfer -BitsJob $job -Confirm:$false -ErrorAction Stop }
            catch { Write-OrclEvent warn 'Could not remove the BITS job. Check Windows Background Intelligent Transfer Service.' }
        }
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
}


# Long-running session: Edge window + command loop. Commands arrive through
# $script:Control.Commands (ConcurrentQueue of @{ Name; ... }).
function Invoke-OrclMsSession {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DownloadDir)
    New-Item -ItemType Directory -Path $DownloadDir -Force | Out-Null
    $commands = $script:Control.Commands
    Write-OrclEvent status 'Opening Microsoft recovery image page in Edge'
    $s = Start-OrclEdgeSession
    $downloads = @{}
    $expectedHash = ''
    $expectUntil = [datetime]::MinValue
    $knownLinks = @()
    $closeAfter = $false
    $lastJson = ''
    $lastPoll = [datetime]::MinValue
    $endReason = 'Microsoft window closed.'
    try {
        Invoke-OrclCdp $s.Browser 'Browser.setDownloadBehavior' @{ behavior = 'allowAndName'; downloadPath = $DownloadDir; eventsEnabled = $true } | Out-Null
        Write-OrclEvent log "Downloads from the Microsoft window go to $DownloadDir"
        while ($true) {
            if ($script:Control.Cancel) { $endReason = 'Closed.'; break }
            if (-not $s.Page.IsOpen -or -not $s.Browser.IsOpen) { break }

            $cmd = $null
            while ($commands.TryDequeue([ref]$cmd)) {
                try {
                    switch ($cmd.Name) {
                        'search' {
                            Write-OrclEvent cmd "Search Microsoft: product '$($cmd.ProductText)', serial withheld"
                            Invoke-OrclMsSearch -Page $s.Page -ProductValue $cmd.ProductValue -Serial $cmd.Serial
                            $lastPoll = [datetime]::MinValue
                        }
                        'download' {
                            if ($knownLinks -cnotcontains $cmd.Url) { throw 'That download link is no longer on the Microsoft page. Search again.' }
                            $expectedHash = ([string]$cmd['ExpectedHash']).Trim()
                            if ($expectedHash -and $expectedHash -notmatch '^[a-f0-9]{64}$') { throw 'Enter a 64-digit SHA-256 checksum.' }
                            $uri = [uri]$cmd.Url
                            if (-not (Test-OrclRecoveryUrl $cmd.Url)) { throw 'Expected a Microsoft HTTPS download URL. Use your browser to download other sources.' }
                            $fileName = [uri]::UnescapeDataString([IO.Path]::GetFileName($uri.AbsolutePath))
                            if ($uri.Host -match '(^|\.)microsoft\.com$') {
                                $transfer = @{ Name = Get-OrclSafeFileName $fileName -Fallback "$([guid]::NewGuid()).zip"; ExpectedHash = $expectedHash }
                                $existing = Join-Path $DownloadDir $transfer.Name
                                if ($expectedHash -and [IO.File]::Exists($existing) -and (Get-FileHash -LiteralPath $existing -Algorithm SHA256).Hash -eq $expectedHash) {
                                    [void](Get-OrclVerifiedDownload $existing $expectedHash)
                                    $final = $existing
                                }
                                else { $final = Receive-OrclBitsImage $uri $DownloadDir $transfer }
                                if ($final) {
                                    Write-OrclEvent data 'ms-downloaded' -Data $final
                                    $closeAfter = $true
                                    $endReason = 'Download verified.'
                                    break
                                }
                            }
                            $expectUntil = (Get-Date).AddSeconds(120)
                            Write-OrclEvent cmd 'Download via Microsoft Edge'
                            $js = "(u => { const a = document.createElement('a'); a.href = u; a.rel = 'noopener'; document.body.appendChild(a); a.click(); a.remove(); return 'ok'; })($(ConvertTo-OrclJsString $cmd.Url))"
                            [void](Invoke-OrclPageScript $s.Page $js)
                        }
                        'cancel-download' {
                            if ($expectUntil -ne [datetime]::MinValue) {
                                $expectUntil = [datetime]::MinValue
                                Write-OrclEvent data 'ms-error' -Data 'Download cancelled before starting.'
                            }
                            foreach ($g in @($downloads.Keys)) {
                                if ($downloads[$g].State -eq 'inProgress') {
                                    Invoke-OrclCdp $s.Browser 'Browser.cancelDownload' @{ guid = $g } | Out-Null
                                }
                            }
                        }
                        'show' { Invoke-OrclCdp $s.Page 'Page.bringToFront' | Out-Null }
                        'reload' { Invoke-OrclCdp $s.Page 'Page.navigate' @{ url = $script:MsRecoveryUrl } | Out-Null }
                    }
                }
                catch { Write-OrclEvent warn $_.Exception.Message; Write-OrclEvent data 'ms-error' -Data $_.Exception.Message }
            }

            if ($closeAfter) { break }
            if ($expectUntil -ne [datetime]::MinValue -and (Get-Date) -gt $expectUntil) {
                $expectUntil = [datetime]::MinValue
                Write-OrclEvent data 'ms-error' -Data 'The download did not start. Search again or open the recovery site in your browser.'
            }
            $s.Browser.Pump()
            $raw = $null
            while ($s.Browser.Events.TryDequeue([ref]$raw)) {
                $ev = $raw | ConvertFrom-Json
                if ($ev.method -eq 'Browser.downloadWillBegin') {
                    $requested = (Get-Date) -lt $expectUntil -and (Test-OrclRecoveryUrl $ev.params.url) -and
                        $ev.params.guid -match '\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z'
                    if (-not $requested) {
                        Write-OrclEvent warn "Blocked a download that was not started from OrclSSDFlash: $($ev.params.suggestedFilename)"
                        try { Invoke-OrclCdp $s.Browser 'Browser.cancelDownload' @{ guid = $ev.params.guid } | Out-Null } catch { }
                        continue
                    }
                    $expectUntil = [datetime]::MinValue
                    $safe = Get-OrclSafeFileName $ev.params.suggestedFilename -Fallback "$($ev.params.guid).zip"
                    $downloads[$ev.params.guid] = @{ Name = $safe; Url = $ev.params.url; State = 'inProgress'; Checked = $false; ExpectedHash = $expectedHash }
                    Write-OrclEvent log "Download started: $safe"
                }
                elseif ($ev.method -eq 'Browser.downloadProgress') {
                    $p = $ev.params
                    $d = $downloads[$p.guid]
                    if (-not $d) { continue }
                    $d.State = $p.state
                    if ($p.state -eq 'inProgress' -and -not $d.Checked -and $p.totalBytes -gt 0) {
                        $d.Checked = $true
                        $free = $null
                        try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($DownloadDir)))).AvailableFreeSpace } catch { }
                        if ($null -ne $free -and $free -lt ($p.totalBytes - $p.receivedBytes + 1GB)) {
                            Invoke-OrclCdp $s.Browser 'Browser.cancelDownload' @{ guid = $p.guid } | Out-Null
                            Write-OrclEvent data 'ms-error' -Data ('Not enough space in {0}: the image needs {1:N1} GB.' -f $DownloadDir, ($p.totalBytes / 1GB))
                            continue
                        }
                    }
                    if ($p.state -ne 'completed') { Write-OrclDownloadState $d $p.receivedBytes $p.totalBytes $p.state }
                    if ($p.state -eq 'completed') {
                        $tmp = Join-Path $DownloadDir $p.guid
                        try {
                            $final = Complete-OrclDownload $tmp $DownloadDir $d
                            Write-OrclEvent status "Downloaded $final"
                            Write-OrclEvent data 'ms-downloaded' -Data $final
                            $closeAfter = $true
                            $endReason = 'Download finished; Microsoft window closed.'
                        }
                        catch { Write-OrclEvent data 'ms-error' -Data "Download finished but could not be used: $($_.Exception.Message)" }
                        finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
                    }
                    elseif ($p.state -eq 'canceled') {
                        Remove-Item -LiteralPath (Join-Path $DownloadDir $p.guid) -Force -ErrorAction SilentlyContinue
                        Write-OrclEvent warn "Download cancelled: $($d.Name)"
                    }
                }
            }

            if (((Get-Date) - $lastPoll).TotalMilliseconds -ge 1500) {
                $lastPoll = Get-Date
                try {
                    $state = Get-OrclMsPageState $s.Page
                    if ($state) { $knownLinks = @($state.links | ForEach-Object { $_.href }) }
                    if ($state -and $state.Json -ne $lastJson) {
                        $lastJson = $state.Json
                        Write-OrclEvent data 'ms-state' -Data $state
                    }
                }
                catch { }
            }
            if ($closeAfter) { break }
            Start-Sleep -Milliseconds 200
        }
    }
    finally {
        foreach ($g in @($downloads.Keys)) {
            if ($downloads[$g].State -eq 'inProgress') {
                try { Invoke-OrclCdp $s.Browser 'Browser.cancelDownload' @{ guid = $g } -TimeoutMs 3000 | Out-Null } catch { }
                Remove-Item -LiteralPath (Join-Path $DownloadDir $g) -Force -ErrorAction SilentlyContinue
            }
        }
        try { if ($s.Browser.IsOpen) { Invoke-OrclCdp $s.Browser 'Browser.close' -TimeoutMs 3000 | Out-Null } } catch { }
        $s.Page.Dispose()
        $s.Browser.Dispose()
        Write-OrclEvent log $endReason
    }
}

#endregion

#region Disk selection and safety

function Get-OrclDiskNumberForPath {
    param([string]$Path)
    if (-not $Path) { return }
    try { $full = [IO.Path]::GetFullPath($Path) } catch { return }
    if ($full -match '^([A-Za-z]):') {
        Get-Partition -DriveLetter $Matches[1] -ErrorAction SilentlyContinue | Select-Object -ExpandProperty DiskNumber
    }
}

# Disk numbers that must never be wiped, with the reason.
function Get-OrclProtectedDisk {
    param([string[]]$Paths)
    $protected = @{}
    $pageFiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | ForEach-Object Name)
    foreach ($pf in $pageFiles) {
        foreach ($n in @(Get-OrclDiskNumberForPath $pf)) { $protected[[int]$n] = 'Holds the page file' }
    }
    foreach ($p in @($Paths | Where-Object { $_ })) {
        foreach ($n in @(Get-OrclDiskNumberForPath $p)) {
            if (-not $protected.ContainsKey([int]$n)) { $protected[[int]$n] = "Holds $p" }
        }
    }
    $protected
}

function Test-OrclDynamicDisk {
    param([int]$Number)
    foreach ($p in @(Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue)) {
        $gpt = [string]$p.GptType
        if ($gpt -match '5808c8aa-7e8f-42e0-85d2-e1e90434cfb3|af9b60a0-1431-4f62-bc68-3311714a69ad') { return $true }
        if ($p.PSObject.Properties['MbrType'] -and $p.MbrType -eq 0x42) { return $true }
    }
    $false
}

function Get-OrclDataWarning {
    param($Disk)
    if ($Disk.PartitionStyle -eq 'RAW') { return '' }
    foreach ($partition in @(Get-Partition -DiskNumber $Disk.Number -ErrorAction SilentlyContinue)) {
        foreach ($path in @($partition.AccessPaths)) {
            if ($path -and [IO.File]::Exists([IO.Path]::Combine($path, 'Windows\System32\config\SYSTEM'))) {
                return 'Existing Windows installation found. Windows and all user files will be erased.'
            }
        }
    }
    'This disk has a partition table. Back up any files before proceeding.'
}

function Enter-OrclDiskLock {
    param([int]$DiskNumber)
    # Keep the named object alive for the entire operation, including cleanup.
    $created = $false
    $handle = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset,
        "Global\OrclSSDFlash-Disk-$DiskNumber", [ref]$created)
    if (-not $created) {
        $handle.Dispose()
        throw "Disk $DiskNumber is already in use by another OrclSSDFlash operation."
    }
    $handle
}

function Get-OrclDiskIdentity {
    param($Disk)
    '{0}|{1}|{2}' -f $Disk.UniqueId, ([string]$Disk.SerialNumber).Trim(), $Disk.Size
}

function Assert-OrclWriteIdentity {
    param([int]$DiskNumber, [string]$Fingerprint)
    $current = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if (-not $Fingerprint -or -not $current -or $current.IsBoot -or $current.IsSystem -or
        (Get-OrclDiskIdentity $current) -ne $Fingerprint) {
        throw "Disk $DiskNumber changed or is now a system disk. No further changes will be made."
    }
}

function Get-OrclDiskCandidate {
    [CmdletBinding()]
    param(
        [string[]]$ProtectedPaths,
        [switch]$AllowVirtual
    )
    $protected = Get-OrclProtectedDisk -Paths $ProtectedPaths
    if ($script:Sink) { Write-OrclEvent cmd 'Get-Disk | Sort-Object Number' }
    $disks = @(Get-Disk -ErrorAction Stop | Sort-Object Number)
    $identities = @{}
    foreach ($d in $disks) {
        $key = Get-OrclDiskIdentity $d
        $identities[$key] = 1 + [int]$identities[$key]
    }
    foreach ($d in $disks) {
        $reason = $null
        if ($d.IsBoot -or $d.IsSystem) { $reason = 'Windows system disk' }
        elseif ($protected.ContainsKey([int]$d.Number)) { $reason = $protected[[int]$d.Number] }
        elseif ([string]$d.BusType -eq 'File Backed Virtual' -and -not $AllowVirtual) { $reason = 'Virtual disk' }
        elseif ($d.Size -lt 32GB) { $reason = 'Too small (< 32 GB)' }
        elseif ([string]$d.BusType -eq 'USB' -and $d.LogicalSectorSize -and $d.LogicalSectorSize -ne 512) {
            $reason = "Enclosure reports $($d.LogicalSectorSize)-byte sectors; the Surface would not boot. Use a different USB NVMe enclosure."
        }
        elseif ($identities[(Get-OrclDiskIdentity $d)] -ne 1) { $reason = 'Ambiguous disk identity' }
        elseif (Test-OrclDynamicDisk $d.Number) { $reason = 'Dynamic disk' }
        elseif (-not (([string]$d.UniqueId).Trim() -or ([string]$d.SerialNumber).Trim())) { $reason = 'Missing disk identity' }
        $serial = if ($d.SerialNumber) { ([string]$d.SerialNumber).Trim() } else { '' }
        [pscustomobject]@{
            Number         = [int]$d.Number
            FriendlyName   = [string]$d.FriendlyName
            SerialNumber   = $serial
            BusType        = [string]$d.BusType
            Size           = [long]$d.Size
            SizeText       = '{0:N0} GB' -f ($d.Size / 1GB)
            PartitionStyle = [string]$d.PartitionStyle
            SectorSize     = [int]$d.LogicalSectorSize
            IsOffline      = [bool]$d.IsOffline
            Fingerprint    = Get-OrclDiskIdentity $d
            Eligible       = -not $reason
            DataWarning    = if ($reason) { '' } else { Get-OrclDataWarning $d }
            Status         = if ($reason) { $reason } elseif ($d.IsOffline) { 'Available (offline)' } else { 'Available' }
        }
    }
}

# Re-validates the target immediately before anything destructive happens.
function Assert-OrclSafeTarget {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [string]$Fingerprint,
        [string[]]$ProtectedPaths,
        [switch]$AllowVirtual
    )
    $disk = Get-OrclDiskCandidate -ProtectedPaths $ProtectedPaths -AllowVirtual:$AllowVirtual | Where-Object Number -eq $DiskNumber
    if (-not $disk) { throw "Disk $DiskNumber no longer exists. Refresh the disk list." }
    if ($Fingerprint -and $disk.Fingerprint -ne $Fingerprint) {
        throw "Disk $DiskNumber is not the disk you selected (it was re-plugged or renumbered). Refresh and select again."
    }
    if (-not $disk.Eligible) { throw "Disk $DiskNumber cannot be used: $($disk.Status)." }
    # Catch protected paths reached through folder mount points or other non-letter access paths.
    $mounts = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | ForEach-Object { $_.AccessPaths } |
            Where-Object { $_ })
    foreach ($p in @($ProtectedPaths | Where-Object { $_ })) {
        try { $full = [IO.Path]::GetFullPath($p) } catch { throw "Cannot validate protected path $p." }
        foreach ($m in $mounts) {
            if ($full.StartsWith($m.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or $full.TrimEnd('\') -ieq $m.TrimEnd('\')) {
                throw "Disk $DiskNumber holds $p. Choose another disk."
            }
        }
    }
    $disk
}

function Get-OrclFreeDriveLetter {
    param([int]$Count = 3)
    $used = New-Object System.Collections.Generic.HashSet[string]
    foreach ($d in [IO.DriveInfo]::GetDrives()) { [void]$used.Add($d.Name.Substring(0, 1).ToUpper()) }
    foreach ($v in @(Get-CimInstance Win32_Volume -ErrorAction SilentlyContinue)) {
        if ($v.DriveLetter) { [void]$used.Add($v.DriveLetter.Substring(0, 1).ToUpper()) }
    }
    $free = @(90..68 | ForEach-Object { [string][char]$_ } | Where-Object { -not $used.Contains($_) })
    if ($free.Count -lt $Count) { throw "Need $Count free drive letters, only $($free.Count) available." }
    $free[0..($Count - 1)]
}

#endregion

#region Layout preview

$script:GptTypeNames = @{
    'c12a7328-f81f-11d2-ba4b-00a0c93ec93b' = @('efi', 'EFI System')
    'e3c9e316-0b5c-4db8-817d-f92df00215ae' = @('msr', 'Microsoft Reserved')
    'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' = @('data', 'Basic data')
    'de94bba4-06d1-4d40-a16a-bfd50179d6ac' = @('recovery', 'Recovery')
    '5808c8aa-7e8f-42e0-85d2-e1e90434cfb3' = @('other', 'LDM metadata')
    'af9b60a0-1431-4f62-bc68-3311714a69ad' = @('other', 'LDM data')
}

function New-OrclLayoutPart {
    param([int]$Number, [string]$Name, [string]$Role, [long]$Offset, [long]$Size, [string]$FileSystem = '',
        [string]$Label = '', [string]$Letter = '', [string]$GptType = '', [string]$Attributes = '', [long]$UsedBytes = -1, [string]$Notes = '')
    [pscustomobject]@{
        Number = $Number; Name = $Name; Role = $Role; Offset = $Offset; Size = $Size; FileSystem = $FileSystem
        Label = $Label; Letter = $Letter; GptType = $GptType; Attributes = $Attributes; UsedBytes = $UsedBytes; Notes = $Notes
    }
}

# The layout Invoke-OrclFlash will create (mirrors New-OrclDiskpartScript; diskpart aligns the
# first partition at 1 MB and GPT keeps about 1 MB at the end for the backup table).
function Get-OrclPlannedLayout {
    param(
        [Parameter(Mandatory)][long]$DiskSize,
        [int]$EfiSizeMB = 260,
        [int]$RecoverySizeMB = 1024,
        [long]$ImageBytes = 0
    )
    $efi = [long]$EfiSizeMB * 1MB
    $msr = 16MB
    $rec = [long]$RecoverySizeMB * 1MB
    $win = [math]::Max([long]0, $DiskSize - 1MB - $efi - $msr - $rec - 1MB)
    $o = [long]1MB
    New-OrclLayoutPart 1 'EFI System' 'efi' $o $efi 'FAT32' 'System' '' 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b' '' -1 'Boot manager (bootaa64.efi) and BCD store'
    $o += $efi
    New-OrclLayoutPart 2 'Microsoft Reserved' 'msr' $o $msr '' '' '' 'e3c9e316-0b5c-4db8-817d-f92df00215ae' '' -1 'Reserved by Windows, no file system'
    $o += $msr
    New-OrclLayoutPart 3 'Windows' 'windows' $o $win 'NTFS' 'Windows' 'C:' 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' '' $ImageBytes 'Windows image; becomes C: on the Surface'
    $o += $win
    New-OrclLayoutPart 4 'Recovery' 'recovery' $o $rec 'NTFS' 'Recovery' '' $script:GptRecovery $script:GptRecoveryAttributes -1 'Windows RE (winre.wim); hidden, no drive letter'
}

# Reads the disk's current partitions (read-only), including unallocated gaps of 16 MB or more.
function Get-OrclCurrentLayout {
    param([Parameter(Mandatory)][int]$DiskNumber)
    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ([string]$disk.PartitionStyle -eq 'RAW') {
        return New-OrclLayoutPart 0 'Not initialized' 'free' 0 ([long]$disk.Size) '' '' '' '' '' -1 'No partition table'
    }
    $cursor = [long]0
    foreach ($p in @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | Sort-Object Offset)) {
        if ($p.Offset - $cursor -ge 16MB) {
            New-OrclLayoutPart 0 'Unallocated' 'free' $cursor ($p.Offset - $cursor)
        }
        $gpt = ([string]$p.GptType).Trim('{', '}').ToLower()
        $role = 'data'
        $typeName = 'Basic data'
        if ($gpt -and $script:GptTypeNames.ContainsKey($gpt)) { $role, $typeName = $script:GptTypeNames[$gpt] }
        elseif (-not $gpt -and $p.PSObject.Properties['MbrType'] -and $p.MbrType) {
            switch ([int]$p.MbrType) { 0xEF { $role = 'efi'; $typeName = 'EFI System' } 0x27 { $role = 'recovery'; $typeName = 'Recovery' } default { $typeName = 'MBR type 0x{0:X2}' -f [int]$p.MbrType } }
        }
        elseif ($gpt) { $role = 'other'; $typeName = "GPT {$gpt}" }
        $vol = $null
        try { $vol = $p | Get-Volume -ErrorAction Stop } catch { }
        $fs = ''; $label = ''; $used = [long]-1
        if ($vol) {
            $fs = [string]$vol.FileSystem
            $label = [string]$vol.FileSystemLabel
            if ($vol.Size -gt 0) { $used = [long]($vol.Size - $vol.SizeRemaining) }
        }
        $letter = if ($p.DriveLetter -and [int][char]$p.DriveLetter -ne 0) { "$($p.DriveLetter):" } else { '' }
        $name = if ($label) { $label } else { $typeName }
        $attrs = if ($p.PSObject.Properties['IsHidden'] -and $p.IsHidden) { 'hidden' } else { '' }
        New-OrclLayoutPart ([int]$p.PartitionNumber) $name $role ([long]$p.Offset) ([long]$p.Size) $fs $label $letter $gpt $attrs $used $typeName
        $cursor = [long]$p.Offset + [long]$p.Size
    }
    if ([long]$disk.Size - $cursor -ge 16MB) {
        New-OrclLayoutPart 0 'Unallocated' 'free' $cursor ([long]$disk.Size - $cursor)
    }
}

#endregion

#region Target preparation

function New-OrclDiskpartScript {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][string]$SystemLetter,
        [Parameter(Mandatory)][string]$WindowsLetter,
        [Parameter(Mandatory)][string]$RecoveryLetter,
        [int]$EfiSizeMB = 260,
        [int]$RecoverySizeMB = 1024
    )
    $letters = @($SystemLetter, $WindowsLetter, $RecoveryLetter)
    if ($DiskNumber -lt 0 -or ($letters -notmatch '\A[a-z]\z') -or @($letters | Sort-Object -Unique).Count -ne 3) {
        throw 'DiskPart requires a valid disk number and three distinct drive letters.'
    }
    # Microsoft's reference UEFI layout: ESP, MSR, Windows, WinRE at the end of the disk.
    # The recovery partition is typed/hidden later, after WinRE has been copied into it.
    @(
        "select disk $DiskNumber"
        'online disk noerr'
        'attributes disk clear readonly noerr'
        'clean'
        'convert gpt'
        "create partition efi size=$EfiSizeMB"
        'format quick fs=fat32 label="System"'
        "assign letter=$SystemLetter"
        'create partition msr size=16'
        'create partition primary'
        "shrink desired=$RecoverySizeMB minimum=$RecoverySizeMB"
        'format quick fs=ntfs label="Windows"'
        "assign letter=$WindowsLetter"
        'create partition primary'
        'format quick fs=ntfs label="Recovery"'
        "assign letter=$RecoveryLetter"
        'list volume'
        'exit'
    ) -join "`r`n"
}

function Invoke-OrclDiskpart {
    param([Parameter(Mandatory)][string]$Script)
    $file = Join-Path ([IO.Path]::GetTempPath()) ('orclssdflash-{0}.txt' -f [guid]::NewGuid())
    Set-Content -LiteralPath $file -Value $Script -Encoding ASCII -ErrorAction Stop
    foreach ($l in ($Script -split "`r?`n")) { Write-OrclEvent log "  DISKPART> $l" }
    try { Invoke-OrclNative (Get-OrclSystemTool 'diskpart.exe') "/s `"$file`"" }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Wait-OrclVolume {
    param([string[]]$Letters, [int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    foreach ($l in $Letters) {
        while (-not (Test-Path -LiteralPath "${l}:\")) {
            Test-OrclCancel
            if ((Get-Date) -gt $deadline) { throw "Volume ${l}: did not appear after partitioning." }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Assert-OrclVolumeOwner {
    param([int]$DiskNumber, [string]$Letter, [int]$PartitionNumber)
    $part = Get-Partition -DriveLetter $Letter -ErrorAction Stop
    if (-not $part -or $part.DiskNumber -ne $DiskNumber -or $part.PartitionNumber -ne $PartitionNumber) {
        throw "Unexpected disk or partition for drive $Letter. Operation stopped."
    }
    $part
}

function Initialize-OrclTargetDisk {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][string[]]$Letters,
        [Parameter(Mandatory)][string]$Fingerprint,
        [string[]]$ProtectedPaths,
        [switch]$AllowVirtual,
        [int]$EfiSizeMB = 260,
        [int]$RecoverySizeMB = 1024
    )
    $script = New-OrclDiskpartScript -DiskNumber $DiskNumber -SystemLetter $Letters[0] -WindowsLetter $Letters[1] `
        -RecoveryLetter $Letters[2] -EfiSizeMB $EfiSizeMB -RecoverySizeMB $RecoverySizeMB
    $null = Assert-OrclSafeTarget -DiskNumber $DiskNumber -Fingerprint $Fingerprint -ProtectedPaths $ProtectedPaths -AllowVirtual:$AllowVirtual
    Test-OrclCancel
    Assert-OrclWriteIdentity $DiskNumber $Fingerprint
    Invoke-OrclDiskpart $script | Out-Null
    Wait-OrclVolume -Letters $Letters
    Update-HostStorageCache -ErrorAction SilentlyContinue
    $null = Assert-OrclVolumeOwner $DiskNumber $Letters[0] 1
    $null = Assert-OrclVolumeOwner $DiskNumber $Letters[1] 3
    $re = Assert-OrclVolumeOwner $DiskNumber $Letters[2] 4
    $msr = Get-Partition -DiskNumber $DiskNumber -PartitionNumber 2 -ErrorAction Stop
    if (-not $msr -or ([string]$msr.GptType).Trim('{}') -ne 'e3c9e316-0b5c-4db8-817d-f92df00215ae') {
        throw 'Missing Microsoft Reserved partition.'
    }
    $wanted = [long]$RecoverySizeMB * 1MB
    if ($re.DiskNumber -ne $DiskNumber -or [math]::Abs($re.Size - $wanted) -gt 64MB) {
        throw ('Partitioning produced an unexpected layout (recovery partition {0:N0} MB, expected {1} MB).' -f ($re.Size / 1MB), $RecoverySizeMB)
    }
}

function Install-OrclImage {
    param(
        [Parameter(Mandatory)]$Source,
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][string]$WindowsLetter,
        [string]$LogDir,
        [switch]$Verify
    )
    $dismArgs = "/English /Apply-Image /ImageFile:`"$($Source.ImageFile)`""
    if ($Source.SwmPattern) { $dismArgs += " /SWMFile:`"$($Source.SwmPattern)`"" }
    $dismArgs += " /Index:$Index /ApplyDir:${WindowsLetter}:\"
    if ($Verify) { $dismArgs += ' /Verify' }
    if ($LogDir) { $dismArgs += " /LogPath:`"$(Join-Path $LogDir 'dism-apply.log')`"" }
    Invoke-OrclNative (Get-OrclSystemTool 'Dism.exe') $dismArgs -ProgressLabel 'Applying Windows image' | Out-Null
    if (-not (Test-Path -LiteralPath "${WindowsLetter}:\Windows\System32")) { throw 'Image applied but no Windows directory was found on the target.' }
}

# Reads the PE machine type of an EFI binary: 'x64', 'arm64', 'x86' or the raw hex value.
function Get-OrclPeMachine {
    param([Parameter(Mandatory)][string]$Path)
    $fs = [IO.File]::OpenRead($Path)
    try {
        $br = New-Object IO.BinaryReader $fs
        $fs.Position = 0x3C
        $peOffset = $br.ReadInt32()
        $fs.Position = $peOffset
        if ($br.ReadUInt32() -ne 0x00004550) { throw "$Path is not a PE image." }
        $machine = $br.ReadUInt16()
    }
    finally { $fs.Dispose() }
    switch ($machine) {
        0x8664 { 'x64' }
        0xAA64 { 'arm64' }
        0x014C { 'x86' }
        default { '0x{0:X4}' -f $machine }
    }
}

function Get-OrclBcdGuid {
    param([string]$Text)
    if ($Text -match '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}') { return $Matches[0] }
    $null
}

# Equivalent of "bcdboot W:\Windows /s S: /f UEFI" done step by step, used when the host's
# bcdboot cannot service the image (for example an ARM64 image on an x64 PC).
function New-OrclBootStoreManually {
    param(
        [Parameter(Mandatory)][string]$WindowsLetter,
        [Parameter(Mandatory)][string]$SystemLetter,
        [switch]$UseBootEx
    )
    $w = "${WindowsLetter}:"
    $s = "${SystemLetter}:"
    $srcEfi = if ($UseBootEx) { "$w\Windows\Boot\EFI_EX" } else { "$w\Windows\Boot\EFI" }
    if (-not (Test-Path -LiteralPath "$srcEfi\bootmgfw.efi")) { throw "Boot files not found in $srcEfi" }
    $dst = "$s\EFI\Microsoft\Boot"
    New-Item -ItemType Directory -Path $dst -Force | Out-Null
    Write-OrclEvent cmd "Copy-Item '$srcEfi\*' '$dst' -Recurse -Force"
    Copy-Item -Path "$srcEfi\*" -Destination $dst -Recurse -Force -ErrorAction Stop
    $fonts = if ($UseBootEx -and (Test-Path -LiteralPath "$w\Windows\Boot\Fonts_EX")) { "$w\Windows\Boot\Fonts_EX" } else { "$w\Windows\Boot\Fonts" }
    if (Test-Path -LiteralPath $fonts) {
        Write-OrclEvent cmd "Copy-Item '$fonts' '$dst\Fonts' -Recurse -Force"
        Copy-Item -Path $fonts -Destination "$dst\Fonts" -Recurse -Force
    }

    $bcdedit = Get-OrclSystemTool 'bcdedit.exe'
    $store = "$dst\BCD"
    if (Test-Path -LiteralPath $store) { Remove-Item -LiteralPath $store -Force }
    Invoke-OrclNative $bcdedit "/createstore `"$store`"" | Out-Null
    $bcd = { param([string]$a) Invoke-OrclNative $bcdedit "/store `"$store`" $a" }
    & $bcd '/create {bootmgr} /d "Windows Boot Manager"' | Out-Null
    & $bcd "/set {bootmgr} device partition=$s" | Out-Null
    & $bcd '/set {bootmgr} path \EFI\Microsoft\Boot\bootmgfw.efi' | Out-Null
    & $bcd '/set {bootmgr} locale en-US' | Out-Null
    & $bcd '/set {bootmgr} timeout 0' | Out-Null
    $created = & $bcd '/create /d "Windows 11" /application osloader'
    $guid = Get-OrclBcdGuid $created.Output
    if (-not $guid) { throw 'bcdedit did not return an OS loader GUID.' }
    foreach ($a in @(
            "/set $guid device partition=$w"
            "/set $guid osdevice partition=$w"
            "/set $guid path \Windows\system32\winload.efi"
            "/set $guid systemroot \Windows"
            "/set $guid locale en-US"
            "/set $guid nx OptIn"
            "/set {bootmgr} default $guid"
            "/displayorder $guid /addfirst"
        )) { & $bcd $a | Out-Null }
}

function Set-OrclBootFiles {
    param(
        [Parameter(Mandatory)][string]$WindowsLetter,
        [Parameter(Mandatory)][string]$SystemLetter,
        [switch]$UseBootEx
    )
    $bcdboot = Get-OrclSystemTool 'bcdboot.exe'
    $help = Invoke-OrclNative $bcdboot '/?' -Quiet -AllowFailure
    # /s keeps the host's UEFI NVRAM untouched; /offline (24H2+) stops host Secure Boot
    # state from influencing which boot manager binaries are copied.
    $bcdArgs = "${WindowsLetter}:\Windows /s ${SystemLetter}: /f UEFI"
    if ($help.Output -match '/offline') { $bcdArgs += ' /offline' }
    if ($UseBootEx) {
        if ($help.Output -notmatch '/bootex') { throw 'This PC''s bcdboot does not support /bootex. Update Windows or untick the 2023 boot manager option.' }
        $bcdArgs += ' /bootex'
    }
    try {
        Invoke-OrclNative $bcdboot $bcdArgs | Out-Null
    }
    catch [OperationCanceledException] { throw }
    catch {
        Test-OrclCancel
        # Typically an x64 host bcdboot refusing an ARM64 image: build the store by hand.
        Write-OrclEvent warn "bcdboot failed ($($_.Exception.Message)). Creating boot files manually with bcdedit."
        New-OrclBootStoreManually -WindowsLetter $WindowsLetter -SystemLetter $SystemLetter -UseBootEx:$UseBootEx
    }

    # The Surface has no NVRAM entry for this disk yet, so it boots the removable-media
    # fallback path. Make sure it exists with the right name for the image architecture.
    $bootmgfw = "${SystemLetter}:\EFI\Microsoft\Boot\bootmgfw.efi"
    if (-not (Test-Path -LiteralPath $bootmgfw)) { throw "bcdboot did not create $bootmgfw" }
    $arch = Get-OrclPeMachine $bootmgfw
    $fallbackName = switch ($arch) { 'arm64' { 'bootaa64.efi' } 'x64' { 'bootx64.efi' } 'x86' { 'bootia32.efi' } default { $null } }
    if (-not $fallbackName) { throw "Unexpected boot manager architecture $arch" }
    $fallbackDir = "${SystemLetter}:\EFI\Boot"
    $fallback = Join-Path $fallbackDir $fallbackName
    if (-not (Test-Path -LiteralPath $fallback)) {
        New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null
        Copy-Item -LiteralPath $bootmgfw -Destination $fallback -Force -ErrorAction Stop
        Write-OrclEvent log "Created fallback boot file \EFI\Boot\$fallbackName"
    }
    Write-OrclEvent log "Boot manager architecture: $arch"
    $arch
}

function Set-OrclRecovery {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][string]$WindowsLetter,
        [Parameter(Mandatory)][string]$RecoveryLetter,
        [Parameter(Mandatory)][string]$Fingerprint
    )
    $winre = "${WindowsLetter}:\Windows\System32\Recovery\Winre.wim"
    $ok = $true
    if (Test-Path -LiteralPath $winre) {
        $reDir = "${RecoveryLetter}:\Recovery\WindowsRE"
        New-Item -ItemType Directory -Path $reDir -Force | Out-Null
        Write-OrclEvent cmd "Copy-Item '$winre' '$reDir\winre.wim'"
        Copy-Item -LiteralPath $winre -Destination (Join-Path $reDir 'winre.wim') -Force -ErrorAction Stop
        $ok = Test-OrclRecoveryCopy -Source $winre -Destination (Join-Path $reDir 'winre.wim')
        Assert-OrclWriteIdentity $DiskNumber $Fingerprint
        $null = Assert-OrclVolumeOwner $DiskNumber $WindowsLetter 3
        $null = Assert-OrclVolumeOwner $DiskNumber $RecoveryLetter 4
        $r = Invoke-OrclNative (Get-OrclSystemTool 'ReAgentc.exe') "/setreimage /path $reDir /target ${WindowsLetter}:\Windows" -AllowFailure
        if ($r.ExitCode -ne 0) {
            Write-OrclEvent warn 'reagentc could not register WinRE. Windows will still boot; run "reagentc /enable" on the Surface later.'
            $ok = $false
        }
    }
    else {
        Write-OrclEvent warn 'Image has no Winre.wim; the recovery partition will be left empty.'
        $ok = $false
    }

    # Now that WinRE is in place, turn the partition into a hidden, protected recovery partition.
    Assert-OrclWriteIdentity $DiskNumber $Fingerprint
    $part = Assert-OrclVolumeOwner $DiskNumber $RecoveryLetter 4
    Write-VolumeCache -DriveLetter $RecoveryLetter -ErrorAction SilentlyContinue
    Invoke-OrclDiskpart (@(
            "select disk $DiskNumber"
            "select partition $($part.PartitionNumber)"
            "remove letter=$RecoveryLetter noerr"
            "set id=$($script:GptRecovery)"
            "gpt attributes=$($script:GptRecoveryAttributes)"
            'exit'
        ) -join "`r`n") | Out-Null
    $ok
}

function Dismount-OrclTarget {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [string[]]$Letters,
        [string]$Fingerprint,
        [switch]$TakeOffline
    )
    if ($Fingerprint) { Assert-OrclWriteIdentity $DiskNumber $Fingerprint }
    foreach ($l in @($Letters | Where-Object { $_ })) {
        $part = Get-Partition -DriveLetter $l -ErrorAction SilentlyContinue
        if (-not $part -or $part.DiskNumber -ne $DiskNumber) { continue }
        Write-OrclEvent cmd "Write-VolumeCache -DriveLetter $l; Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $($part.PartitionNumber) -AccessPath ${l}:\"
        Write-VolumeCache -DriveLetter $l -ErrorAction SilentlyContinue
        Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $part.PartitionNumber -AccessPath "${l}:\" -ErrorAction SilentlyContinue
    }
    if ($TakeOffline) {
        Write-OrclEvent cmd "Set-Disk -Number $DiskNumber -IsOffline `$true"
        try {
            if ($Fingerprint) { Assert-OrclWriteIdentity $DiskNumber $Fingerprint }
            Set-Disk -Number $DiskNumber -IsOffline $true -ErrorAction Stop
            $state = Get-Disk -Number $DiskNumber -ErrorAction Stop
            if ($state -and $state.IsOffline -and (-not $Fingerprint -or (Get-OrclDiskIdentity $state) -eq $Fingerprint)) { return $true }
            throw 'Windows still reports the disk online.'
        }
        catch { Write-OrclEvent warn "Unable to confirm disk $DiskNumber is offline: $($_.Exception.Message)" }
        return $false
    }
}

#endregion

#region Orchestration

function Invoke-OrclFlash {
    [CmdletBinding()]
    param(
        [string]$ImagePath,
        [Parameter(Mandatory)][int]$DiskNumber,
        [string]$DiskFingerprint,
        [int]$Index = 0,
        [string]$WorkDir = (Get-OrclDefaultWorkDir),
        [ValidateRange(600, 16384)][int]$RecoverySizeMB = 1024,
        [switch]$UseBootEx,
        [switch]$Verify,
        [switch]$KeepExtracted,
        [switch]$KeepOnline,
        [switch]$AllowVirtual,
        [string]$RequiredArch,
        [switch]$DryRun,
        $Prepared
    )
    Assert-OrclAdmin
    if (-not $Prepared -and -not $ImagePath) { throw 'Specify -ImagePath or -Prepared.' }
    $steps = 7
    $letters = $null
    $source = $Prepared
    $succeeded = $false
    $started = Get-Date
    $logDir = if ($script:LogFile) { Split-Path -Parent $script:LogFile } else { $null }
    $counter = @{ Step = 0 }
    $next = {
        param($title)
        $counter.Step++
        $script:OrclProgressState.Step = $counter.Step
        $script:OrclProgressState.Started = Get-Date
        Write-OrclEvent status ('Step {0}/{1}: {2}' -f $counter.Step, $steps, $title)
        Write-OrclEvent progress $title -Percent 0
    }

    $diskLock = Enter-OrclDiskLock $DiskNumber
    try {
        $script:OrclProgressState = @{ Step=0; Started=Get-Date; ImageBytes=0 }
        Enter-OrclNoSleep
        . $next 'Preparing recovery image'
        if (-not $source) { $source = Initialize-OrclImageSource -Path $ImagePath -WorkDir $WorkDir }
        else { Write-OrclEvent log "Using prepared image $($source.ImageFile)" }
        Test-OrclCancel

        . $next 'Validating image and target disk'
        $images = @($source.Images)
        if ($Index -eq 0) {
            if ($images.Count -ne 1) { throw "The image contains $($images.Count) editions; choose one with -Index ($((($images | ForEach-Object Label) -join '; ')))." }
            $Index = $images[0].Index
        }
        $image = $images | Where-Object Index -eq $Index | Select-Object -First 1
        if (-not $image) { throw "Image index $Index does not exist." }
        $protectedPaths = @($source.SourcePath, $source.ImageFile, $WorkDir, $env:TEMP)
        $disk = Assert-OrclSafeTarget -DiskNumber $DiskNumber -Fingerprint $DiskFingerprint -ProtectedPaths $protectedPaths -AllowVirtual:$AllowVirtual
        $script:OrclProgressState.ImageBytes = $image.SizeBytes
        $plan = Get-OrclPreflight -Source $source -Image $image -Disk $disk -RequiredArch $RequiredArch -RecoverySizeMB $RecoverySizeMB -UseBootEx:$UseBootEx -Verify:$Verify
        Test-OrclCancel
        if ($DryRun) { return $plan }
        if ($disk.Size -lt 60GB) { Write-OrclEvent warn 'Target is under 64 GB; Windows 11 may not have room for updates.' }
        Write-OrclEvent log ('Image : {0}' -f $image.Label)
        Write-OrclEvent log ('Target: disk {0} - {1} {2} ({3}, serial {4})' -f $disk.Number, $disk.FriendlyName, $disk.SizeText, $disk.BusType, $disk.SerialNumber)
        Test-OrclCancel

        . $next 'Partitioning target disk (all data will be erased)'
        $letters = @(Get-OrclFreeDriveLetter -Count 3)
        Write-OrclEvent log ('Temporary letters: System={0}: Windows={1}: Recovery={2}:' -f $letters[0], $letters[1], $letters[2])
        Initialize-OrclTargetDisk -DiskNumber $DiskNumber -Letters $letters -RecoverySizeMB $RecoverySizeMB -Fingerprint $disk.Fingerprint -ProtectedPaths $protectedPaths -AllowVirtual:$AllowVirtual
        Test-OrclCancel

        . $next 'Applying Windows image'
        Assert-OrclWriteIdentity $DiskNumber $disk.Fingerprint
        $null = Assert-OrclVolumeOwner $DiskNumber $letters[1] 3
        Install-OrclImage -Source $source -Index $Index -WindowsLetter $letters[1] -LogDir $logDir -Verify:$Verify
        Test-OrclCancel

        . $next 'Writing boot files'
        Assert-OrclWriteIdentity $DiskNumber $disk.Fingerprint
        $null = Assert-OrclVolumeOwner $DiskNumber $letters[0] 1
        $null = Assert-OrclVolumeOwner $DiskNumber $letters[1] 3
        $bootArch = Set-OrclBootFiles -WindowsLetter $letters[1] -SystemLetter $letters[0] -UseBootEx:$UseBootEx
        if ($image.Architecture -and $bootArch -ne $image.Architecture -and -not ($bootArch -eq 'x64' -and $image.Architecture -eq 'amd64')) {
            Write-OrclEvent warn "Image reports architecture '$($image.Architecture)' but boot manager is '$bootArch'."
        }

        . $next 'Setting up Windows Recovery Environment'
        Assert-OrclWriteIdentity $DiskNumber $disk.Fingerprint
        Test-OrclCancel
        $null = Assert-OrclVolumeOwner $DiskNumber $letters[1] 3
        $null = Assert-OrclVolumeOwner $DiskNumber $letters[2] 4
        $recoveryOk = Set-OrclRecovery -DiskNumber $DiskNumber -Fingerprint $disk.Fingerprint -WindowsLetter $letters[1] -RecoveryLetter $letters[2]

        . $next 'Finalizing disk'
        Assert-OrclWriteIdentity $DiskNumber $disk.Fingerprint
        $expectedBoot = if ($image.Architecture -eq 'amd64') { 'x64' } else { $image.Architecture }
        $checks = @(Test-OrclDeployment -DiskNumber $DiskNumber -WindowsLetter $letters[1] -SystemLetter $letters[0] -Architecture $expectedBoot -RecoveryOk:$recoveryOk)
        $offline = Dismount-OrclTarget -DiskNumber $DiskNumber -Fingerprint $disk.Fingerprint -Letters $letters -TakeOffline:(-not $KeepOnline)
        $letters = $null
        Write-OrclEvent progress 'Done' -Percent 100
        $reportParams = @{
            DiskNumber=$DiskNumber
            Image=$image.Label
            Verification=$checks
            Elapsed=((Get-Date) - $started)
            TakenOffline=[bool]$offline
            OfflineRequested=(-not $KeepOnline)
            BootArch=$bootArch
            RecoveryOk=[bool]$recoveryOk
        }
        $report = Save-OrclReport @reportParams
        $succeeded = $report.Status -ne 'Failed'
        Write-OrclEvent status "Disk $DiskNumber - $($report.Status). Review the deployment report."
        $report
    }
    finally {
        if ($letters) {
            Write-OrclEvent log 'Releasing temporary drive letters after failure.'
            try { Dismount-OrclTarget -DiskNumber $DiskNumber -Fingerprint $disk.Fingerprint -Letters $letters }
            catch { Write-OrclEvent warn "Skipped drive-letter cleanup. $($_.Exception.Message)" }
        }
        if (-not $DryRun -and $source -and $source.Extracted) {
            if ($succeeded -and -not $KeepExtracted) {
                Write-OrclEvent log "Removing extracted files in $($source.ExtractDir)"
                Remove-OrclExtractedImage $source
            }
            elseif (-not $succeeded) {
                Write-OrclEvent log "Extracted image kept for retry: $($source.ExtractDir)"
            }
        }
        $script:OrclProgressState = $null
        $diskLock.Dispose()
        Exit-OrclNoSleep
    }
}

#endregion

# BEGIN ENGINE EXTENSIONS
if ($PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Engine'))) {
    foreach ($extension in Get-ChildItem (Join-Path $PSScriptRoot 'Engine') -Filter '*.ps1' -File | Sort-Object Name) {
        . $extension.FullName
    }
}
# END ENGINE EXTENSIONS
Export-ModuleMember -Function *-Orcl*
