Import-Module (Join-Path $PSScriptRoot '../src/FlashEngine.psm1') -Force
InModuleScope FlashEngine {
    Describe 'Release verification' {
        It 'compares versions numerically and checks the owner and file' {
            Mock Invoke-OrclUpdateRequest { @{
                tag_name='v2.10.0'
                assets=@(@{name='OrclSSDFlash.exe';digest=('sha256:' + ('a'*64));browser_download_url='https://github.com/Oracooll/OrclSSDFlash/releases/download/v2.10.0/OrclSSDFlash.exe'})
            } }
            (Get-OrclRelease 2.9.0).Newer | Should Be $true
            (Get-OrclRelease 2.10.0).Newer | Should Be $false
        }
        It 'rejects mismatched owner and invalid checksum metadata' {
            Mock Invoke-OrclUpdateRequest { @{
                tag_name='v2.10.0'
                assets=@(@{name='OrclSSDFlash.exe';digest=('sha256:' + ('a'*64));browser_download_url='https://github.com/example/OrclSSDFlash/releases/download/v2.10.0/OrclSSDFlash.exe'})
            } }
            { Get-OrclRelease 2.9.0 } | Should Throw 'location'
        }
        It 'accepts only HTTPS asset redirects to known GitHub file hosts' {
            Test-OrclAssetRedirect 'https://release-assets.githubusercontent.com/file?test=1' | Should Be $true
            foreach ($bad in 'http://objects.githubusercontent.com/file','https://objects.githubusercontent.com.example.org/file','https://example.org@objects.githubusercontent.com/file','https://objects.githubusercontent.com:8080/file','/relative') {
                Test-OrclAssetRedirect $bad | Should Be $false
            }
        }
        It 'discards a mismatched update' {
            Mock Invoke-OrclUpdateRequest { return ,([Text.Encoding]::ASCII.GetBytes('corrupt')) }
            $path = Join-Path $TestDrive 'new.exe'
            $release = @{ Url='https://github.com/Oracooll/OrclSSDFlash/releases/download/v2.0.0/OrclSSDFlash.exe'; Sha256=('a'*64) }
            { Save-OrclUpdate $release $path } | Should Throw 'did not match'
            (Test-Path $path) | Should Be $false
            @(Get-ChildItem $TestDrive -Filter '*.part').Count | Should Be 0
        }
        It 'verifies and saves a matching file only once' {
            Mock Invoke-OrclUpdateRequest { return ,([Text.Encoding]::ASCII.GetBytes('abc')) }
            $path = Join-Path $TestDrive 'matching.exe'
            $release = @{ Url='https://github.com/Oracooll/OrclSSDFlash/releases/download/v2.0.0/OrclSSDFlash.exe'; Sha256='ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' }
            Save-OrclUpdate $release $path | Should Match 'Verified'
            (Get-FileHash $path).Hash | Should Be $release.Sha256
            { Save-OrclUpdate $release $path } | Should Throw 'new'
            Assert-MockCalled Invoke-OrclUpdateRequest -Times 1 -Exactly -Scope It
        }
        It 'refuses a malformed checksum before transfer and honors cancellation after transfer' {
            Mock Invoke-OrclUpdateRequest {
                $script:Control.Cancel = $true
                return ,([Text.Encoding]::ASCII.GetBytes('abc'))
            }
            $path = Join-Path $TestDrive 'cancelled.exe'
            $release = @{ Url='https://github.com/Oracooll/OrclSSDFlash/releases/download/v2.0.0/OrclSSDFlash.exe'; Sha256='invalid' }
            { Save-OrclUpdate $release $path } | Should Throw 'checksum'
            Assert-MockCalled Invoke-OrclUpdateRequest -Times 0 -Exactly -Scope It
            $release.Sha256='a'*64
            Set-OrclHost -Control @{Cancel=$false}
            try { { Save-OrclUpdate $release $path } | Should Throw 'Cancelled' }
            finally { Set-OrclHost }
            (Test-Path $path) | Should Be $false
        }
    }
}
