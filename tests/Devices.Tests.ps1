Import-Module (Join-Path $PSScriptRoot '../src/FlashEngine.psm1') -Force
Describe 'Device library' {
    It 'distinguishes x64 and ARM64 Surface Pro 9 and Laptop 7' {
        foreach ($family in 'Pro 9','Laptop 7') {
            $profiles = @(Read-OrclDeviceCatalog | Where-Object Content -like "Surface $family (*")
            $profiles.Count | Should Be 2
            ($profiles.Tag | Sort-Object) -join ',' | Should Be 'arm64,x64'
        }
    }
    It 'requires known compatible architectures' {
        Test-OrclArchitecture x64 amd64 | Should Be $true
        Test-OrclArchitecture arm64 x64 | Should Be $false
        Test-OrclArchitecture arm64 '' | Should Be $false
    }
    It 'validates custom profiles' {
        $path = Join-Path $TestDrive profiles.json
        Set-Content $path '[{"Name":"My Surface","Architecture":"arm64"}]'
        @(Read-OrclDeviceCatalog $path)[-1].Tag | Should Be arm64
        Set-Content $path '[{"Name":"Test A","Architecture":"arm64"},{"Name":"Test B","Architecture":"x64"}]'
        @(Read-OrclDeviceCatalog $path)[-1].Tag | Should Be x64
        Set-Content $path '[{"Name":"  ","Architecture":"arm64"}]'
        { Read-OrclDeviceCatalog $path } | Should Throw
        Set-Content $path '[{"Name":"Invalid","Architecture":"unknown"}]'
        { Read-OrclDeviceCatalog $path } | Should Throw
    }
}
