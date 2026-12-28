function Get-OrclDeploymentProgress {
    param([hashtable]$State, [double]$Percent)
    $bounds = @(0,5,8,12,88,93,98,100)
    $step = [math]::Min(7, [math]::Max(1, [int]$State.Step))
    $percent = [math]::Max(0.0, [math]::Min(100.0, $Percent))
    $total = $bounds[$step - 1] + ($bounds[$step] - $bounds[$step - 1]) * $percent / 100
    $label = ' | step {0}/7 {1:N0}% | overall' -f $step, $percent
    if ($step -eq 4 -and $percent -gt 0 -and $percent -lt 100 -and $State.ImageBytes -gt 0) {
        $elapsed = ((Get-Date) - $State.Started).TotalSeconds
        if ($elapsed -ge 2) {
            $speed = $State.ImageBytes * $percent / (100.0 * $elapsed * 1MB)
            $remaining = $elapsed * (100 - $percent) / $percent
            $label = ' | image {0:N0}% ~{1:N1} MB/s, ~{2:N0}s left | overall' -f $percent, $speed, $remaining
        }
    }
    [pscustomobject]@{ Total=$total; Label=$label }
}

function Test-OrclRecoveryCopy {
    param([string]$Source, [string]$Destination)
    $original = Get-FileHash -LiteralPath $Source -Algorithm SHA256 -ErrorAction Stop
    $copy = Get-FileHash -LiteralPath $Destination -Algorithm SHA256 -ErrorAction Stop
    if (-not $original.Hash -or $copy.Hash -ne $original.Hash) { throw 'WinRE copy verification failed.' }
    $true
}

function Test-OrclRecoveryAttributes {
    param([int]$DiskNumber)
    # Get-Partition omits the GPT platform-required bit.
    $commands = @("select disk $DiskNumber", 'select partition 4', 'detail partition', 'exit')
    $detail = Invoke-OrclDiskpart ($commands -join [Environment]::NewLine)
    if ($detail.Output -notmatch '(?i)\b(?:0x)?8000000000000001\b') {
        throw 'Could not confirm GPT recovery attributes 0x8000000000000001.'
    }
}

function Test-OrclDeployment {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][ValidatePattern('^[a-z]$')][string]$WindowsLetter,
        [Parameter(Mandatory)][ValidatePattern('^[a-z]$')][string]$SystemLetter,
        [Parameter(Mandatory)][string]$Architecture,
        [bool]$RecoveryOk
    )
    $windows = "$($WindowsLetter):\Windows\System32"
    $firmware = "$($SystemLetter):\EFI"
    $boot = "$firmware\Microsoft\Boot"
    $tests = [ordered]@{
        'Windows' = {
            $null = Assert-OrclVolumeOwner $DiskNumber $WindowsLetter 3
            foreach ($name in 'config\SYSTEM','config\SOFTWARE','ntoskrnl.exe','winload.efi') {
                if ((Get-Item -LiteralPath "$windows\$name" -Force -ErrorAction Stop).Length -le 0) { throw "Empty file $name." }
            }
            if ((Get-OrclPeMachine "$windows\winload.efi") -ne $Architecture) { throw 'OS loader and boot manager architectures differ.' }
        }
        'UEFI' = {
            $null = Assert-OrclVolumeOwner $DiskNumber $SystemLetter 1
            $fallback = @{ arm64='bootaa64.efi'; x64='bootx64.efi'; x86='bootia32.efi' }[$Architecture]
            if (-not $fallback) { throw 'Unsupported EFI architecture.' }
            foreach ($path in "$boot\bootmgfw.efi","$firmware\Boot\$fallback") {
                if ((Get-OrclPeMachine $path) -ne $Architecture) { throw "Wrong architecture in $path." }
            }
        }
        'BCD' = {
            $tool = Get-OrclSystemTool 'bcdedit.exe'
            $storeArg = '/store "{0}\BCD" /enum ' -f $boot
            $manager = Invoke-OrclNative $tool ($storeArg + '{bootmgr}') -Quiet
            $loader = Invoke-OrclNative $tool ($storeArg + '{default}') -Quiet
            if ($manager.Output -notmatch '\\EFI\\Microsoft\\Boot\\bootmgfw\.efi' -or
                $loader.Output -notmatch '\\Windows\\system32\\winload\.efi' -or
                $loader.Output -notmatch "partition=$($WindowsLetter):") { throw 'BCD boot manager, loader or Windows volume could not be confirmed.' }
        }
        'WinRE' = {
            if (-not $RecoveryOk) { throw 'WinRE copy or registration incomplete.' }
        }
        'GPT' = {
            $types = @('c12a7328-f81f-11d2-ba4b-00a0c93ec93b','e3c9e316-0b5c-4db8-817d-f92df00215ae',
                'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',$script:GptRecovery)
            $layout = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Sort-Object PartitionNumber)
            if ($layout.Count -ne 4) { throw 'Unexpected partition count.' }
            for ($n = 0; $n -lt 4; $n++) {
                if ($layout[$n].PartitionNumber -ne ($n+1) -or ([string]$layout[$n].GptType).Trim('{}') -ne $types[$n]) {
                    throw "Wrong GPT type at partition $($n + 1)."
                }
            }
            Test-OrclRecoveryAttributes $DiskNumber
        }
    }
    foreach ($name in $tests.Keys) {
        Test-OrclCancel
        try {
            $null = & $tests[$name]
            [pscustomobject]@{ Name=$name; Passed=$true; Detail='Verified' }
        }
        catch [OperationCanceledException] { throw }
        catch {
            Write-OrclEvent warn "$name verification failed. $($_.Exception.Message)"
            [pscustomobject]@{ Name=$name; Passed=$false; Detail=$_.Exception.Message }
        }
    }
}

function ConvertTo-OrclHtml {
    param([string]$Value)
    [Net.WebUtility]::HtmlEncode($Value)
}

function Save-OrclReport {
    param(
        [int]$DiskNumber, [string]$Image, [object[]]$Verification,
        [timespan]$Elapsed, [bool]$TakenOffline, [string]$BootArch,
        [bool]$RecoveryOk, [bool]$OfflineRequested,
        [string]$Directory = (Join-Path (Get-OrclAppDataDir) 'reports')
    )
    $checks = @($Verification)
    if ($OfflineRequested) {
        $detail = if ($TakenOffline) { 'Confirmed' } else { 'Offline status unconfirmed. Use Windows safe removal.' }
        $checks += [pscustomobject]@{ Name='Offline'; Passed=$TakenOffline; Detail=$detail }
    }
    $status = 'Success'
    foreach ($required in 'Windows','UEFI','BCD','WinRE','GPT') {
        $check = @($checks | Where-Object Name -eq $required)
        if ($check.Count -ne 1 -or -not $check[0].Passed) {
            if ($required -ne 'WinRE') { $status = 'Failed'; break }
            $status = 'Partial'
        }
    }
    if ($status -eq 'Success' -and (-not $RecoveryOk -or ($OfflineRequested -and -not $TakenOffline))) { $status = 'Partial' }
    $report = [pscustomobject][ordered]@{
        Timestamp=[datetime]::UtcNow.ToString('o'); DiskNumber=$DiskNumber; Image=$Image
        BootArch=$BootArch; RecoveryOk=$RecoveryOk; TakenOffline=$TakenOffline; Elapsed=$Elapsed
        Status=$status; Checks=$checks; ReportPath=''
    }
    try {
        $null = [IO.Directory]::CreateDirectory($Directory)
        $base = Join-Path $Directory ('deployment-{0:yyyyMMdd-HHmmss}-{1}' -f (Get-Date), [guid]::NewGuid())
        $rows = foreach ($check in $checks) {
            $result = if ($check.Passed) { 'Pass' } else { 'Review' }
            '<tr><td>{0}</td><td>{1}</td><td>{2}</td></tr>' -f (ConvertTo-OrclHtml $check.Name), $result, (ConvertTo-OrclHtml $check.Detail)
        }
        $html = @"
<!doctype html><html lang="en"><meta charset="utf-8"><title>OrclSSDFlash deployment report</title>
<style>body{font:16px/1.5 Segoe UI,sans-serif;max-width:980px;margin:6vh auto;padding:1rem;color:#153653}td,th{padding:.75rem;text-align:left;border-bottom:1px solid #ccd9e3}table{border-collapse:collapse;width:100%}td{overflow-wrap:anywhere}</style>
<h1>OrclSSDFlash &middot; $status</h1>
<p>$($report.Timestamp) &middot; Disk $DiskNumber &middot; $(ConvertTo-OrclHtml $BootArch) &middot; $Elapsed</p>
<p>$(ConvertTo-OrclHtml $Image)</p>
<table><thead><tr><th>Check</th><th>Result</th><th>Details</th></tr></thead><tbody>$($rows -join '')</tbody></table>
<p>Offline checks cover the files and partition layout. First boot requires testing on the target device.</p></html>
"@
        [IO.File]::WriteAllText("$base.html", $html)
        $report.ReportPath = "$base.html"
        $record = $report | Select-Object * -ExcludeProperty Elapsed
        $record | Add-Member -NotePropertyName Elapsed -NotePropertyValue $Elapsed.ToString('c')
        [IO.File]::WriteAllText("$base.tmp", ($record | ConvertTo-Json -Depth 5))
        [IO.File]::Move("$base.tmp", "$base.json")
        Write-OrclEvent log "Deployment report saved to $base.html"
    }
    catch { Write-OrclEvent warn "Could not save complete deployment report. $($_.Exception.Message)" }
    $report
}

