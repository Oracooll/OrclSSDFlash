function Remove-OrclExtractedImage {
    param($Source)
    if (-not $Source -or -not $Source.Extracted -or -not $Source.ExtractDir) { return }
    $dir = Get-Item -LiteralPath $Source.ExtractDir -Force -ErrorAction SilentlyContinue
    if (-not $dir -or $dir.Name -notmatch '^OrclImage-[0-9a-f]{32}$' -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    foreach ($path in $Source.ExtractedFiles) {
        if ([IO.Path]::GetDirectoryName($path) -ne $dir.FullName -or [IO.Path]::GetFileName($path) -notmatch $script:ImageFilePattern) { continue }
        try {
            [IO.File]::Delete($path)
            [IO.File]::Delete("$path.partial")
        }
        catch { Write-OrclEvent warn "Could not remove extracted file: $path" }
    }
    try { [IO.Directory]::Delete($dir.FullName,$false) }
    catch { Write-OrclEvent warn "Work folder retained: $($dir.FullName)" }
}