Import-Module (Join-Path $PSScriptRoot '../src/FlashEngine.psm1') -Force
Describe 'SSD health and sampling' {
    $disk = [pscustomobject]@{BusType='USB'; FriendlyName='Bridge'; LogicalSectorSize=512; PhysicalSectorSize=4096}
    It 'leaves missing counters blank' {
        $r = Get-OrclHealthReport $disk $null $null
        $r.Stats['Endurance remaining (%, estimated)'] | Should BeNullOrEmpty
        $r.Stats['Temperature (C)'] | Should BeNullOrEmpty
        $r.Warnings.Count | Should Be 0
    }
    It 'warns about a hot worn drive with reported errors' {
        $c = [pscustomobject]@{Temperature=78; Wear=101; MediaErrors=3; PowerOnHours=500; TotalBytesWritten=2e12}
        $r = Get-OrclHealthReport $disk $null $c
        $r.Stats['Endurance remaining (%, estimated)'] | Should Be 0
        $r.Stats['Power-on hours'] | Should Be 500
        $r.Warnings.Count | Should Be 3
    }
    It 'checks three aligned regions on a read-only stream and rejects short reads' {
        $stream = [IO.MemoryStream]::new((New-Object byte[] 4MB), $false)
        try {
            Test-OrclSampleRead $stream 4MB 4096
            $stream.Position | Should Be (4MB)
            { Test-OrclSampleRead $stream 5MB 512 } | Should Throw
            { Test-OrclSampleRead $stream 4MB 0 } | Should Throw
        }
        finally { $stream.Dispose() }
    }
}
InModuleScope FlashEngine {
    Describe 'Diagnostic identity and fallback' {
        Mock Get-Disk {
            [pscustomobject]@{
                UniqueId='mock'; SerialNumber=' 123 '; Size=256GB
                LogicalSectorSize=512; PhysicalSectorSize=4096
                BusType='USB'; FriendlyName='Test bridge'; HealthStatus='Healthy'
            }
        }
        Mock Get-OrclPhysicalDevices { throw 'No telemetry' }
        Mock Enter-OrclDiskLock { [IO.MemoryStream]::new() }
        It 'rejects media replacement before looking up counters' {
            { Get-OrclDiskDiagnostics 42 'wrong' } | Should Throw
            Assert-MockCalled Get-OrclPhysicalDevices -Times 0 -Exactly -Scope It
        }
        It 'retains sector and model data when the bridge hides counters' {
            $r = Get-OrclDiskDiagnostics 42 ('mock|123|{0}' -f 256GB)
            $r.Text | Should Match 'Test bridge'
            $r.Text | Should Match 'Physical sector .+4096'
            $r.Text | Should Match 'Temperature .+Unavailable'
        }
    }
}
