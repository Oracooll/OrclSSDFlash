Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Service exports' {
        It 'handles empty history' {
            $file = Join-Path $TestDrive 'empty.json'
            $null = Export-OrclHistory -Path $file -Directory $TestDrive
            ([IO.File]::ReadAllText($file) -replace '\s','') | Should Be '[]'
        }
        It 'loads and exports valid entries, escapes HTML, neutralizes CSV formulas and ignores invalid JSON' {
            $checks = @('Windows','UEFI','BCD','WinRE','GPT' | ForEach-Object { [pscustomobject]@{Name=$_;Passed=$true;Detail='Verified'} })
            $options = @{DiskNumber=991; BootArch='arm64'; Elapsed=[timespan]::Zero; Directory=$TestDrive; Image='=1+2<script>'; Verification=$checks; RecoveryOk=$true}
            $null = Save-OrclReport @options
            Set-Content -LiteralPath (Join-Path $TestDrive 'deployment-corrupt.json') -Value '{'
            @(Get-OrclHistory -Directory $TestDrive).Count | Should Be 1
            $html = Export-OrclHistory -Path (Join-Path $TestDrive 'history.html') -Directory $TestDrive
            [IO.File]::ReadAllText($html) | Should Match '&lt;script&gt;'
            $csv = Export-OrclHistory -Path (Join-Path $TestDrive 'history.csv') -Directory $TestDrive
            (Import-Csv $csv).Image | Should Be "'=1+2<script>"
            $json = Export-OrclHistory -Path (Join-Path $TestDrive 'history.json') -Directory $TestDrive
            $null = Export-OrclHistory -Path $json -Directory $TestDrive
            ([IO.File]::ReadAllText($json) | ConvertFrom-Json).BootArch | Should Be 'arm64'
            { Export-OrclHistory -Path (Join-Path $TestDrive 'history.exe') -Directory $TestDrive } | Should Throw
        }
        It 'includes only diagnosis summaries and tool metadata' {
            $logs = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'logs')
            Set-Content -LiteralPath (Join-Path $logs.FullName 'sample.log') -Value '[01:00:00] WARN   serial secret123'
            $path = Export-OrclDiagnostics -Path (Join-Path $TestDrive 'logs.zip') -Directory $TestDrive
            $zip = [IO.Compression.ZipFile]::OpenRead($path)
            try {
                $zip.Entries.Count | Should Be 3
                foreach ($entry in $zip.Entries) {
                    $reader = [IO.StreamReader]::new($entry.Open())
                    try { $reader.ReadToEnd() | Should Not Match 'secret123' }
                    finally { $reader.Dispose() }
                }
            }
            finally { $zip.Dispose() }
        }
    }

    Describe 'Service target checks' {
        Mock Assert-OrclAdmin {}
        Mock Invoke-OrclNative { throw 'Refusing native command in tests.' }
        Mock Add-PartitionAccessPath { throw 'Refusing mount in tests.' }
        Mock Remove-PartitionAccessPath { throw 'Refusing unmount in tests.' }
        It 'blocks a substituted service disk before any change' {
            Mock Assert-OrclSafeTarget { throw 'Target identity mismatch' }
            { Invoke-OrclService -Action RepairBoot -DiskNumber 991 -Fingerprint 'sample' } | Should Throw 'identity mismatch'
            Assert-MockCalled Invoke-OrclNative -Times 0 -Exactly
            Assert-MockCalled Add-PartitionAccessPath -Times 0 -Exactly
        }
        It 'rejects an unexpected GPT layout' {
            Mock Get-Partition { [pscustomobject]@{PartitionNumber=1;DiskNumber=991} }
            { Assert-OrclServiceLayout 991 } | Should Throw
        }
        It 'inspects an existing system without mounting any hidden volume' {
            Mock Assert-OrclSafeTarget { [pscustomobject]@{ IsOffline=$false; SizeText='256 GB' } }
            Mock Assert-OrclServiceLayout { @(1,2,[pscustomobject]@{DriveLetter='Z'},4) }
            Mock Assert-OrclVolumeOwner {}
            Mock Assert-OrclServicePath {}
            Mock Get-OrclPeMachine { 'arm64' }
            Invoke-OrclService -Action Inspect -DiskNumber 991 -Fingerprint 'sample' | Should Match 'Windows arm64'
            Assert-MockCalled Invoke-OrclNative -Times 0 -Exactly
            Assert-MockCalled Add-PartitionAccessPath -Times 0 -Exactly
        }
        It 'revalidates protected paths and releases only its own temporary mount after cancellation' {
            Mock Assert-OrclSafeTarget { [pscustomobject]@{ IsOffline=$false; SizeText='256 GB' } }
            Mock Assert-OrclServiceLayout { @([pscustomobject]@{DriveLetter=''},2,[pscustomobject]@{DriveLetter='Z'},4) }
            Mock Assert-OrclVolumeOwner {}
            Mock Assert-OrclServicePath {}
            Mock Get-OrclPeMachine { 'arm64' }
            Mock Get-OrclFreeDriveLetter { 'X' }
            Mock Add-PartitionAccessPath { $script:Control.Cancel = $true }
            Mock Remove-PartitionAccessPath {}
            Set-OrclHost -Control @{Cancel=$false}
            try {
                { Invoke-OrclService -Action RepairBoot -DiskNumber 991 -Fingerprint 'sample' -ProtectedPaths 'T:\work' } | Should Throw 'Cancelled'
                Assert-MockCalled Assert-OrclSafeTarget -ParameterFilter { $ProtectedPaths -contains 'T:\work' -and $Fingerprint -eq 'sample' } -Scope It
                Assert-MockCalled Add-PartitionAccessPath -Exactly -Times 1 -Scope It
                Assert-MockCalled Remove-PartitionAccessPath -Exactly -Times 1 -Scope It -ParameterFilter { $DiskNumber -eq 991 -and $PartitionNumber -eq 1 -and $AccessPath -eq 'X:\' }
                Assert-MockCalled Invoke-OrclNative -Exactly -Times 0 -Scope It
            }
            finally { Set-OrclHost }
        }
    }
}
