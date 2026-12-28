Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Post-install validation' {
        It 'reads the required and no-drive-letter GPT flags together' {
            Mock Invoke-OrclDiskpart { [pscustomobject]@{ Output='Attrib : 0X8000000000000001' } }
            Test-OrclRecoveryAttributes 991
            Assert-MockCalled Invoke-OrclDiskpart -ParameterFilter { $Script -match 'detail partition' -and $Script -notmatch 'clean|format|set id' }
        }
        It 'rejects incomplete GPT attributes' {
            Mock Invoke-OrclDiskpart { [pscustomobject]@{ Output='Attrib : 0X8000000000000000' } }
            { Test-OrclRecoveryAttributes 991 } | Should Throw
        }
        It 'rejects differing WinRE copies' {
            $source = Join-Path $TestDrive 'source'
            $target = Join-Path $TestDrive 'target'
            Set-Content $source 'WIM'
            Set-Content $target 'bad'
            { Test-OrclRecoveryCopy $source $target } | Should Throw
            Copy-Item $source $target -Force
            Test-OrclRecoveryCopy $source $target | Should Be $true
        }
        It 'combines weighted stage progress and reports estimated throughput' {
            $state = @{Step=4;Started=(Get-Date).AddSeconds(-30);ImageBytes=10GB}
            $progress = Get-OrclDeploymentProgress $state 50
            $progress.Total | Should Be 50
            $progress.Label | Should Match 'MB/s'
            (Get-OrclDeploymentProgress @{Step=7} 120).Total | Should Be 100
        }
        It 'validates generated boot and Windows layouts and identifies errors by check' {
            Mock Assert-OrclVolumeOwner {}
            Mock Get-Item { [pscustomobject]@{Length=1024} } -ParameterFilter { $LiteralPath -like 'Z:\Windows\*' }
            Mock Get-OrclPeMachine { 'arm64' }
            Mock Get-OrclSystemTool { 'bcdedit.exe' }
            Mock Invoke-OrclNative { [pscustomobject]@{Output='\EFI\Microsoft\Boot\bootmgfw.efi \Windows\system32\winload.efi partition=Z:'} }
            Mock Get-Partition {
                $counter = 0
                foreach ($id in 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b','e3c9e316-0b5c-4db8-817d-f92df00215ae','ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',$script:GptRecovery) {
                    $counter++
                    [pscustomobject]@{PartitionNumber=$counter;GptType=$id}
                }
            }
            Mock Test-OrclRecoveryAttributes {}
            $checks = @(Test-OrclDeployment -DiskNumber 991 -WindowsLetter Z -SystemLetter Y -Architecture arm64 -RecoveryOk:$true)
            @($checks | Where-Object Passed).Count | Should Be 5
            $bad = @(Test-OrclDeployment -DiskNumber 991 -WindowsLetter Z -SystemLetter Y -Architecture x64 -RecoveryOk:$false)
            @($bad | Where-Object Passed).Count | Should Be 2
        }
    }
    Describe 'Deployment reports' {
        It 'encodes untrusted names, handles partial and failed outcomes and stores history' {
            $checks = @('Windows','UEFI','BCD','WinRE','GPT' | ForEach-Object { [pscustomobject]@{Name=$_;Passed=$true;Detail='Verified'} })
            $options = @{DiskNumber=991; BootArch='arm64'; Elapsed=[timespan]::Zero; Directory=$TestDrive; Image='<script>bad</script>'; Verification=$checks; RecoveryOk=$true}
            $report = Save-OrclReport @options
            $report.Status | Should Be 'Success'
            [IO.File]::ReadAllText($report.ReportPath) | Should Match '&lt;script&gt;'
            @(Get-ChildItem $TestDrive -Filter '*.json').Count | Should Be 1
            (Save-OrclReport @options -OfflineRequested:$true).Status | Should Be 'Partial'
            $checks[3].Passed = $false
            (Save-OrclReport @options).Status | Should Be 'Partial'
            $checks[2].Passed = $false
            (Save-OrclReport @options).Status | Should Be 'Failed'
        }
    }
}
