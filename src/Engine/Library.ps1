# Library entries are read-only snapshots. Never mount, hydrate or delete media
# while indexing. Opening an image performs the authoritative DISM checks.
function Get-OrclLibraryUsage {
    param([object[]]$Items)
    $total = [long]0
    $duplicates = [long]0
    $count = 0
    foreach ($row in $Items) {
        if (-not $row) { continue }
        $count++
        $total += [long]$row.SizeBytes
        if ($row.DuplicateOf) { $duplicates += [long]$row.SizeBytes }
    }
    [pscustomobject]@{ Count = $count; TotalBytes = $total; DuplicateBytes = $duplicates }
}

function Set-OrclLibraryDuplicates {
    param([object[]]$Items)
    # Compare complete ordered SWM sets, never just the first file.
    foreach ($group in @($Items | Where-Object Valid | Group-Object SizeBytes | Where-Object Count -gt 1)) {
        $seen = @{}
        foreach ($row in $group.Group) {
            Test-OrclCancel
            try {
                $digests = foreach ($part in $row.ImageParts) {
                    (Get-FileHash -LiteralPath $part -Algorithm SHA256 -ErrorAction Stop).Hash
                }
                $key = $digests -join ':'
                if (-not $key) { continue }
                if ($seen.ContainsKey($key)) {
                    $row.DuplicateOf = $seen[$key]
                    $row.Note += " | Duplicate of $($row.DuplicateOf)"
                }
                else { $seen[$key] = $row.Path }
            }
            catch { $row.Note += ' | Could not compare file contents' }
        }
    }
}

function Get-OrclImageLibrary {
    [CmdletBinding()]
    param([object[]]$Roots, [switch]$CheckDuplicates)
    $manual = [bool]$Roots
    if (-not $Roots) { $Roots = Get-OrclImageSearchRoot }
    $skip = '^(Windows|Program Files.*|ProgramData|\$Recycle\.Bin|System Volume Information|AppData|node_modules|\.git)$'
    $cloudMask = 0x400000 -bor 0x40000 -bor 0x1000
    $visited = @{}
    $entries = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Queue[object]]::new()
    foreach ($root in @($Roots | Sort-Object -Descending -Property { if ($_ -is [string]) { 3 } else { $_.Depth } })) {
        if ($root -is [string]) { $root = [pscustomobject]@{ Path=$root; Depth=3 } }
        $pending.Enqueue($root)
    }
    while ($pending.Count) {
        Test-OrclCancel
        $dir = $pending.Dequeue()
        try {
            $folder = Get-Item -LiteralPath $dir.Path -ErrorAction Stop
            if (-not $folder.PSIsContainer -or ([long]$folder.Attributes -band $cloudMask)) { continue }
            if ($visited.ContainsKey($folder.FullName)) { continue }
            $visited[$folder.FullName] = $true
            $children = @(Get-ChildItem -LiteralPath $folder.FullName -ErrorAction Stop)
        }
        catch { continue }
        foreach ($file in $children) {
            if ($file.PSIsContainer) {
                if ($dir.Depth -gt 0 -and $file.Name -notmatch $skip -and
                    -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    $pending.Enqueue([pscustomobject]@{ Path=$file.FullName; Depth=$dir.Depth - 1 })
                }
                continue
            }
            if ($file.Extension -notmatch '^\.(zip|wim|esd|swm)$' -or $file.Name -match '^(boot|winre)\.wim$') { continue }
            if ($file.Extension -eq '.zip' -and -not $manual -and $file.Name -notmatch 'surface|recovery' -and $file.Length -lt 3GB) { continue }
            Test-OrclCancel
            $parts = @($file)
            $kind = $file.Extension.Substring(1).ToUpperInvariant()
            if ($kind -eq 'SWM') {
                if ($file.BaseName -match '^(.*?)(\d+)$' -and ($children.Name -contains ($Matches[1] + '.swm'))) { continue }
                $pattern = '^' + [regex]::Escape($file.BaseName) + '\d*\.swm$'
                $parts = @($children | Where-Object { -not $_.PSIsContainer -and $_.Name -match $pattern } | Sort-Object Name)
            }
            $valid = $true
            $note = 'Load to inspect Windows editions'
            if ($parts | Where-Object { [long]$_.Attributes -band $cloudMask }) {
                $valid = $false
                $note = 'Cloud-only image. Make it available offline first.'
            }
            elseif ($kind -eq 'ZIP') {
                try {
                    $hits = @(Find-OrclZipImageEntry $file.FullName)
                    if (-not ($hits | Where-Object Name -Match '^install\.(swm|esd|wim)$')) { throw 'No primary image' }
                    $note = 'Contains ' + (($hits | ForEach-Object Name) -join ', ')
                }
                catch {
                    if ($file.Name -notmatch 'surface|recovery') { continue }
                    $valid = $false
                    $note = 'Missing or unreadable Windows installation image'
                }
            }
            $label = $file.Name
            if ($folder.Name -eq 'sources' -and $folder.Parent) { $label += ' ' + $folder.Parent.Name }
            else { $label += ' ' + $folder.Name }
            $info = ConvertFrom-OrclImageName $label
            $language = ''
            if ($label -match '(?<![A-Za-z])([a-z]{2})[-_]([a-z]{2})(?![A-Za-z])') {
                $candidate = $Matches[1].ToLowerInvariant() + '-' + $Matches[2].ToUpperInvariant()
                try { $language = [Globalization.CultureInfo]::GetCultureInfo($candidate).Name }
                catch { $language = '' }
            }
            $entries.Add([pscustomobject]@{
                Path=$file.FullName; Name=$file.Name; Kind=$kind
                SizeBytes=(Get-OrclSum $parts Length); Modified=$file.LastWriteTime
                Model=$info.Model; Architecture=$info.Architecture; Build=$info.Build
                Valid=$valid; Note=$note; Language=$language; DuplicateOf=''
                ImageParts=@($parts | ForEach-Object FullName)
            })
        }
    }
    $ordered = @($entries | Sort-Object @{ Expression='Valid'; Descending=$true }, @{ Expression='Modified'; Descending=$true }, Path)
    if ($CheckDuplicates) { Set-OrclLibraryDuplicates $ordered }
    $ordered
}

