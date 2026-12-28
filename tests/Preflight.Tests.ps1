Import-Module (Join-Path $PSScriptRoot '../src/FlashEngine.psm1') -Force
InModuleScope FlashEngine {
    Describe 'Preflight checks' {
        It 'rejects a missing or mismatched SWM segment' {
            $header = New-Object byte[] 44
            [Text.Encoding]::ASCII.GetBytes('MSWIM').CopyTo($header,0)
            $header[40]=1
            $header[42]=2
            $path = Join-Path $TestDrive 'install.swm'
            [IO.File]::WriteAllBytes($path,$header)
            { Test-OrclSplitImage $path } | Should Throw
            $part = Join-Path $TestDrive 'install2.swm'
            $header[40]=2
            [IO.File]::WriteAllBytes($part,$header)
            Test-OrclSplitImage $path
            $extra = Join-Path $TestDrive 'install3.swm'
            [IO.File]::WriteAllBytes($extra,$header)
            { Test-OrclSplitImage $path } | Should Throw 'Unexpected split image part'
            [IO.File]::Delete($extra)
            $header[24]=5
            [IO.File]::WriteAllBytes($part,$header)
            { Test-OrclSplitImage $path } | Should Throw
        }
        It 'exits before partitioning in dry mode' {
            Mock Enter-OrclDiskLock { [IO.MemoryStream]::new() }
            Mock Assert-OrclAdmin {}
            Mock Enter-OrclNoSleep {}
            Mock Exit-OrclNoSleep {}
            Mock Assert-OrclSafeTarget { [pscustomobject]@{ Number=23; Size=128GB; FriendlyName='Test' } }
            Mock Initialize-OrclTargetDisk { throw 'Unexpected write' }
            Mock Get-OrclImageInfo { [pscustomobject]@{ Index=1; SizeBytes=22GB; Name='Home'; Architecture='arm64' } }
            Mock Get-OrclFreeDriveLetter { 'Z','Y','X' }
            Mock Get-OrclSystemTool { 'mock' }
            $source = [pscustomobject]@{ ImageFile='mock.wim'; SourcePath='mock.wim'; SwmPattern=$null; Images=@(Get-OrclImageInfo -ImageFile mock.wim); Extracted=$false }
            Invoke-OrclFlash -DiskNumber 23 -Prepared $source -DryRun -RequiredArch arm64 | Should Match 'select disk 23'
            { Invoke-OrclFlash -DiskNumber 23 -Prepared $source -DryRun -RequiredArch x64 } | Should Throw
            Assert-MockCalled Initialize-OrclTargetDisk -Times 0 -Exactly
        }
    }
}
InModuleScope FlashEngine {
    Describe 'Virtual target safeguards' {
        Mock Enter-OrclDiskLock { [IO.MemoryStream]::new() }
            Mock Assert-OrclAdmin {}
        Mock Invoke-OrclDiskpart { throw 'Refusing physical commands' }
        It 'checks backing storage before VHDX creation' {
            Mock Get-Volume { [pscustomobject]@{SizeRemaining=1GB} }
            { New-OrclTestDisk $TestDrive } | Should Throw '2 GB'
            Assert-MockCalled Invoke-OrclDiskpart -Times 0 -Exactly
        }
        It 'validates the new attachment and scripts only expandable VHDX creation' {
            Mock Get-Volume { [pscustomobject]@{SizeRemaining=50GB} }
            Mock Invoke-OrclDiskpart {}
            Mock Get-DiskImage { [pscustomobject]@{Attached=$true; Size=64GB} }
            New-OrclTestDisk $TestDrive | Should Match '\.vhdx$'
            Assert-MockCalled Invoke-OrclDiskpart -ParameterFilter { $Script -match 'maximum=65536 type=expandable' -and $Script -notmatch '\bclean\b' }
        }
        It 'handles cancellation before any VHDX writes' {
            Mock Get-Volume { [pscustomobject]@{SizeRemaining=50GB} }
            Set-OrclHost -Control @{Cancel=$true}
            try { { New-OrclTestDisk $TestDrive } | Should Throw 'Cancelled' }
            finally { Set-OrclHost }
            Assert-MockCalled Invoke-OrclDiskpart -Times 0 -Exactly -Scope It
        }
    }
}
