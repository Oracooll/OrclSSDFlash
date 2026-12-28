#Requires -Version 5.1
# Builds ..\OrclSSDFlash.exe (next to this source folder) with the C# compiler that ships
# with .NET Framework 4.x. No SDK or downloads needed.
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$src = Join-Path $root 'src'
$dist = Split-Path -Parent $root
$icon = Join-Path $root 'assets\app.ico'

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'csc.exe (.NET Framework 4.x) not found.' }

$sma = Get-ChildItem (Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation') -Recurse -Filter System.Management.Automation.dll |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $sma) { throw 'System.Management.Automation.dll not found in the GAC.' }

# Fail the build on script syntax errors.
$extensions = @(Get-ChildItem (Join-Path $src 'Engine') -Filter '*.ps1' -File | Sort-Object Name)
$scripts = @('FlashEngine.psm1','OrclSSDFlash.ps1') + @($extensions | ForEach-Object { "Engine\$($_.Name)" })
foreach ($f in $scripts) {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $src $f), [ref]$null, [ref]$errors)
    if ($errors) { throw "Syntax errors in ${f}:`n$($errors | Out-String)" }
    $bytes = [IO.File]::ReadAllBytes((Join-Path $src $f))
    if ($bytes | Where-Object { $_ -gt 127 }) { throw "$f contains non-ASCII characters (Windows PowerShell 5.1 would misread them)." }
}

if (-not (Test-Path $icon)) { & (Join-Path $root 'assets\make-icon.ps1') -OutFile $icon }
$out = Join-Path $dist 'OrclSSDFlash.exe'

$cscArgs = @(
    '/nologo', '/target:winexe', '/platform:anycpu', '/optimize+',
    "/out:$out",
    "/win32icon:$icon",
    "/win32manifest:$(Join-Path $src 'app.manifest')",
    "/reference:$sma",
    '/reference:System.Windows.Forms.dll',
    '/reference:System.Core.dll',
    "/resource:$(Join-Path $src 'FlashEngine.psm1'),FlashEngine.psm1",
    "/resource:$(Join-Path $src 'OrclSSDFlash.ps1'),OrclSSDFlash.ps1",
    "/resource:$(Join-Path $src 'Languages\bg-BG.json'),bg-BG.json",
    (Join-Path $src 'Launcher.cs')
)
foreach ($file in $extensions) {
    $cscArgs += "/resource:$($file.FullName),Engine.$($file.Name)"
}
& $csc @cscArgs
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }
Get-Item $out | Select-Object FullName, Length, LastWriteTime
