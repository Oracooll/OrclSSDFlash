# Draws the app icon (an M.2 SSD with a lightning bolt) and writes a multi-size PNG-based .ico.
param([Parameter(Mandatory)][string]$OutFile)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function New-RoundedRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
    $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    $p
}

function New-IconPng([int]$size) {
    $bmp = New-Object Drawing.Bitmap $size, $size
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([Drawing.Color]::Transparent)
    $s = $size / 256.0

    $bg = New-RoundedRect (8 * $s) (8 * $s) (240 * $s) (240 * $s) (48 * $s)
    $g.FillPath((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(17, 24, 39))), $bg)

    # SSD stick
    $board = New-RoundedRect (44 * $s) (96 * $s) (168 * $s) (64 * $s) (10 * $s)
    $g.FillPath((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(37, 99, 235))), $board)
    $gold = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(250, 204, 21))
    for ($i = 0; $i -lt 5; $i++) { $g.FillRectangle($gold, (190 + 0) * $s, (104 + $i * 11) * $s, 14 * $s, 6 * $s) }
    $chip = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(30, 41, 59))
    $g.FillRectangle($chip, 62 * $s, 108 * $s, 40 * $s, 40 * $s)
    $g.FillRectangle($chip, 112 * $s, 108 * $s, 40 * $s, 40 * $s)

    # Lightning bolt
    $bolt = New-Object Drawing.Drawing2D.GraphicsPath
    $pts = @(@(146, 30), @(96, 132), @(128, 132), @(108, 226), @(166, 112), @(134, 112), @(156, 30)) |
        ForEach-Object { New-Object Drawing.PointF ($_[0] * $s), ($_[1] * $s) }
    $bolt.AddPolygon([Drawing.PointF[]]$pts)
    $g.FillPath((New-Object Drawing.SolidBrush ([Drawing.Color]::White)), $bolt)
    $g.DrawPath((New-Object Drawing.Pen ([Drawing.Color]::FromArgb(17, 24, 39)), (6 * $s)), $bolt)
    $g.FillPath((New-Object Drawing.SolidBrush ([Drawing.Color]::White)), $bolt)

    $g.Dispose()
    $ms = New-Object IO.MemoryStream
    $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    , $ms.ToArray()
}

$sizes = 16, 24, 32, 48, 64, 128, 256
$images = foreach ($sz in $sizes) { , (New-IconPng $sz) }

$out = New-Object IO.MemoryStream
$w = New-Object IO.BinaryWriter $out
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $dim = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
    $w.Write([byte]$dim); $w.Write([byte]$dim); $w.Write([byte]0); $w.Write([byte]0)
    $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]$images[$i].Length); $w.Write([uint32]$offset)
    $offset += $images[$i].Length
}
foreach ($img in $images) { $w.Write([byte[]]$img) }
$w.Flush()
New-Item -ItemType Directory -Path (Split-Path -Parent $OutFile) -Force | Out-Null
[IO.File]::WriteAllBytes($OutFile, $out.ToArray())
