Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Simulated deployment pipeline' {
        Mock Enter-OrclDiskLock { [IO.MemoryStream]::new() }
            Mock Assert-OrclAdmin {}
        Mock Enter-OrclNoSleep {}
        Mock Exit-OrclNoSleep {}
        Mock Get-OrclAppDataDir { $TestDrive }
        Mock Get-OrclSystemTool { 'mock-tool' }
        Mock Invoke-OrclNative { throw 'Unexpected native call' }
        Mock Invoke-OrclDiskpart { throw 'Unexpected disk operation' }
        Mock Assert-OrclSafeTarget {
            [pscustomobject]@{
                Number=991; Size=128GB; FriendlyName='Simulated'; SizeText='128 GB'
                BusType='USB'; SerialNumber='sample'; Fingerprint='unit-test'
            }
        }
        Mock Get-OrclImageInfo {
            [pscustomobject]@{ Index=1; SizeBytes=22GB; Name='Home'; Architecture='arm64'; Label='Home ARM64' }
        }
        Mock Get-OrclFreeDriveLetter { 'Z','Y','X' }
        Mock Initialize-OrclTargetDisk {}
        Mock Assert-OrclVolumeOwner {}
        Mock Assert-OrclWriteIdentity {}
        Mock Install-OrclImage { Write-OrclEvent progress 'Applying Windows image' -Percent 50 }
        Mock Set-OrclBootFiles { 'arm64' }
        Mock Set-OrclRecovery { $true }
        Mock Test-OrclDeployment {
            'Windows','UEFI','BCD','WinRE','GPT' | ForEach-Object {
                [pscustomobject]@{ Name=$_; Passed=$true; Detail='Simulated' }
            }
        }
        Mock Dismount-OrclTarget { $true }
        $source = [pscustomobject]@{
            ImageFile='mock.wim'; SourcePath='mock.wim'; SwmPattern=$null
            Images=@(Get-OrclImageInfo -ImageFile mock.wim); Extracted=$false
        }

        It 'runs all seven stages and writes one report in the test directory' {
            $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
            Set-OrclHost -Sink $queue
            try {
                $results = @(Invoke-OrclFlash -DiskNumber 991 -DiskFingerprint 'unit-test' -Prepared $source -RequiredArch arm64 -WorkDir $TestDrive)
                $results.Count | Should Be 1
                $report = $results[0]
                $report.Status | Should Be 'Success'
                $report.TakenOffline | Should Be $true
                $report.RecoveryOk | Should Be $true
                $report.Checks.Count | Should Be 6
                $report.ReportPath.StartsWith($TestDrive) | Should Be $true
                (Test-Path -LiteralPath $report.ReportPath) | Should Be $true
                $events = $queue.ToArray()
                @($events | Where-Object { $_.Kind -eq 'status' -and $_.Message -like 'Step *' }).Count | Should Be 7
                $points = @($events | Where-Object Kind -eq 'progress' | ForEach-Object Percent)
                $points[-1] | Should Be 100
                ($points -contains 50) | Should Be $true
                $script:OrclProgressState | Should BeNullOrEmpty
                Assert-MockCalled Initialize-OrclTargetDisk -Exactly -Times 1 -ParameterFilter { $Fingerprint -eq 'unit-test' }
                Assert-MockCalled Test-OrclDeployment -Exactly -Times 1 -ParameterFilter { $WindowsLetter -eq 'Y' -and $Architecture -eq 'arm64' }
                Assert-MockCalled Invoke-OrclNative -Exactly -Times 0
                Assert-MockCalled Invoke-OrclDiskpart -Exactly -Times 0
            }
            finally { Set-OrclHost }
        }
        It 'preserves a partial result when Windows refuses to take the target offline' {
            Mock Dismount-OrclTarget { $false }
            $report = Invoke-OrclFlash -DiskNumber 991 -DiskFingerprint 'unit-test' -Prepared $source -RequiredArch arm64 -WorkDir $TestDrive
            $report.Status | Should Be 'Partial'
            $report.TakenOffline | Should Be $false
        }
        It 'stops after a hot-swap before applying Windows' {
            Mock Assert-OrclWriteIdentity { throw 'Target changed' }
            { Invoke-OrclFlash -DiskNumber 991 -DiskFingerprint 'unit-test' -Prepared $source -RequiredArch arm64 -WorkDir $TestDrive } | Should Throw 'Target changed'
            Assert-MockCalled Install-OrclImage -Times 0 -Exactly -Scope It
            Assert-MockCalled Set-OrclBootFiles -Times 0 -Exactly -Scope It
            $script:OrclProgressState | Should BeNullOrEmpty
        }
    }
}
