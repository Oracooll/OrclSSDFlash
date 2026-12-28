function Read-OrclDeviceCatalog {
    param([string]$Path)
    $builtIn = @(
        'Laptop 7|Snapdragon X|arm64'
        'Laptop 7|Intel|x64'
        'Laptop 6|Intel|x64'
        'Laptop 5|Intel|x64'
        'Laptop 4|Intel|x64'
        'Laptop 4|AMD|x64'
        'Laptop 3|Intel|x64'
        'Laptop 3|AMD|x64'
        'Pro 7+|Intel|x64'
        'Pro 8|Intel|x64'
        'Pro 9|Intel|x64'
        'Pro 9|Microsoft SQ3|arm64'
        'Pro 10|Intel|x64'
        'Pro 11|Snapdragon X|arm64'
        'Pro 11|Intel|x64'
        'Laptop Studio|Intel|x64'
        'Laptop Studio 2|Intel|x64'
        'Laptop Go|Intel, removable SSD models only|x64'
        'Laptop Go 2|Intel|x64'
        'Laptop Go 3|Intel|x64'
    )
    $names = @{}
    foreach ($row in $builtIn) {
        $model, $cpu, $arch = $row.Split('|')
        $label = "Surface $model ($cpu, $arch)"
        $names[$label] = $true
        $format = if ($model -like '*Studio*') { 'Check SSD length in the service guide' } else { 'M.2 2230 NVMe' }
        [pscustomobject]@{
            Content = $label
            Tag = $arch
            ToolTip = "$format | 256 GB+ suggested | Windows 11 | Architecture check only, hardware unverified"
        }
    }
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf)) {
        if ((Get-Item -LiteralPath $Path).Length -gt 65536) { throw 'Device catalog exceeds 64 KB.' }
        $items = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($item in $items) {
            if ($item.Name -isnot [string] -or $item.Name.Trim().Length -lt 2 -or $item.Name -notmatch '^[\w .()+-]{2,70}$' -or
                $item.Architecture -isnot [string] -or $item.Architecture -notin 'arm64','x64') {
                throw 'Expected a device Name and Architecture (arm64 or x64).'
            }
            $label = "$($item.Name.Trim()) ($($item.Architecture), custom)"
            if ($names.ContainsKey($label)) { throw "Duplicate model: $label" }
            $names[$label] = $true
            [pscustomobject]@{Content=$label; Tag=$item.Architecture; ToolTip='Custom profile. Verify SSD and Windows compatibility.'}
        }
    }
}

function Test-OrclArchitecture {
    param([string]$Required, [string]$Actual)
    if (-not $Required) { return $true }
    if ($Actual -eq 'amd64') { $Actual = 'x64' }
    $Actual -eq $Required
}
