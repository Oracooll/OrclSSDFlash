function Test-OrclAssetRedirect {
    param([uri]$Uri)
    $Uri.IsAbsoluteUri -and $Uri.Scheme -eq 'https' -and $Uri.IsDefaultPort -and
        -not $Uri.UserInfo -and $Uri.Host -in 'release-assets.githubusercontent.com','objects.githubusercontent.com','github-releases.githubusercontent.com'
}

function Invoke-OrclUpdateRequest {
    param([uri]$Uri, [switch]$Asset)
    Test-OrclCancel
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    # Limit TLS changes to this request. A flash or Edge session may be active.
    $handler.SslProtocols = [Security.Authentication.SslProtocols]::Tls12
    $client = [Net.Http.HttpClient]::new($handler)
    try {
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('OrclSSDFlash')
        $client.Timeout = if ($Asset) { [TimeSpan]::FromSeconds(60) } else { [TimeSpan]::FromSeconds(12) }
        $client.MaxResponseContentBufferSize = if ($Asset) { 32MB } else { 2MB }
        for ($hop = 0; $hop -le 3; $hop++) {
            Test-OrclCancel
            $request = $client.GetAsync($Uri)
            while (-not $request.IsCompleted) {
                Test-OrclCancel
                Start-Sleep -Milliseconds 100
            }
            $response = $request.GetAwaiter().GetResult()
            try {
                Test-OrclCancel
                if ([int]$response.StatusCode -eq 200) {
                    if ($Asset) { return ,$response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult() }
                    return ($response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop)
                }
                $location = $response.Headers.Location
                if ($Asset -and [int]$response.StatusCode -in 301,302,303,307,308 -and $location -and (Test-OrclAssetRedirect $location)) {
                    $Uri = $location
                    continue
                }
                throw "Unexpected GitHub response (HTTP $([int]$response.StatusCode))."
            }
            finally { $response.Dispose() }
        }
        throw 'Too many download redirects.'
    }
    finally { $client.Dispose() }
}

function Get-OrclRelease {
    param([string]$CurrentVersion)
    $base = 'https://api.github.com/repos/Oracooll/OrclSSDFlash/releases/latest'
    $release = Invoke-OrclUpdateRequest -Uri $base
    if ($release.tag_name -cnotmatch '\Av(\d+\.\d+\.\d+)\z') { throw 'Unexpected release version.' }
    $version = [version]$Matches[1]
    $asset = @($release.assets | Where-Object name -ceq 'OrclSSDFlash.exe')
    if ($asset.Count -ne 1 -or $asset[0].digest -notmatch '\Asha256:([a-f0-9]{64})\z') { throw 'Missing release checksum.' }
    $digest = $Matches[1]
    $url = "https://github.com/Oracooll/OrclSSDFlash/releases/download/v$version/OrclSSDFlash.exe"
    if ($asset[0].browser_download_url -cne $url) { throw 'Unexpected update location.' }
    [pscustomobject]@{Version=$version; Newer=($version -gt [version]$CurrentVersion); Url=$url; Sha256=$digest}
}

function Save-OrclUpdate {
    param($Release, [string]$Path)
    if ([IO.Path]::GetExtension($Path) -ne '.exe' -or (Test-Path -LiteralPath $Path)) { throw 'Choose a new .exe file name for the update.' }
    if ($Release.Url -cnotmatch '\Ahttps://github\.com/Oracooll/OrclSSDFlash/releases/download/v\d+\.\d+\.\d+/OrclSSDFlash\.exe\z') { throw 'Unexpected release URL.' }
    if ($Release.Sha256 -notmatch '\A[a-f0-9]{64}\z') { throw 'Invalid release checksum.' }
    Test-OrclCancel
    $bytes = Invoke-OrclUpdateRequest -Uri $Release.Url -Asset
    Test-OrclCancel
    $temp = "$Path.$([guid]::NewGuid()).part"
    try {
        $file = [IO.File]::Open($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $file.Write($bytes, 0, $bytes.Length)
            $file.Position = 0
            if ($file.Length -eq 0 -or (Get-FileHash -InputStream $file -Algorithm SHA256 -ErrorAction Stop).Hash -ne $Release.Sha256) {
                throw 'The downloaded file did not match the published GitHub digest.'
            }
        }
        finally { $file.Dispose() }
        Test-OrclCancel
        [IO.File]::Move($temp,$Path)
        "Verified GitHub SHA-256. Saved $Path"
    }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
