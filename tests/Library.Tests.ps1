Import-Module (Join-Path $PSScriptRoot '..\src\FlashEngine.psm1') -Force

InModuleScope FlashEngine {
    Describe 'Recovery library' {
        It 'indexes standalone images and detects duplicates by contents' {
            $root = New-Item -Path (Join-Path $TestDrive 'Images') -ItemType Directory
            foreach ($name in 'SurfacePro9_x64_26100_en-US.wim','copy.esd','Winre.wim','boot.wim') {
                Set-Content -LiteralPath (Join-Path $root.FullName $name) -Value 'same'
            }
            Set-Content -LiteralPath (Join-Path $root.FullName 'distinct.esd') -Value 'else'
            $rows = @(Get-OrclImageLibrary -Roots @($root.FullName,$root.FullName) -CheckDuplicates)
            $rows.Count | Should Be 3
            ($rows | Where-Object Kind -eq 'WIM').Language | Should Be 'en-US'
            ($rows | Where-Object Kind -eq 'WIM').Model | Should Be 'Surface Pro 9'
            $usage = Get-OrclLibraryUsage $rows
            $usage.Count | Should Be 3
            $usage.DuplicateBytes | Should Be $rows[0].SizeBytes
            $usage.TotalBytes | Should Be ($rows[0].SizeBytes * 3)
        }
        It 'does not classify different sets with an identical first SWM as duplicates' {
            $root = New-Item -Path (Join-Path $TestDrive 'Sets') -ItemType Directory
            foreach ($set in 'A','B') {
                $folder = New-Item -Path (Join-Path $root.FullName "$set\sources") -ItemType Directory -Force
                Set-Content -LiteralPath (Join-Path $folder.FullName 'install.swm') -Value 'same'
                Set-Content -LiteralPath (Join-Path $folder.FullName 'install2.swm') -Value $set
            }
            $rows = @(Get-OrclImageLibrary -Roots @([pscustomobject]@{Path=$root.FullName;Depth=2}) -CheckDuplicates)
            $rows.Count | Should Be 2
            $rows[0].ImageParts.Count | Should Be 2
            (Get-OrclLibraryUsage $rows).DuplicateBytes | Should Be 0
        }
        It 'skips unrelated bad ZIPs but shows unusable recovery images' {
            $root = New-Item -Path (Join-Path $TestDrive 'Bad') -ItemType Directory
            foreach ($name in 'test.zip','SurfaceRecovery.zip') {
                Set-Content -LiteralPath (Join-Path $root.FullName $name) -Value 'broken'
            }
            $rows = @(Get-OrclImageLibrary -Roots $root.FullName)
            $rows.Count | Should Be 1
            $rows[0].Valid | Should Be $false
        }
        It 'supports an empty or unavailable folder' {
            @(Get-OrclImageLibrary -Roots (Join-Path $TestDrive 'Unavailable')).Count | Should Be 0
            (Get-OrclLibraryUsage @()).TotalBytes | Should Be 0
        }
    }
}
