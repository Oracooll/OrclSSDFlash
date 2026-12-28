Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Recovery downloads' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem, System.IO.Compression
        function New-TestDownload([string]$Path) {
            $zip = [IO.Compression.ZipFile]::Open($Path,'Create')
            $writer = [IO.StreamWriter]::new($zip.CreateEntry('sources/install.wim').Open())
            $writer.Write('simulated WIM')
            $writer.Dispose()
            $zip.Dispose()
        }
        It 'verifies ZIP contents and SHA256' {
            $file = Join-Path $TestDrive 'new.part'
            New-TestDownload $file
            $expected = (Get-FileHash $file).Hash
            Get-OrclVerifiedDownload $file $expected | Should Be $expected
            { Get-OrclVerifiedDownload $file ('f' * 64) } | Should Throw 'mismatch'
        }
        It 'retains a same-name existing file when verification fails' {
            $original = Join-Path $TestDrive 'Surface.zip'
            Set-Content -LiteralPath $original -Value 'preserve'
            $file = Join-Path $TestDrive 'invalid.part'
            Set-Content -LiteralPath $file -Value 'not a zip'
            { Complete-OrclDownload $file $TestDrive @{Name='Surface.zip'; ExpectedHash=''} } | Should Throw
            Get-Content $original | Should Be 'preserve'
        }
        It 'preserves existing images with different content and reuses an identical one' {
            $initial = Join-Path $TestDrive 'base.zip'
            New-TestDownload $initial
            $file = Join-Path $TestDrive 'new2.part'
            Copy-Item $initial $file
            Complete-OrclDownload $file $TestDrive @{Name='base.zip'; ExpectedHash=''} | Should Be $initial
            Set-Content -LiteralPath $initial -Value 'preserve'
            New-TestDownload $file
            $new = Complete-OrclDownload $file $TestDrive @{Name='base.zip'; ExpectedHash=''}
            $new | Should Not Be $initial
            Get-Content $initial | Should Be 'preserve'
        }
        It 'reports pause and elapsed transfer statistics' {
            $sink = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
            Set-OrclHost -Sink $sink
            try {
                $transfer = @{ Name='Test.zip' }
                Write-OrclDownloadState $transfer 0 1024 'paused' -CanPause
                $transfer.Tick = [datetime]::UtcNow.AddSeconds(-2)
                Write-OrclDownloadState $transfer 512 1024 'inProgress' -CanPause
                $events = $sink.ToArray()
                $events[0].Data.CanPause | Should Be $true
                $events[0].Data.EtaSeconds | Should Be -1
                $events[1].Data.SpeedBps | Should BeGreaterThan 0
            }
            finally { Set-OrclHost }
        }
        It 'honors cancellation while verifying' {
            $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
            $queue.Enqueue(@{Name='cancel-download'})
            Set-OrclHost -Control @{ Cancel=$false; Commands=$queue }
            try { { Test-OrclDownloadCancel } | Should Throw 'cancelled' }
            finally { Set-OrclHost }
        }
    }
}
