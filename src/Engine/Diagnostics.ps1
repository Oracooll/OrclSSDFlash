# Storage providers commonly omit counters, especially behind USB bridges.
function Get-OrclCounterValue {
    param($Provider, [string]$Name)
    if ($Provider -and $Provider.PSObject.Properties[$Name]) { $Provider.$Name }
}

function Get-OrclHealthReport {
    param($Disk, $PhysicalDisk, $Counters)
    $warning = @()
    $health = Get-OrclCounterValue $PhysicalDisk 'HealthStatus'
    if (-not $health -or $health -eq 'Unknown') { $health = Get-OrclCounterValue $Disk 'HealthStatus' }
    if ($health -in 'Warning', 'Unhealthy', 'Degraded', 'Critical') { $warning += "Device reports $health health." }
    $temp = Get-OrclCounterValue $Counters 'Temperature'
    if ($temp -le 0 -or $temp -gt 150) { $temp = $null }
    if ($temp -ge 70) { $warning += 'High temperature. Let the drive cool before writing.' }
    $wear = Get-OrclCounterValue $Counters 'Wear'
    $remaining = if ($null -ne $wear -and $wear -ge 0 -and $wear -le 255) {
        [math]::Max(0, 100 - [int]$wear)
    }
    if ($null -ne $remaining -and $remaining -le 10) { $warning += 'Low estimated endurance.' }
    $readErrors = Get-OrclCounterValue $Counters 'ReadErrorsUncorrected'
    $writeErrors = Get-OrclCounterValue $Counters 'WriteErrorsUncorrected'
    $mediaErrors = Get-OrclCounterValue $Counters 'MediaErrors'
    if ($readErrors -gt 0 -or $writeErrors -gt 0 -or $mediaErrors -gt 0) { $warning += 'Uncorrected or media errors reported. Inspect the SSD before writing.' }
    $logical = Get-OrclCounterValue $Disk 'LogicalSectorSize'
    $physical = Get-OrclCounterValue $Disk 'PhysicalSectorSize'
    if ($Disk.BusType -eq 'USB' -and $logical -and $logical -ne 512) { $warning += 'USB bridge reports non-512-byte logical sectors.' }
    $written = Get-OrclCounterValue $Counters 'TotalBytesWritten'
    if ($null -eq $written) { $written = Get-OrclCounterValue $PhysicalDisk 'TotalBytesWritten' }
    $units = Get-OrclCounterValue $Counters 'DataUnitsWritten'
    if ($null -eq $written -and $null -ne $units -and $Disk.BusType -eq 'NVMe') {
        $written = [decimal]$units * 512000
    }
    $stats = [ordered]@{
        'Storage health' = $health
        'Temperature (C)' = $temp
        'Endurance remaining (%, estimated)' = $remaining
        'Power-on hours' = Get-OrclCounterValue $Counters 'PowerOnHours'
        'Host writes (TB)' = $(if ($null -ne $written) { '{0:N2}' -f ($written / 1e12) })
        'Media errors' = $mediaErrors
        'Uncorrected read errors' = $readErrors
        'Uncorrected write errors' = $writeErrors
        'Logical sector (bytes)' = $logical
        'Physical sector (bytes)' = $physical
        'Connection' = $Disk.BusType
        'USB enclosure / model' = $(if ($Disk.BusType -eq 'USB') { $Disk.FriendlyName })
    }
    [pscustomobject]@{ Stats=$stats; Warnings=$warning }
}

function Test-OrclSampleRead {
    param([IO.Stream]$Stream, [long]$Size, [int]$SectorSize)
    if ($SectorSize -notin 512,4096 -or $Size -lt 3MB) { throw 'Unsupported sector or disk size for sampled read.' }
    $buffer = New-Object byte[] 1MB
    foreach ($index in 0..2) {
        Test-OrclCancel
        $offset = [long]([math]::Floor((($Size - $buffer.Length) * $index / 2) / $SectorSize) * $SectorSize)
        [void]$Stream.Seek($offset, [IO.SeekOrigin]::Begin)
        if ($Stream.Read($buffer, 0, $buffer.Length) -ne $buffer.Length) { throw "Incomplete sample read at byte $offset." }
    }
}

function Get-OrclPhysicalDevices {
    Get-PhysicalDisk -ErrorAction Stop
}

function Get-OrclDiskDiagnostics {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][string]$DiskFingerprint,
        [switch]$SampleRead
    )
    $lock = Enter-OrclDiskLock -DiskNumber $DiskNumber
    try {
        $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
        $fingerprint = '{0}|{1}|{2}' -f $disk.UniqueId, ([string]$disk.SerialNumber).Trim(), $disk.Size
        if ($fingerprint -ne $DiskFingerprint) { throw 'The target changed. Refresh the disk list.' }
        $physical = $null
        $counters = $null
        try {
            $matchesById = @(Get-OrclPhysicalDevices | Where-Object {
                $_.Size -eq $disk.Size -and (
                    ($disk.UniqueId -and $_.UniqueId -eq $disk.UniqueId) -or
                    ($disk.SerialNumber -and ([string]$_.SerialNumber).Trim() -eq ([string]$disk.SerialNumber).Trim() -and $_.DeviceId -eq [string]$DiskNumber)
                )
            })
            if ($matchesById.Count -eq 1) {
                $physical = $matchesById[0]
                $counters = Get-StorageReliabilityCounter -PhysicalDisk $physical -ErrorAction Stop
            }
        }
        catch { Write-OrclEvent warn 'The storage provider did not return all reliability counters.' }
        $report = Get-OrclHealthReport $disk $physical $counters
        if ($SampleRead) {
            Test-OrclCancel
            $stream = [IO.File]::Open("\\.\PhysicalDrive$DiskNumber", [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                Test-OrclSampleRead -Stream $stream -Size $disk.Size -SectorSize $disk.LogicalSectorSize
                $report.Stats['Sample read'] = 'Passed (3 x 1 MiB only)'
            }
            finally { $stream.Dispose() }
        }
        $after = Get-Disk -Number $DiskNumber -ErrorAction Stop
        if (('{0}|{1}|{2}' -f $after.UniqueId, ([string]$after.SerialNumber).Trim(), $after.Size) -ne $DiskFingerprint) {
            throw 'The disk changed during the check. Refresh and retry.'
        }
        $lines = @("Disk $DiskNumber - $($disk.FriendlyName)", '')
        foreach ($entry in $report.Stats.GetEnumerator()) {
            $value = $(if ($null -eq $entry.Value -or '' -eq [string]$entry.Value) { 'Unavailable' } else { $entry.Value })
            $lines += "$($entry.Key) - $value"
        }
        $lines += '', 'Values depend on drive and enclosure support. A sample read checks only three regions.'
        foreach ($warning in $report.Warnings) { Write-OrclEvent warn $warning }
        [pscustomobject]@{ Text=($lines -join [Environment]::NewLine); Warnings=$report.Warnings }
    }
    finally { $lock.Dispose() }
}
