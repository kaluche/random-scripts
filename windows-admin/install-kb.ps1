<#
ASCII-only script.

Behavior:
- Detect local Windows version/build/arch.
- Search Microsoft Update Catalog for candidate update IDs.
- Resolve the real MSU download links from DownloadDialog.aspx.
- Select the full LCU based on actual MSU filename/size, not fragile detail HTML.
- Support manual -KB, -Url, and -FilePath overrides.
- Reuse local MSU only if it exactly matches the expected filename from Catalog.
- Install the selected MSU by default.
- Extract/install CABs only when explicitly requested.

Examples:
  .\install-kb.ps1 -Month 2026-06
  .\install-kb.ps1 -Month 2026-05
  .\install-kb.ps1 -Month 2026-05 -NoInstall
  .\install-kb.ps1 -Month 2026-05 -ForceDownload
  .\install-kb.ps1 -Month 2026-05 -KB KB5060842
  .\install-kb.ps1 -Month 2026-05 -Url https://catalog.s.download.windowsupdate.com/...
  .\install-kb.ps1 -Month 2026-05 -FilePath C:\temp\kb\update.msu
  .\install-kb.ps1 -Month 2026-05 -ExtractOnly
  .\install-kb.ps1 -Month 2026-05 -InstallCab
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d{4}-\d{2}$')]
    [string]$Month,

    [string]$WorkDir = "C:\temp\kb",

    [string]$KB,

    [string]$Url,

    [string]$FilePath,

    [switch]$NoInstall,

    [switch]$ForceDownload,

    [switch]$ForceExtract,

    [switch]$ExtractOnly,

    [switch]$InstallCab,

    [switch]$InstallMsu,

    [switch]$StrictCab
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "Continue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step {
    param([string]$Message)
    Write-Host "[*] $Message"
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[+] $Message"
}

function Write-Warn2 {
    param([string]$Message)
    Write-Host "[!] $Message"
}

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)

    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "Run this script from an elevated PowerShell console."
    }
}

function ConvertFrom-HtmlText {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ""
    }

    $Text = $Text -replace '<script[\s\S]*?</script>', ' '
    $Text = $Text -replace '<style[\s\S]*?</style>', ' '
    $Text = $Text -replace '<br\s*/?>', ' '
    $Text = $Text -replace '<[^>]+>', ' '
    $Text = [System.Net.WebUtility]::HtmlDecode($Text)
    $Text = $Text -replace '\s+', ' '

    return $Text.Trim()
}

function Convert-SizeToMB {
    param([string]$SizeText)

    if ([string]::IsNullOrWhiteSpace($SizeText)) {
        return 0
    }

    if ($SizeText -match '([\d\.,]+)\s*(GB|MB|KB)') {
        $n = [double]($matches[1] -replace ',', '.')
        switch ($matches[2].ToUpper()) {
            "GB" { return [math]::Round($n * 1024, 2) }
            "MB" { return [math]::Round($n, 2) }
            "KB" { return [math]::Round($n / 1024, 2) }
        }
    }

    return 0
}

function Get-LargestSizeText {
    param([string]$Text)

    $matches2 = [regex]::Matches($Text, '(\d+[\.,]?\d*)\s*(GB|MB|KB)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

    $bestText = ""
    $bestMb = 0

    foreach ($m in $matches2) {
        $candidate = $m.Value
        $mb = Convert-SizeToMB $candidate

        if ($mb -gt $bestMb) {
            $bestMb = $mb
            $bestText = $candidate
        }
    }

    return $bestText
}

function Get-LocalWindowsTarget {
    $cv = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    $os = Get-CimInstance Win32_OperatingSystem

    $build = [int]$cv.CurrentBuildNumber
    $displayVersion = $cv.DisplayVersion
    $installationType = $cv.InstallationType
    $archRaw = "$($os.OSArchitecture)"

    switch -Regex ($archRaw) {
        "64-bit|64 bits|AMD64|x64" { $arch = "x64"; break }
        "ARM64" { $arch = "arm64"; break }
        "32-bit|32 bits|86" { $arch = "x86"; break }
        default { throw "Unsupported CPU architecture: $archRaw" }
    }

    if ($installationType -eq "Server") {
        if ($os.Caption -match "2025") {
            $osFamily = "Windows Server 2025"
        }
        elseif ($os.Caption -match "2022") {
            $osFamily = "Windows Server 2022"
        }
        elseif ($os.Caption -match "2019") {
            $osFamily = "Windows Server 2019"
        }
        elseif ($os.Caption -match "2016") {
            $osFamily = "Windows Server 2016"
        }
        else {
            $osFamily = "Windows Server"
        }
    }
    elseif ($build -ge 22000) {
        $osFamily = "Windows 11"
    }
    else {
        $osFamily = "Windows 10"
    }

    [pscustomobject]@{
        Caption = $os.Caption
        OSFamily = $osFamily
        DisplayVersion = $displayVersion
        Build = $build
        Architecture = $arch
        OSArchitecture = $os.OSArchitecture
        InstallationType = $installationType
    }
}

function Get-RequiredBuildToken {
    param([int]$Build)

    if ($Build -ge 28000) { return "28000" }
    if ($Build -ge 26200) { return "26200" }
    if ($Build -ge 26100) { return "26100" }
    if ($Build -ge 22631) { return "22631" }
    if ($Build -ge 22621) { return "22621" }
    if ($Build -ge 22000) { return "22000" }
    if ($Build -ge 20348) { return "20348" }
    if ($Build -ge 19045) { return "19045" }
    if ($Build -ge 19044) { return "19044" }
    if ($Build -ge 19041) { return "19041" }
    if ($Build -ge 17763) { return "17763" }
    if ($Build -ge 14393) { return "14393" }

    throw "Unsupported build for automatic lookup: $Build"
}

function Get-EdgePath {
    $pf86 = [Environment]::GetFolderPath("ProgramFilesX86")
    $pf = [Environment]::GetFolderPath("ProgramFiles")

    $paths = @()

    if (-not [string]::IsNullOrWhiteSpace($pf86)) {
        $paths += Join-Path $pf86 "Microsoft\Edge\Application\msedge.exe"
    }

    if (-not [string]::IsNullOrWhiteSpace($pf)) {
        $paths += Join-Path $pf "Microsoft\Edge\Application\msedge.exe"
    }

    foreach ($p in $paths) {
        if (Test-Path $p) {
            return $p
        }
    }

    return $null
}

function Invoke-EdgeDumpDom {
    param([string]$Uri)

    $edge = Get-EdgePath

    if (-not $edge) {
        throw "Microsoft Edge was not found. Cannot use headless Catalog fallback."
    }

    $profile = Join-Path $env:TEMP ("edge-catalog-" + [guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Force -Path $profile | Out-Null

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $edge
    $psi.Arguments = "--headless --disable-gpu --disable-extensions --user-data-dir=""$profile"" --dump-dom ""$Uri"""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi

    [void]$p.Start()

    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()

    if (-not $p.WaitForExit(90000)) {
        try { $p.Kill() } catch {}
        throw "Edge headless timed out while loading Catalog."
    }

    try {
        Remove-Item -Path $profile -Recurse -Force -ErrorAction SilentlyContinue
    } catch {}

    if ([string]::IsNullOrWhiteSpace($stdout)) {
        throw "Edge headless returned empty DOM. Stderr: $stderr"
    }

    return $stdout
}

function Parse-CatalogRows {
    param([string]$Html)

    $rows = @()
    $guidRegex = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    $opts = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

    $trMatches = [regex]::Matches($Html, '<tr\b[^>]*>[\s\S]*?</tr>', $opts)

    foreach ($tr in $trMatches) {
        $trHtml = $tr.Value

        if ($trHtml -notmatch $guidRegex) {
            continue
        }

        $guid = $matches[0]

        $tdMatches = [regex]::Matches($trHtml, '<td\b[^>]*>(?<cell>[\s\S]*?)</td>', $opts)

        $cells = @()

        foreach ($td in $tdMatches) {
            $cells += ConvertFrom-HtmlText $td.Groups["cell"].Value
        }

        $rowText = ($cells -join " ").Trim()

        if ([string]::IsNullOrWhiteSpace($rowText)) {
            $rowText = ConvertFrom-HtmlText $trHtml
        }

        if ($rowText -notmatch 'KB\d{7}' -and $rowText -notmatch 'Cumulative Update') {
            continue
        }

        $title = ""

        foreach ($c in $cells) {
            if ($c -match 'KB\d{7}' -and $c -match 'Update') {
                $title = $c
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($title)) {
            $title = $rowText
        }

        $kb = ""

        if ($rowText -match '(KB\d{7})') {
            $kb = $matches[1].ToUpper()
        }
        elseif ($rowText -match '(kb\d{7})') {
            $kb = $matches[1].ToUpper()
        }

        $sizeText = Get-LargestSizeText -Text $rowText
        $sizeMB = Convert-SizeToMB $sizeText

        $rows += [pscustomobject]@{
            Guid = $guid
            Title = $title
            KB = $kb
            Size = $sizeText
            SizeMB = $sizeMB
            RowText = $rowText
        }
    }

    if (-not $rows -or $rows.Count -eq 0) {
        $guidMatches = [regex]::Matches($Html, $guidRegex) | ForEach-Object { $_.Value } | Select-Object -Unique

        foreach ($g in $guidMatches) {
            $rows += [pscustomobject]@{
                Guid = $g
                Title = ""
                KB = ""
                Size = ""
                SizeMB = 0
                RowText = ""
            }
        }
    }

    return @($rows | Sort-Object Guid -Unique)
}

function Get-CatalogRows {
    param(
        [string]$Query,
        [string]$DebugPrefix
    )

    $encoded = [uri]::EscapeDataString($Query)
    $uri = "https://www.catalog.update.microsoft.com/Search.aspx?q=$encoded"

    Write-Step "Catalog search: $Query"

    $html = ""

    try {
        $resp = Invoke-WebRequest `
            -Uri $uri `
            -UseBasicParsing `
            -Headers @{
                "User-Agent" = "Mozilla/5.0"
                "Accept" = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            }

        $html = $resp.Content
        $rows = Parse-CatalogRows -Html $html

        if ($rows -and $rows.Count -gt 0) {
            return @($rows)
        }
    }
    catch {
        Write-Warn2 "Invoke-WebRequest Catalog search failed: $($_.Exception.Message)"
    }

    Write-Warn2 "No rows parsed with Invoke-WebRequest. Trying Edge headless DOM fallback."

    try {
        $html = Invoke-EdgeDumpDom -Uri $uri
        $rows = Parse-CatalogRows -Html $html

        if ($rows -and $rows.Count -gt 0) {
            return @($rows)
        }
    }
    catch {
        Write-Warn2 "Edge headless fallback failed: $($_.Exception.Message)"
    }

    $debugFile = Join-Path $env:TEMP "$DebugPrefix-catalog-debug.html"
    $html | Out-File -FilePath $debugFile -Encoding UTF8
    throw "No Catalog rows parsed. Debug HTML saved to: $debugFile"
}

function Get-CatalogDownloadLinks {
    param([string]$Guid)

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession

    $detailUri = "https://www.catalog.update.microsoft.com/ScopedViewInline.aspx?updateid=$Guid"
    $dialogUri = "https://www.catalog.update.microsoft.com/DownloadDialog.aspx"

    Invoke-WebRequest `
        -Uri $detailUri `
        -UseBasicParsing `
        -WebSession $session `
        -Headers @{
            "User-Agent" = "Mozilla/5.0"
            "Accept" = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        } | Out-Null

    $payload = '[{"size":0,"languages":"","uidInfo":"' + $Guid + '","updateID":"' + $Guid + '"}]'
    $body = "updateIDs=$([uri]::EscapeDataString($payload))"

    $dialog = Invoke-WebRequest `
        -Uri $dialogUri `
        -Method Post `
        -Body $body `
        -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
        -UseBasicParsing `
        -WebSession $session `
        -Headers @{
            "User-Agent" = "Mozilla/5.0"
            "Accept" = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            "Origin" = "https://www.catalog.update.microsoft.com"
            "Referer" = $detailUri
        }

    $content = $dialog.Content
    $content = [System.Net.WebUtility]::HtmlDecode($content)
    $content = $content -replace '\\u0026', '&'
    $content = $content -replace '\\/', '/'

    $links = @()

    $msuMatches = [regex]::Matches(
        $content,
        '(?i)https?://[^''"\s<>\\]+?\.msu(?:\?[^''"\s<>\\]*)?'
    )

    foreach ($m in $msuMatches) {
        $links += $m.Value
    }

    if (-not $links -or $links.Count -eq 0) {
        $urlMatches = [regex]::Matches(
            $content,
            '(?i)url\s*=\s*[''"](?<url>https?://[^''"]+)[''"]'
        )

        foreach ($m in $urlMatches) {
            $u = $m.Groups["url"].Value

            if ($u -match '\.msu(?:$|\?)') {
                $links += $u
            }
        }
    }

    $links = $links |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^https?://' } |
        Select-Object -Unique

    return @($links)
}

function Get-ExpectedFileNameFromUrl {
    param([string]$Url)

    $fileName = [uri]::UnescapeDataString(($Url.Split("/")[-1]).Split("?")[0])

    if (-not $fileName.EndsWith(".msu", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Download URL does not resolve to an MSU filename: $Url"
    }

    return $fileName
}

function Get-KBFromString {
    param([string]$Text)

    if ($Text -match '(KB\d{7})') {
        return $matches[1].ToUpper()
    }

    if ($Text -match '(kb\d{7})') {
        return $matches[1].ToUpper()
    }

    return ""
}

function Normalize-KB {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ""
    }

    if ($Value -match '(\d{7})') {
        return "KB$($matches[1])"
    }

    return $Value.ToUpper()
}

function Get-RemoteFileSizeMB {
    param([string]$Url)

    try {
        $resp = Invoke-WebRequest `
            -Uri $Url `
            -Method Head `
            -UseBasicParsing `
            -Headers @{ "User-Agent" = "Mozilla/5.0" }

        $cl = $resp.Headers["Content-Length"]

        if ($cl) {
            return [math]::Round(([double]$cl) / 1MB, 2)
        }
    }
    catch {}

    return 0
}

function Find-BestCatalogUpdateByMonth {
    param(
        [object]$Target,
        [string]$Month,
        [string]$PreferredKB
    )

    $arch = $Target.Architecture
    $version = $Target.DisplayVersion
    $buildToken = Get-RequiredBuildToken -Build $Target.Build
    $product = $Target.OSFamily
    $preferredKB2 = Normalize-KB $PreferredKB

    $queries = @(
        "$Month Cumulative Update $product $version $arch",
        "$Month Cumulative Update for $product version $version for $arch-based Systems",
        "$Month $product $version $arch cumulative",
        "$Month Cumulative Update $product $arch"
    )

    if (-not [string]::IsNullOrWhiteSpace($preferredKB2)) {
        $queries = @(
            "$preferredKB2 $product $version $arch",
            "$preferredKB2 $product $arch"
        ) + $queries
    }

    $rows = @()

    foreach ($q in $queries) {
        $rows += Get-CatalogRows -Query $q -DebugPrefix $Month
    }

    $rows = $rows | Sort-Object Guid -Unique

    if (-not $rows -or $rows.Count -eq 0) {
        throw "No Catalog rows were parsed for $Month."
    }

    Write-Step "Catalog GUIDs parsed: $($rows.Count)"
    Write-Step "Resolving MSU links for candidate GUIDs..."

    $candidates = @()

    foreach ($row in $rows) {
        $links = @()

        try {
            $links = Get-CatalogDownloadLinks -Guid $row.Guid
        }
        catch {
            continue
        }

        if (-not $links -or $links.Count -eq 0) {
            continue
        }

        foreach ($url in $links) {
            if ($url -notmatch '\.msu(?:$|\?)') {
                continue
            }

            $fileName = ""

            try {
                $fileName = Get-ExpectedFileNameFromUrl -Url $url
            }
            catch {
                continue
            }

            $fileKB = Get-KBFromString -Text $fileName

            if ([string]::IsNullOrWhiteSpace($fileKB)) {
                $fileKB = Get-KBFromString -Text "$($row.Title) $($row.RowText)"
            }

            $remoteMB = Get-RemoteFileSizeMB -Url $url
            $effectiveMB = 0

            if ($remoteMB -gt 0) {
                $effectiveMB = $remoteMB
            }
            elseif ($row.SizeMB -gt 0) {
                $effectiveMB = $row.SizeMB
            }

            $haystack = "$($row.Title) $($row.RowText) $fileName"
            $excluded = $false

            if ($haystack -match "Preview|Apercu|Aperçu") { $excluded = $true }
            if ($haystack -match "\.NET|Framework") { $excluded = $true }
            if ($haystack -match "Dynamic Update|Safe OS|Setup Dynamic|Servicing Stack|Azure Stack") { $excluded = $true }

            $score = 0

            if (-not [string]::IsNullOrWhiteSpace($fileKB)) { $score += 100 }
            if (-not [string]::IsNullOrWhiteSpace($preferredKB2) -and $fileKB -eq $preferredKB2) { $score += 500 }
            if ($haystack -match [regex]::Escape($Month)) { $score += 100 }
            if ($haystack -match "Cumulative Update") { $score += 100 }
            if ($haystack -match [regex]::Escape($product)) { $score += 60 }
            if ($haystack -match [regex]::Escape($arch) -or $haystack -match "x64-based|arm64-based|x86-based") { $score += 150 }
            if (-not [string]::IsNullOrWhiteSpace($version) -and $haystack -match [regex]::Escape($version)) { $score += 150 }
            if ($haystack -match [regex]::Escape($buildToken)) { $score += 120 }
            if ($effectiveMB -gt 1024) { $score += 300 }

            if ($fileName -match "windows11\.0" -and $product -eq "Windows 11") { $score += 80 }
            if ($fileName -match "windows10\.0" -and $product -eq "Windows 10") { $score += 80 }

            $eligible = (
                -not $excluded -and
                -not [string]::IsNullOrWhiteSpace($fileKB) -and
                ([string]::IsNullOrWhiteSpace($preferredKB2) -or $fileKB -eq $preferredKB2) -and
                $fileName -match [regex]::Escape($arch) -and
                $effectiveMB -gt 1024
            )

            $candidates += [pscustomobject]@{
                Guid = $row.Guid
                Title = $row.Title
                KB = $fileKB
                Size = if ($effectiveMB -gt 0) { "$effectiveMB MB" } else { $row.Size }
                SizeMB = $effectiveMB
                Score = $score
                Eligible = $eligible
                Url = $url
                FileName = $fileName
                RowText = $row.RowText
            }
        }
    }

    if (-not $candidates -or $candidates.Count -eq 0) {
        throw "No Catalog candidate returned MSU download links."
    }

    $selected = $candidates |
        Where-Object { $_.Eligible } |
        Sort-Object Score, SizeMB -Descending |
        Select-Object -First 1

    if (-not $selected) {
        Write-Warn2 "Catalog candidates:"
        $candidates |
            Sort-Object Score, SizeMB -Descending |
            Select-Object -First 30 Score, Eligible, KB, SizeMB, FileName, Guid |
            Format-Table -AutoSize

        throw "No full MSU candidate matched $Month / $product / $version / $buildToken / $arch."
    }

    Write-Ok "Resolved from actual MSU download link:"
    Write-Host "    KB        : $($selected.KB)"
    Write-Host "    UpdateID  : $($selected.Guid)"
    Write-Host "    File      : $($selected.FileName)"
    Write-Host "    SizeMB    : $($selected.SizeMB)"
    Write-Host "    Score     : $($selected.Score)"

    return [pscustomobject]@{
        Guid = $selected.Guid
        Title = $selected.Title
        KB = $selected.KB
        Size = $selected.Size
        SizeMB = $selected.SizeMB
        Url = $selected.Url
        FileName = $selected.FileName
    }
}

function Test-MsuFileMatchesExpected {
    param(
        [string]$Path,
        [string]$ExpectedFileName,
        [string]$ExpectedKB,
        [string]$ExpectedArch,
        [double]$ExpectedSizeMB
    )

    if (-not (Test-Path $Path)) {
        return $false
    }

    $item = Get-Item $Path

    if ($item.Length -le 0) {
        return $false
    }

    if ($item.Name -ne $ExpectedFileName) {
        return $false
    }

    if ($ExpectedKB -and $ExpectedKB -ne "KBUNKNOWN") {
        if ($item.Name -notmatch [regex]::Escape($ExpectedKB.ToLower()) -and
            $item.Name -notmatch [regex]::Escape($ExpectedKB.ToUpper())) {
            return $false
        }
    }

    if ($item.Name -notmatch [regex]::Escape($ExpectedArch)) {
        return $false
    }

    if ($ExpectedSizeMB -gt 1024) {
        $localMB = [math]::Round($item.Length / 1MB, 2)
        $minExpectedMB = $ExpectedSizeMB * 0.90

        if ($localMB -lt $minExpectedMB) {
            return $false
        }
    }

    return $true
}

function Download-File {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$ExpectedFileName,
        [string]$ExpectedKB,
        [string]$ExpectedArch,
        [double]$ExpectedSizeMB
    )

    $destinationName = [System.IO.Path]::GetFileName($Destination)

    if ($destinationName -ne $ExpectedFileName) {
        throw "Destination filename mismatch. Expected $ExpectedFileName but got $destinationName"
    }

    if (Test-Path $Destination) {
        $existing = Get-Item $Destination
        $existingMB = [math]::Round($existing.Length / 1MB, 2)

        $validExisting = Test-MsuFileMatchesExpected `
            -Path $Destination `
            -ExpectedFileName $ExpectedFileName `
            -ExpectedKB $ExpectedKB `
            -ExpectedArch $ExpectedArch `
            -ExpectedSizeMB $ExpectedSizeMB

        if ($validExisting -and -not $ForceDownload) {
            Write-Step "Expected MSU already exists, skipping download:"
            Write-Host "    $Destination"
            Write-Host "    Expected file : $ExpectedFileName"
            Write-Host "    Expected KB   : $ExpectedKB"
            Write-Host "    Expected arch : $ExpectedArch"
            Write-Host "    Local size MB : $existingMB"
            Write-Host "    Expected MB   : $ExpectedSizeMB"
            return
        }

        Write-Warn2 "Existing file is not the expected MSU, incomplete, or ForceDownload is enabled. Removing:"
        Write-Host "    $Destination"
        Write-Host "    Local size MB : $existingMB"
        Write-Host "    Expected MB   : $ExpectedSizeMB"

        Remove-Item -Path $Destination -Force
    }

    Write-Step "Download URL: $Url"
    Write-Step "Destination: $Destination"

    try {
        Start-BitsTransfer `
            -Source $Url `
            -Destination $Destination `
            -DisplayName "Download Windows KB" `
            -Description "Microsoft Update Catalog"
    }
    catch {
        Write-Warn2 "BITS failed: $($_.Exception.Message)"

        $curl = Get-Command curl.exe -ErrorAction SilentlyContinue

        if ($curl) {
            Write-Warn2 "Trying curl.exe fallback."

            & $curl.Source `
                -L `
                -f `
                --retry 5 `
                --retry-delay 5 `
                -C - `
                -o "$Destination" `
                "$Url"

            if ($LASTEXITCODE -ne 0) {
                Write-Warn2 "curl.exe failed with exit code $LASTEXITCODE. Falling back to Invoke-WebRequest."
                Invoke-WebRequest `
                    -Uri $Url `
                    -OutFile $Destination `
                    -UseBasicParsing `
                    -Headers @{ "User-Agent" = "Mozilla/5.0" }
            }
        }
        else {
            Write-Warn2 "curl.exe was not found. Falling back to Invoke-WebRequest."
            Invoke-WebRequest `
                -Uri $Url `
                -OutFile $Destination `
                -UseBasicParsing `
                -Headers @{ "User-Agent" = "Mozilla/5.0" }
        }
    }

    if (-not (Test-Path $Destination)) {
        throw "Download failed, file not found: $Destination"
    }

    $downloaded = Get-Item $Destination
    $downloadedMB = [math]::Round($downloaded.Length / 1MB, 2)

    if ($downloaded.Length -le 0) {
        throw "Downloaded file is empty: $Destination"
    }

    if ($ExpectedSizeMB -gt 1024) {
        $minExpectedMB = $ExpectedSizeMB * 0.90

        if ($downloadedMB -lt $minExpectedMB) {
            throw "Downloaded file is too small. Got $downloadedMB MB, expected around $ExpectedSizeMB MB."
        }
    }

    $validDownloaded = Test-MsuFileMatchesExpected `
        -Path $Destination `
        -ExpectedFileName $ExpectedFileName `
        -ExpectedKB $ExpectedKB `
        -ExpectedArch $ExpectedArch `
        -ExpectedSizeMB $ExpectedSizeMB

    if (-not $validDownloaded) {
        throw "Downloaded file did not pass filename, KB, architecture, and size validation: $Destination"
    }

    Write-Ok "Download complete:"
    Write-Host "    $Destination"
    Write-Host "    Size MB: $downloadedMB"
}

function Expand-MSU {
    param(
        [string]$MsuPath,
        [string]$ExtractRoot
    )

    if (-not (Test-Path $MsuPath)) {
        throw "MSU file not found: $MsuPath"
    }

    $msu = Get-Item $MsuPath

    if ($msu.Length -le 0) {
        throw "MSU file is empty: $MsuPath"
    }

    $base = [System.IO.Path]::GetFileNameWithoutExtension($MsuPath)
    $extractDir = Join-Path $ExtractRoot $base

    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null

    $existingCabs = Get-ChildItem -Path $extractDir -Filter "*.cab" -File -Recurse -ErrorAction SilentlyContinue

    if ($existingCabs -and $existingCabs.Count -gt 0 -and -not $ForceExtract) {
        Write-Step "Extraction already exists, skipping extract:"
        Write-Host "    $extractDir"
        Write-Host "    CAB count: $($existingCabs.Count)"
        return $extractDir
    }

    if ($ForceExtract) {
        Write-Warn2 "ForceExtract enabled. Cleaning extract dir:"
    }
    else {
        Write-Step "Cleaning extract dir:"
    }

    Write-Host "    $extractDir"

    Get-ChildItem -Path $extractDir -Force -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

    Write-Step "Extracting MSU with expand.exe:"
    Write-Host "    MSU     : $MsuPath"
    Write-Host "    Extract : $extractDir"

    $expandOutput = & expand.exe -F:* "$MsuPath" "$extractDir" 2>&1
    $expandExit = $LASTEXITCODE

    if ($expandExit -eq 0) {
        Write-Ok "expand.exe extraction OK."
        return $extractDir
    }

    Write-Warn2 "expand.exe failed with exit code $expandExit."
    Write-Host $expandOutput

    Write-Step "Trying fallback extraction with wusa.exe /extract"

    $wusaArgs = "`"$MsuPath`" /extract:`"$extractDir`" /quiet"

    $p = Start-Process `
        -FilePath "wusa.exe" `
        -ArgumentList $wusaArgs `
        -Wait `
        -PassThru `
        -NoNewWindow

    if ($p.ExitCode -eq 0) {
        Write-Ok "wusa.exe extraction OK."
        return $extractDir
    }

    Write-Warn2 "wusa.exe extraction failed with exit code $($p.ExitCode)."

    $finalCabs = Get-ChildItem -Path $extractDir -Filter "*.cab" -File -Recurse -ErrorAction SilentlyContinue

    if ($finalCabs -and $finalCabs.Count -gt 0) {
        Write-Warn2 "Extraction tools returned an error, but CAB files exist. Continuing."
        Write-Host "    CAB count: $($finalCabs.Count)"
        return $extractDir
    }

    throw "MSU extraction failed. Existing MSU was kept: $MsuPath"
}

function Install-MsuWithDism {
    param(
        [string[]]$MsuPaths,
        [string]$KB
    )

    $items = @()

    foreach ($p in $MsuPaths) {
        if (Test-Path $p) {
            $items += Get-Item $p
        }
    }

    if (-not $items -or $items.Count -eq 0) {
        throw "No MSU files found for installation."
    }

    $targetItem = $null

    if ($KB -and $KB -ne "KBUNKNOWN") {
        $targetItem = $items |
            Where-Object { $_.Name -match [regex]::Escape($KB) } |
            Sort-Object Length -Descending |
            Select-Object -First 1
    }

    if (-not $targetItem) {
        $targetItem = $items | Sort-Object Length -Descending | Select-Object -First 1
    }

    Write-Step "Installing target MSU with DISM:"
    Write-Host "    $($targetItem.FullName)"

    & dism.exe /Online /Add-Package /PackagePath:"$($targetItem.FullName)" /NoRestart

    $exit = $LASTEXITCODE

    if ($exit -eq 0) {
        Write-Ok "DISM install OK."
    }
    elseif ($exit -eq 3010) {
        Write-Ok "DISM install OK. Reboot required."
    }
    elseif ($exit -eq 2359302 -or $exit -eq -2145124329) {
        Write-Host "[=] Already installed or not applicable."
    }
    else {
        throw "DISM failed with exit code: $exit"
    }
}

function Install-CabsFromExtractDirs {
    param([string[]]$ExtractDirs)

    $allCabs = @()

    foreach ($dir in $ExtractDirs) {
        if (Test-Path $dir) {
            $allCabs += Get-ChildItem -Path $dir -Filter "*.cab" -File -Recurse |
                Where-Object {
                    $_.Name -notmatch "WSUSSCAN|express|desktopdeployment|onepackage|aggregatedmetadata"
                }
        }
    }

    if (-not $allCabs -or $allCabs.Count -eq 0) {
        throw "No installable CAB found in extracted folders."
    }

    $ssuCabs = $allCabs |
        Where-Object { $_.Name -match "SSU|ServicingStack" } |
        Sort-Object Length

    $otherCabs = $allCabs |
        Where-Object { $_.Name -notmatch "SSU|ServicingStack" } |
        Sort-Object Length -Descending

    $cabs = @($ssuCabs) + @($otherCabs)

    foreach ($cab in $cabs) {
        Write-Host ""
        Write-Step "Installing CAB:"
        Write-Host "    $($cab.FullName)"
        Write-Step "Size GB: $([math]::Round($cab.Length / 1GB, 2))"

        & dism.exe /Online /Add-Package /PackagePath:"$($cab.FullName)" /NoRestart

        $exit = $LASTEXITCODE

        if ($exit -eq 0) {
            Write-Ok "Install OK: $($cab.Name)"
        }
        elseif ($exit -eq 3010) {
            Write-Ok "Install OK, reboot required: $($cab.Name)"
        }
        elseif ($exit -eq 2359302 -or $exit -eq -2145124329) {
            Write-Host "[=] Already installed or not applicable: $($cab.Name)"
        }
        else {
            throw "DISM failed on $($cab.Name), exit code: $exit"
        }
    }
}

$KB = Normalize-KB $KB

if (-not [string]::IsNullOrWhiteSpace($KB) -and $KB -notmatch '^KB\d{7}$') {
    throw "KB must look like KB1234567 or 1234567."
}

if (-not [string]::IsNullOrWhiteSpace($Url) -and $Url -notmatch '^https?://.+\.msu(?:\?.*)?$') {
    throw "Url must be an HTTP(S) link to an .msu file."
}

function Test-KBAlreadyInstalled {
    param([string]$KB)

    $KB = Normalize-KB $KB

    if ([string]::IsNullOrWhiteSpace($KB)) {
        return $false
    }

    try {
        $hotfix = Get-HotFix -Id $KB -ErrorAction SilentlyContinue

        if ($hotfix) {
            return $true
        }
    }
    catch {}

    try {
        $packages = & dism.exe /Online /Get-Packages /English 2>$null

        if ($LASTEXITCODE -eq 0 -and ($packages -match [regex]::Escape($KB))) {
            return $true
        }
    }
    catch {}

    return $false
}

function New-UpdateFromUrl {
    param(
        [string]$Url,
        [string]$KB
    )

    $fileName = Get-ExpectedFileNameFromUrl -Url $Url
    $fileKB = Get-KBFromString -Text $fileName

    if ([string]::IsNullOrWhiteSpace($fileKB)) {
        $fileKB = Normalize-KB $KB
    }

    $sizeMB = Get-RemoteFileSizeMB -Url $Url

    return [pscustomobject]@{
        Guid = "MANUAL"
        Title = "Manual URL"
        KB = $fileKB
        Size = if ($sizeMB -gt 0) { "$sizeMB MB" } else { "" }
        SizeMB = $sizeMB
        Url = $Url
        FileName = $fileName
        LocalPath = ""
    }
}

function New-UpdateFromFile {
    param(
        [string]$FilePath,
        [string]$KB
    )

    if (-not (Test-Path $FilePath)) {
        throw "MSU file not found: $FilePath"
    }

    $item = Get-Item $FilePath

    if ($item.Extension -ne ".msu") {
        throw "FilePath must point to an MSU file: $FilePath"
    }

    if ($item.Length -le 0) {
        throw "MSU file is empty: $FilePath"
    }

    $fileKB = Get-KBFromString -Text $item.Name

    if ([string]::IsNullOrWhiteSpace($fileKB)) {
        $fileKB = Normalize-KB $KB
    }

    return [pscustomobject]@{
        Guid = "LOCAL"
        Title = "Local MSU"
        KB = $fileKB
        Size = "$([math]::Round($item.Length / 1MB, 2)) MB"
        SizeMB = [math]::Round($item.Length / 1MB, 2)
        Url = ""
        FileName = $item.Name
        LocalPath = $item.FullName
    }
}

Assert-Admin

if ($Url -and $FilePath) {
    throw "Use either -Url or -FilePath, not both."
}

if ($StrictCab -and -not $InstallCab) {
    throw "-StrictCab only applies with -InstallCab."
}

if ($InstallMsu) {
    Write-Warn2 "-InstallMsu is now the default behavior and is kept only for compatibility."
}

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$monthDir = Join-Path $WorkDir $Month
$downloadDir = Join-Path $monthDir "download"
$extractRoot = Join-Path $monthDir "extract"

New-Item -ItemType Directory -Force -Path $downloadDir | Out-Null
New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null

$target = Get-LocalWindowsTarget

Write-Step "Detected host:"
Write-Host "    Caption      : $($target.Caption)"
Write-Host "    Family       : $($target.OSFamily)"
Write-Host "    Version      : $($target.DisplayVersion)"
Write-Host "    Build        : $($target.Build)"
Write-Host "    Architecture : $($target.Architecture)"
Write-Host ""

if ($FilePath) {
    $update = New-UpdateFromFile -FilePath $FilePath -KB $KB
}
elseif ($Url) {
    $update = New-UpdateFromUrl -Url $Url -KB $KB
}
else {
    $update = Find-BestCatalogUpdateByMonth -Target $target -Month $Month -PreferredKB $KB
}

if (-not [string]::IsNullOrWhiteSpace($update.KB)) {
    $KB = Normalize-KB $update.KB
}

Write-Host ""
Write-Ok "Selected update:"
Write-Host "    KB       : $KB"
Write-Host "    UpdateID : $($update.Guid)"
Write-Host "    File     : $($update.FileName)"
Write-Host "    SizeMB   : $($update.SizeMB)"
Write-Host ""

$downloadedMsus = @()

if (-not $NoInstall -and -not $ExtractOnly -and -not [string]::IsNullOrWhiteSpace($KB) -and (Test-KBAlreadyInstalled -KB $KB)) {
    Write-Ok "$KB already appears to be installed. Nothing to do."
    exit 0
}

if ($update.LocalPath) {
    $downloadedMsus += $update.LocalPath
}
else {
    $url = $update.Url

    if ([string]::IsNullOrWhiteSpace($url)) {
        throw "Selected update did not contain a download URL."
    }

    $expectedFileName = $update.FileName
    $fileKB = Get-KBFromString -Text $expectedFileName

    if ([string]::IsNullOrWhiteSpace($fileKB)) {
        $fileKB = $KB
    }

    $expectedSizeMB = $update.SizeMB
    $path = Join-Path $downloadDir $expectedFileName

    Download-File `
        -Url $url `
        -Destination $path `
        -ExpectedFileName $expectedFileName `
        -ExpectedKB $fileKB `
        -ExpectedArch $target.Architecture `
        -ExpectedSizeMB $expectedSizeMB

    if (Test-Path $path) {
        $downloadedMsus += $path
    }
}

if (-not $downloadedMsus -or $downloadedMsus.Count -eq 0) {
    throw "No MSU files available after download/reuse step."
}

$extractDirs = @()
$extractErrors = @()

if ($ExtractOnly -or $InstallCab) {
    foreach ($msu in $downloadedMsus) {
        try {
            $extractDirs += Expand-MSU -MsuPath $msu -ExtractRoot $extractRoot
        }
        catch {
            $extractErrors += $_.Exception.Message
            Write-Warn2 $_.Exception.Message
        }
    }
}

if ($NoInstall) {
    Write-Host ""
    Write-Step "NoInstall enabled. Install skipped."
    Write-Step "Download path: $downloadDir"

    if ($ExtractOnly -or $InstallCab) {
        Write-Step "Extract path: $extractRoot"
    }

    if ($extractErrors.Count -gt 0) {
        Write-Warn2 "Extraction had errors, but downloaded MSU files were kept."
        foreach ($e in $extractErrors) {
            Write-Host "    $e"
        }
        exit 2
    }

    exit 0
}

if ($ExtractOnly) {
    if ($extractErrors.Count -gt 0) {
        throw "ExtractOnly was requested and extraction failed."
    }

    Write-Ok "ExtractOnly complete. Install skipped."
    exit 0
}

if ($InstallCab) {
    if ($extractErrors.Count -gt 0) {
        if ($StrictCab) {
            throw "StrictCab enabled and extraction failed. Cannot install CAB."
        }

        Write-Warn2 "Extraction failed. Falling back to direct MSU installation with DISM."
        Install-MsuWithDism -MsuPaths $downloadedMsus -KB $KB
    }
    else {
        Install-CabsFromExtractDirs -ExtractDirs $extractDirs
    }
}
else {
    Install-MsuWithDism -MsuPaths $downloadedMsus -KB $KB
}

Write-Host ""
Write-Ok "Done."
Write-Warn2 "Reboot is recommended if DISM says it is required."
