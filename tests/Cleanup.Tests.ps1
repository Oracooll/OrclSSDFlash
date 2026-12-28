Import-Module (Join-Path $PSScriptRoot '../src/FlashEngine.psm1') -Force
Describe 'Scoped extraction cleanup' {
    It 'preserves unrelated files even in a managed folder' {
        $folder = Join-Path $TestDrive ('OrclImage-' + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($folder)
        $file = Join-Path $folder 'install.wim'
        $other = Join-Path $folder 'notes.txt'
        $outside = Join-Path $TestDrive 'install.wim'
        foreach ($path in $file,$other,$outside) { [IO.File]::WriteAllText($path,'keep') }
        $source = @{Extracted=$true;ExtractDir=$folder;ExtractedFiles=@($file,$other,$outside)}
        Remove-OrclExtractedImage $source
        Test-Path -LiteralPath $file | Should Be $false
        Test-Path -LiteralPath $other | Should Be $true
        Test-Path -LiteralPath $outside | Should Be $true
    }
}
InModuleScope FlashEngine {
    Describe 'Extraction isolation' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem, System.IO.Compression
        function New-TestImageZip([string]$Path, [string[]]$Names) {
            $archive = [IO.Compression.ZipFile]::Open($Path,'Create')
            try {
                foreach ($name in $Names) {
                    $writer = [IO.StreamWriter]::new($archive.CreateEntry($name).Open())
                    try { $writer.Write('simulated') } finally { $writer.Dispose() }
                }
            }
            finally { $archive.Dispose() }
        }
        It 'rejects duplicate names before extracting' {
            $zip = Join-Path $TestDrive 'duplicate.zip'
            New-TestImageZip $zip @('install.wim','INSTALL.WIM')
            { Find-OrclZipImageEntry $zip } | Should Throw 'Duplicate'
        }
        It 'removes temporary data after a failed metadata read' {
            Mock Get-OrclImageInfo { throw 'Invalid image metadata' }
            $zip = Join-Path $TestDrive 'failed.zip'
            New-TestImageZip $zip @('sources/install.wim')
            { Initialize-OrclImageSource -Path $zip -WorkDir $TestDrive } | Should Throw 'Invalid image metadata'
            @(Get-ChildItem $TestDrive -Filter 'OrclImage-*').Count | Should Be 0
            Test-Path $zip | Should Be $true
        }
    }
}