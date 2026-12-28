Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Post-selection target identity' {
        It 'refuses duplicate identities even when disk numbers differ' {
            Mock Get-OrclProtectedDisk { @{} }
            Mock Get-Partition {}
            Mock Get-Disk {
                foreach ($id in 991,992) {
                    [pscustomobject]@{
                        Number=$id; UniqueId='bridge'; SerialNumber='same'; Size=128GB; FriendlyName='USB'
                        BusType='USB'; LogicalSectorSize=512; PartitionStyle='RAW'; IsBoot=$false; IsSystem=$false; IsOffline=$false
                    }
                }
            }
            $rows = @(Get-OrclDiskCandidate)
            $rows.Count | Should Be 2
            @($rows | Where-Object Eligible).Count | Should Be 0
            $rows[1].Status | Should Match 'Ambiguous'
        }
        It 'refuses to take a replacement offline or remove its volume mounts' {
            Mock Get-Disk { [pscustomobject]@{UniqueId='other';SerialNumber='changed';Size=128GB;IsBoot=$false;IsSystem=$false} }
            Mock Set-Disk { throw 'Refusing physical operation' }
            Mock Remove-PartitionAccessPath { throw 'Refusing physical operation' }
            { Dismount-OrclTarget -DiskNumber 991 -Letters X,Y,Z -Fingerprint 'original' -TakeOffline } | Should Throw 'changed'
            Assert-MockCalled Set-Disk -Times 0 -Exactly
            Assert-MockCalled Remove-PartitionAccessPath -Times 0 -Exactly
        }
        It 'rejects duplicate or invalid temporary drive letters before building a disk script' {
            { New-OrclDiskpartScript 991 Z Z X } | Should Throw
            { New-OrclDiskpartScript 991 Z YY X } | Should Throw
            New-OrclDiskpartScript 991 Z Y X | Should Match 'select disk 991'
        }
        It 'honors cancellation before launching a process' {
            Set-OrclHost -Control @{Cancel=$true}
            try { { Invoke-OrclNative 'missing-native-program.exe' } | Should Throw 'Cancelled' }
            finally { Set-OrclHost }
        }
    }

    Describe 'Recovery session validation' {
        It 'accepts HTTPS Microsoft links only' {
            Test-OrclRecoveryUrl 'https://download.microsoft.com/file.zip' | Should Be $true
            foreach ($bad in 'http://download.microsoft.com/path','https://microsoft.com.other.org/file','file:///C:/test','non-url') {
                Test-OrclRecoveryUrl $bad | Should Be $false
            }
        }
        It 'processes cancellation queued behind late pause events' {
            $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
            $queue.Enqueue(@{Name='pause-download'})
            $queue.Enqueue(@{Name='cancel-download'})
            Set-OrclHost -Control @{Cancel=$false;Commands=$queue}
            try { { Test-OrclDownloadCancel } | Should Throw 'cancelled' }
            finally { Set-OrclHost }
        }
    }
}
