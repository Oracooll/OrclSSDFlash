Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Operation ownership' {
        It 'refuses a second operation until the first has released its handle' {
            $number = Get-Random -Minimum 100000 -Maximum 200000
            $guard = Enter-OrclDiskLock $number
            try { { Enter-OrclDiskLock $number } | Should Throw }
            finally { $guard.Dispose() }
            (Enter-OrclDiskLock $number).Dispose()
        }
        It 'revalidates before invoking diskpart' {
            Mock Assert-OrclSafeTarget { throw 'Identity changed' }
            Mock Invoke-OrclDiskpart { throw 'Unexpected call' }
            { Initialize-OrclTargetDisk -DiskNumber 991 -Letters Z,Y,X -Fingerprint 'original' } | Should Throw 'Identity changed'
            Assert-MockCalled Invoke-OrclDiskpart -Times 0 -Exactly
        }
        It 'rejects a reassigned drive letter or wrong partition' {
            Mock Get-Partition { [pscustomobject]@{DiskNumber=991; PartitionNumber=3} }
            { Assert-OrclVolumeOwner 992 Z 3 } | Should Throw
            { Assert-OrclVolumeOwner 991 Z 1 } | Should Throw
            (Assert-OrclVolumeOwner 991 Z 3).DiskNumber | Should Be 991
        }
    }

    Describe 'Disk warnings' {
        It 'distinguishes Windows, partitioned and uninitialized media' {
            $partition = New-Item -Path (Join-Path $TestDrive 'Windows\System32\config') -ItemType Directory -Force
            Mock Get-Partition { [pscustomobject]@{ AccessPaths=@($TestDrive) } }
            Get-OrclDataWarning ([pscustomobject]@{PartitionStyle='RAW'}) | Should BeNullOrEmpty
            $disk = [pscustomobject]@{Number=991; PartitionStyle='GPT'}
            Get-OrclDataWarning $disk | Should Match 'Back up'
            New-Item -Path (Join-Path $partition.FullName 'SYSTEM') -ItemType File | Out-Null
            Get-OrclDataWarning $disk | Should Match 'Windows installation'
        }
    }

    Describe 'Verified offline status' {
        Mock Write-OrclEvent {}
        Mock Set-Disk {}
        It 'confirms success only when Windows reports offline' {
            Mock Get-Disk { [pscustomobject]@{ IsOffline=$true } }
            Dismount-OrclTarget -DiskNumber 991 -TakeOffline | Should Be $true
        }
        It 'reports false if Windows still reports online' {
            Mock Get-Disk { [pscustomobject]@{ IsOffline=$false } }
            Dismount-OrclTarget -DiskNumber 991 -TakeOffline | Should Be $false
        }
        It 'reports false when the operation fails' {
            Mock Set-Disk { throw 'Access denied' }
            Dismount-OrclTarget -DiskNumber 991 -TakeOffline | Should Be $false
        }
    }
}
