<#
.SYNOPSIS
    Generic, config-driven updater for a Chocolatey package repository.

.DESCRIPTION
    This script is generic and config-driven. Package-specific details live in
    .github/choco-package.json, so it can be reused by any Chocolatey package
    repository simply by changing that configuration file.

    Order of operations:
      1. Detect the newest upstream stable release (or the version passed via -Version).
      2. Skip if that version already has a package git tag or is present on Chocolatey.
      3. Download the upstream archive(s), verify checksums/digests, and test the zip contents.
      4. Update the nuspec and chocolateyInstall.ps1 using the regex replacements in the config.
      5. Run "choco pack".
      6. Install the locally packed package with "choco install ... --source .".
      7. Verify the installed command reports the expected version.
      8. In -Publish mode only: run "choco push", then commit/tag/push git.

    Modes:
      Default       = dry run (build and test only; no git or Chocolatey push)
      -SmokeTest    = dry run an already existing version, skipping "already exists" checks
      -Publish      = perform the full flow including git push and choco push
#>
[CmdletBinding()]
param(
    # Path to the per-package JSON configuration file.
    [string]$ConfigPath = '.github/choco-package.json',
    # Repository root. Defaults to the current working directory.
    [string]$RepoRoot = '',
    # Optional upstream version override (for example 1.2.3 or tool-v1.2.3).
    [string]$Version = '',
    # Commit/tag/push git and push the package to Chocolatey.
    [switch]$Publish,
    # Test an existing version in dry-run mode without calling git/choco push.
    [switch]$SmokeTest
)

# Stop on the first error, and keep native command failures (choco/git exit codes)
# explicit so we can check $LASTEXITCODE ourselves instead of relying on exceptions.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}

# Fixed external endpoints used by this script.
$script:PushSource = 'https://push.chocolatey.org/'
$script:ChocolateyBaseUrl = 'https://community.chocolatey.org'
# A simple UA works with both GitHub releases and the Chocolatey website.
$script:UserAgent = 'Mozilla/5.0'

# Smoke testing an existing version must never be able to accidentally publish it.
if ($Publish -and $SmokeTest) {
    throw 'SmokeTest cannot be combined with Publish.'
}

# Resolve the repository root and configuration file to absolute paths so all
# subsequent file/git operations are independent of the current directory.
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = (Get-Location).Path
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
if (-not [System.IO.Path]::IsPathRooted($ConfigPath)) {
    $ConfigPath = Join-Path $RepoRoot $ConfigPath
}
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path

# Fail before changing anything if publish mode has no API key available.
if ($Publish -and [string]::IsNullOrWhiteSpace($env:CHOCO_API_KEY)) {
    throw 'CHOCO_API_KEY is required when Publish is true.'
}

# Read an optional string property from a ConvertFrom-Json object.
# Using this helper avoids strict-mode errors when a config property is absent/null.
function Get-StringProperty {
    param($Object, [string]$Name, [string]$Default = '')
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    return [string]$prop.Value
}

# Replace {{token}} placeholders in config templates (URLs, release notes, replacements).
function Expand-Template {
    param([string]$Template, [System.Collections.IDictionary]$Tokens)
    $result = $Template
    foreach ($key in $Tokens.Keys) {
        $result = $result.Replace('{{' + [string]$key + '}}', [string]$Tokens[$key])
    }
    return $result
}

# Write markdown to the GitHub Actions run summary (and also to the log).
function Write-Summary {
    param([string]$Text)
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $Text -Encoding utf8
    }
    Write-Host $Text
}

# Export simple key=value outputs for later workflow steps, when running in Actions.
function Set-GitHubOutput {
    param([string]$Name, [string]$Value)
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_OUTPUT)) {
        Add-Content -Path $env:GITHUB_OUTPUT -Value "$Name=$Value" -Encoding utf8
    }
}

# Build headers for GitHub REST API calls. GITHUB_TOKEN is optional, but in
# Actions it avoids the low unauthenticated rate limit.
function Get-GitHubHeaders {
    $headers = @{
        'Accept'               = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2026-03-10'
        'User-Agent'           = $script:UserAgent
    }
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)"
    }
    return $headers
}

# GET a GitHub API URL with up to three attempts for transient failures.
function Invoke-GitHubApi {
    param([string]$Uri)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            return Invoke-RestMethod -Uri $Uri -Headers (Get-GitHubHeaders) -Method Get -TimeoutSec 60
        } catch {
            if ($attempt -ge 3) { throw }
            Write-Host "GitHub API request failed (attempt $attempt): $($_.Exception.Message). Retrying..."
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
}

# Download a release asset/manifest to disk, retrying/replacing partial files.
function Invoke-DownloadFile {
    param([string]$Uri, [string]$OutFile)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -Headers @{ 'User-Agent' = $script:UserAgent } -TimeoutSec 300
            # A successful HTTP response is not enough; make sure we got non-empty bytes.
            if ((Test-Path -LiteralPath $OutFile) -and ((Get-Item -LiteralPath $OutFile).Length -gt 0)) {
                return
            }
            throw "Downloaded file is empty: $Uri"
        } catch {
            if ($attempt -ge 3) { throw }
            Write-Host "Download failed (attempt $attempt): $Uri : $($_.Exception.Message). Retrying..."
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

# Fetch a text/HTML response (used for Chocolatey OData XML and package page HTML).
function Invoke-HttpGetString {
    param([string]$Uri)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $response = Invoke-WebRequest -Uri $Uri -Headers @{
                'User-Agent' = $script:UserAgent
                'Accept'     = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
            } -TimeoutSec 60
            $content = $response.Content
            if ($content -is [byte[]]) {
                return [System.Text.Encoding]::UTF8.GetString($content)
            }
            return [string]$content
        } catch {
            if ($attempt -ge 3) { throw }
            Write-Host "HTTP GET failed (attempt $attempt): $Uri : $($_.Exception.Message). Retrying..."
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
}

# Return a lowercase hex checksum for a file. Get-FileHash expects uppercase
# algorithm names like SHA256/SHA512.
function Get-FileHashHex {
    param([string]$Path, [string]$Algorithm)
    $hash = Get-FileHash -LiteralPath $Path -Algorithm $Algorithm.ToUpperInvariant() -ErrorAction Stop
    return $hash.Hash.ToLowerInvariant()
}

# Extract the whole zip to a temporary folder to detect corruption (CRC errors)
# and confirm that the expected executable configured in the asset definition
# is present and non-empty.
function Test-ZipArchive {
    param([string]$ZipPath, [string]$ExpectedEntry, [string]$DestinationPath)
    if (Test-Path -LiteralPath $DestinationPath) {
        Remove-Item -LiteralPath $DestinationPath -Recurse -Force
    }
    New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
    Expand-Archive -LiteralPath $ZipPath -DestinationPath $DestinationPath -Force
    if (-not [string]::IsNullOrWhiteSpace($ExpectedEntry)) {
        $entry = Get-ChildItem -LiteralPath $DestinationPath -Recurse -File -Filter $ExpectedEntry | Select-Object -First 1
        if ($null -eq $entry -or $entry.Length -le 0) {
            throw "Archive '$ZipPath' does not contain a non-empty '$ExpectedEntry'."
        }
    }
}

# Collect all versions visible on Chocolatey from two sources:
#   1. The OData v2 feed (fast, but only contains approved/published packages).
#   2. The public package page's version history (includes "Pending Automated Review"
#      and other non-approved rows).
# Keeping both lets us detect pending submissions that the feed does not expose.
function Get-ChocolateyPresentVersions {
    param([string]$PackageId)
    $odataVersions = @()
    $pageVersions = @()
    $odataError = $null
    $pageError = $null

    try {
        # OData XML: <d:Version>3.4.0</d:Version> entries for existing packages.
        $odataUri = "$script:ChocolateyBaseUrl/api/v2/FindPackagesById()?id='$PackageId'"
        $xmlText = Invoke-HttpGetString -Uri $odataUri
        foreach ($m in [regex]::Matches($xmlText, '<d:Version>([^<]+)</d:Version>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            $odataVersions += $m.Groups[1].Value.Trim()
        }
    } catch {
        $odataError = $_.Exception.Message
        Write-Host "Warning: Chocolatey OData query failed: $odataError"
    }

    try {
        # Package page HTML. Match version links such as /packages/<id>/<version>,
        # which are present for both approved and pending versions.
        $pageUri = "$script:ChocolateyBaseUrl/packages/$PackageId"
        $html = Invoke-HttpGetString -Uri $pageUri
        $rowOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Singleline
        foreach ($m in [regex]::Matches($html, '<td\s+class="version"[^>]*>.*?<span>\s*([^<]+?)\s*</span>', $rowOptions)) {
            $pageVersions += $m.Groups[1].Value.Trim()
        }
        $linkPattern = 'href="/packages/' + [regex]::Escape($PackageId) + '/([0-9][^"/?#]*)"'
        foreach ($m in [regex]::Matches($html, $linkPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            $pageVersions += $m.Groups[1].Value.Trim()
        }
    } catch {
        $pageError = $_.Exception.Message
        Write-Host "Warning: Chocolatey package page query failed: $pageError"
    }

    return [pscustomobject]@{
        OData      = @($odataVersions | Select-Object -Unique)
        Page       = @($pageVersions | Select-Object -Unique)
        ODataError = $odataError
        PageError  = $pageError
    }
}

# Return true if the version exists on Chocolatey in any visible state.
# Fail closed when the package page could not be checked, because the OData
# feed alone cannot rule out a pending submission.
function Test-ChocolateyVersionPresent {
    param([string]$PackageId, [string]$VersionToCheck)
    $info = Get-ChocolateyPresentVersions -PackageId $PackageId
    if (($info.OData -contains $VersionToCheck) -or ($info.Page -contains $VersionToCheck)) {
        return $true
    }
    if ($info.PageError -and $info.ODataError) {
        throw "Could not check Chocolatey for $PackageId ${VersionToCheck}: OData error: $($info.ODataError); page error: $($info.PageError)"
    }
    if ($info.PageError) {
        # The OData feed does not include pending/unapproved versions, so without the
        # package page we cannot safely conclude that this version is new.
        throw "Chocolatey package page check failed ($($info.PageError)); refusing to treat $PackageId $VersionToCheck as new."
    }
    if ($info.Page.Count -eq 0) {
        # The page fetched successfully but no versions could be parsed. That likely
        # means Chocolatey changed its HTML layout; fail closed instead of assuming
        # the package has no versions and attempting a duplicate push.
        throw "No versions were parsed from the Chocolatey package page for $PackageId; refusing to treat $VersionToCheck as new."
    }
    return $false
}

# Pick the newest stable upstream release matching the configured tag/version pattern.
# If -Version was supplied, look up exactly that release instead.
function Get-UpstreamRelease {
    param(
        [string]$UpstreamRepo,
        [string]$TagPrefix,
        [string]$VersionPattern,
        [bool]$IncludePrerelease,
        [string]$RequestedVersion
    )

    if (-not [string]::IsNullOrWhiteSpace($RequestedVersion)) {
        # Manual/explicit version path: strip the upstream tag prefix if present,
        # validate the version pattern, then query the exact GitHub release.
        $v = $RequestedVersion.Trim()
        if ($v.StartsWith($TagPrefix, [System.StringComparison]::Ordinal)) {
            $v = $v.Substring($TagPrefix.Length)
        }
        if ($v -notmatch $VersionPattern) {
            throw "Requested version '$RequestedVersion' does not match '$VersionPattern' after removing prefix '$TagPrefix'."
        }
        $tag = $TagPrefix + $v
        try {
            $release = Invoke-GitHubApi -Uri "https://api.github.com/repos/$UpstreamRepo/releases/tags/$tag"
        } catch {
            throw "Upstream release '$tag' was not found in ${UpstreamRepo}: $($_.Exception.Message)"
        }
        if ($release.draft) { throw "Upstream release '$tag' is a draft." }
        if ($release.prerelease -and -not $IncludePrerelease) { throw "Upstream release '$tag' is a prerelease." }
        return [pscustomobject]@{ Version = $v; UpstreamTag = $tag; Release = $release }
    }

    # Automatic path: use published GitHub releases (not the tags API, whose
    # ordering is lexicographic and includes old/date-based tags).
    #
    # Do not wrap this call in @(...): PowerShell keeps the array returned by the
    # function as a single nested item when wrapped, which would break iteration.
    $releases = Invoke-GitHubApi -Uri "https://api.github.com/repos/$UpstreamRepo/releases?per_page=100"
    $candidates = @()
    foreach ($release in $releases) {
        if ($release.draft) { continue }
        if ($release.prerelease -and -not $IncludePrerelease) { continue }
        $tag = [string]$release.tag_name
        if (-not $tag.StartsWith($TagPrefix, [System.StringComparison]::Ordinal)) { continue }
        # Extract the package version by removing the upstream prefix
        # (for example v1.2.3 -> 1.2.3) and keep only versions matching the
        # configured versionPattern.
        $v = $tag.Substring($TagPrefix.Length)
        if ($v -notmatch $VersionPattern) { continue }
        $sortDate = [datetimeoffset]::MinValue
        if ($release.published_at) {
            $sortDate = [datetimeoffset]$release.published_at
        } elseif ($release.created_at) {
            $sortDate = [datetimeoffset]$release.created_at
        }
        $candidates += [pscustomobject]@{
            Version     = $v
            UpstreamTag = $tag
            Release     = $release
            SortDate    = $sortDate
        }
    }

    if ($candidates.Count -eq 0) { return $null }
    # Select by publication timestamp rather than tag string order.
    $selected = $candidates | Sort-Object -Property SortDate -Descending | Select-Object -First 1
    return [pscustomobject]@{
        Version     = $selected.Version
        UpstreamTag = $selected.UpstreamTag
        Release     = $selected.Release
    }
}

# Build the list of upstream assets from the config, expanding {{version}} etc.
# The download URL convention for both projects is:
#   https://github.com/<repo>/releases/download/<tag>/<asset-name>
function Get-AssetDefinitions {
    param($Config, [string]$UpstreamRepo, [string]$UpstreamTag, [System.Collections.IDictionary]$Tokens)
    $defs = [ordered]@{}
    foreach ($prop in $Config.assets.PSObject.Properties) {
        $assetCfg = $prop.Value
        $name = Expand-Template (Get-StringProperty $assetCfg 'name') $Tokens
        if ([string]::IsNullOrWhiteSpace($name)) {
            throw "Asset '$($prop.Name)' has no name template."
        }
        $defs[$prop.Name] = [pscustomobject]@{
            Key           = [string]$prop.Name
            Name          = $name
            Url           = "https://github.com/$UpstreamRepo/releases/download/$UpstreamTag/$name"
            Algorithm     = Get-StringProperty $assetCfg 'algorithm' 'sha256'
            ChecksumFrom  = Get-StringProperty $assetCfg 'checksumFrom' 'computed'
            ExpectedEntry = Get-StringProperty $assetCfg 'expectedEntry'
            FilePath      = ''
            Checksum      = ''
            ReleaseAsset  = $null
        }
    }
    return $defs
}

# Confirm every configured asset exists on the GitHub release and has finished
# uploading before we start downloading. Attach release metadata to each asset.
function Assert-ReleaseAssetsReady {
    param($Release, [System.Collections.IDictionary]$AssetDefs)
    foreach ($asset in $AssetDefs.Values) {
        $releaseAsset = @($Release.assets) | Where-Object { $_.name -eq $asset.Name } | Select-Object -First 1
        if ($null -eq $releaseAsset) {
            throw "Upstream release '$($Release.tag_name)' does not contain required asset '$($asset.Name)'."
        }
        $state = Get-StringProperty $releaseAsset 'state' 'uploaded'
        if ($state -ne 'uploaded') {
            throw "Upstream asset '$($asset.Name)' is not uploaded yet (state: $state)."
        }
        if ($releaseAsset.size -le 0) {
            throw "Upstream asset '$($asset.Name)' is empty."
        }
        $asset.ReleaseAsset = $releaseAsset
    }
}

# Download every configured asset and validate it thoroughly:
#   - file size matches GitHub release metadata (when present)
#   - SHA-256 matches GitHub's asset digest (when GitHub provides it)
#   - checksum matches either the published checksum manifest or the locally
#     computed hash, depending on asset.checksumFrom
#   - zip extracts cleanly and contains the expected executable
function Resolve-Assets {
    param(
        $Config,
        [string]$UpstreamRepo,
        [string]$UpstreamTag,
        [System.Collections.IDictionary]$BaseTokens,
        [System.Collections.IDictionary]$AssetDefs,
        [string]$WorkDir
    )

    # Optional checksum manifest published by the upstream project.
    # Used when assets reference checksumFrom = "manifest".
    $manifestMap = @{}
    $manifestCfg = $Config.PSObject.Properties['checksumManifest'].Value
    if ($null -ne $manifestCfg) {
        $manifestName = Expand-Template (Get-StringProperty $manifestCfg 'name') $BaseTokens
        $manifestUrl = "https://github.com/$UpstreamRepo/releases/download/$UpstreamTag/$manifestName"
        $manifestPath = Join-Path $WorkDir $manifestName
        Invoke-DownloadFile -Uri $manifestUrl -OutFile $manifestPath
        $manifestText = Get-Content -LiteralPath $manifestPath -Raw
        # Parse sha256sum-style lines: "<hex>  <filename>".
        foreach ($line in ($manifestText -split "\r?\n")) {
            if ($line -match '^\s*([0-9a-fA-F]+)\s+\*?(.+?)\s*$') {
                $hash = $Matches[1].ToLowerInvariant()
                $fileName = $Matches[2].Trim()
                if ($fileName.StartsWith('./')) { $fileName = $fileName.Substring(2) }
                $manifestMap[$fileName] = $hash
                $baseName = [System.IO.Path]::GetFileName($fileName)
                if (-not $manifestMap.ContainsKey($baseName)) {
                    $manifestMap[$baseName] = $hash
                }
            }
        }
        Write-Host "Loaded checksum manifest $manifestName ($($manifestMap.Count) entries)"
    }

    foreach ($asset in $AssetDefs.Values) {
        $asset.FilePath = Join-Path $WorkDir $asset.Name
        Invoke-DownloadFile -Uri $asset.Url -OutFile $asset.FilePath

        # 1. Compare download size with the size reported by the GitHub API.
        $actualSize = (Get-Item -LiteralPath $asset.FilePath).Length
        if ($null -ne $asset.ReleaseAsset -and $asset.ReleaseAsset.size -gt 0 -and $actualSize -ne [int64]$asset.ReleaseAsset.size) {
            throw "Downloaded size for '$($asset.Name)' ($actualSize) does not match GitHub release metadata ($($asset.ReleaseAsset.size))."
        }

        # 2. If GitHub exposes an asset digest (sha256:...), verify against it.
        $apiDigest = Get-StringProperty $asset.ReleaseAsset 'digest'
        if ($apiDigest -match '^sha256:([0-9a-fA-F]{64})$') {
            $expectedDigest = $Matches[1].ToLowerInvariant()
            $actualDigest = Get-FileHashHex -Path $asset.FilePath -Algorithm 'sha256'
            if ($actualDigest -ne $expectedDigest) {
                throw "SHA-256 mismatch for '$($asset.Name)' against the GitHub release asset digest."
            }
        }

        # 3. Produce the checksum that will be written into chocolateyInstall.ps1.
        #    - "manifest": use upstream's published checksum and prove it matches the download.
        #    - "computed": calculate it directly from the verified download.
        $computed = Get-FileHashHex -Path $asset.FilePath -Algorithm $asset.Algorithm
        if ($asset.ChecksumFrom -eq 'manifest') {
            if (-not $manifestMap.ContainsKey($asset.Name)) {
                throw "Checksum manifest does not contain an entry for '$($asset.Name)'."
            }
            $expectedChecksum = [string]$manifestMap[$asset.Name]
            if ($computed -ne $expectedChecksum) {
                throw "Checksum mismatch for '$($asset.Name)': manifest has $expectedChecksum, downloaded file is $computed."
            }
            $asset.Checksum = $expectedChecksum
        } elseif ($asset.ChecksumFrom -eq 'computed') {
            $asset.Checksum = $computed
        } else {
            throw "Unknown checksumFrom '$($asset.ChecksumFrom)' for asset '$($asset.Key)'."
        }

        # 4. Extract the archive and confirm the expected executable exists.
        Test-ZipArchive -ZipPath $asset.FilePath -ExpectedEntry $asset.ExpectedEntry -DestinationPath (Join-Path $WorkDir ("extract-" + $asset.Key))
        Write-Host "Asset OK: $($asset.Name) ($($asset.Algorithm) $($asset.ChecksumFrom) = $($asset.Checksum))"
    }
}

# Apply the regex replacements from the config to nuspec/chocolateyInstall.ps1.
# The config supplies a pattern, a replacement template, and an expected match count.
# Requiring the exact count fails loudly if the package file format changed.
function Update-PackageFiles {
    param($Config, [string]$RepoRoot, [System.Collections.IDictionary]$Tokens)
    $files = [ordered]@{}
    # Load each referenced file once, keeping its original line endings/content.
    foreach ($rep in $Config.replacements) {
        $rel = Get-StringProperty $rep 'file'
        if (-not $files.Contains($rel)) {
            $full = Join-Path $RepoRoot $rel
            if (-not (Test-Path -LiteralPath $full)) {
                throw "Package file not found: $rel"
            }
            $files[$rel] = [pscustomobject]@{
                Path    = $full
                Content = (Get-Content -LiteralPath $full -Raw -Encoding utf8)
                Changed = $false
            }
        }
    }

    foreach ($rep in $Config.replacements) {
        $rel = Get-StringProperty $rep 'file'
        $entry = $files[$rel]
        $pattern = Get-StringProperty $rep 'pattern'
        $replacementTemplate = Get-StringProperty $rep 'replacement'
        $expectedCount = 1
        $countProp = $rep.PSObject.Properties['count']
        if ($null -ne $countProp -and $null -ne $countProp.Value) {
            $expectedCount = [int]$countProp.Value
        }
        # Expand {{asset.*}}, {{version}}, etc. in the replacement, then let
        # .NET regex interpret $1/$2 backreferences from the pattern.
        $replacement = Expand-Template $replacementTemplate $Tokens
        $found = [regex]::Matches($entry.Content, $pattern)
        if ($found.Count -ne $expectedCount) {
            throw "Replacement pattern for '$rel' matched $($found.Count) time(s), expected $expectedCount. Pattern: $pattern"
        }
        $newContent = [regex]::Replace($entry.Content, $pattern, $replacement)
        if ($newContent -ne $entry.Content) {
            $entry.Content = $newContent
            $entry.Changed = $true
        }
    }

    # Write modified files as UTF-8 without BOM, preserving the exact text.
    foreach ($rel in $files.Keys) {
        $entry = $files[$rel]
        if ($entry.Changed) {
            [System.IO.File]::WriteAllText($entry.Path, $entry.Content, [System.Text.UTF8Encoding]::new($false))
            Write-Host "Updated $rel"
        } else {
            Write-Host "No changes needed in $rel"
        }
    }
}

# Run a git command in the package repository and throw on a non-zero exit code.
function Invoke-Git {
    param([string]$RepoRoot, [string[]]$GitArgs)
    $raw = & git -C $RepoRoot @GitArgs 2>&1
    $exitCode = $LASTEXITCODE
    $text = ($raw | Out-String).Trim()
    if ($exitCode -ne 0) {
        throw "git $($GitArgs -join ' ') failed (exit $exitCode): $text"
    }
    return $text
}

# Publish mode git step: commit changed package files and push the commit + tag
# atomically. This runs only after local verification and a successful
# "choco push", so a failed Chocolatey push leaves git untouched for retry.
function Invoke-PublishGit {
    param($Config, [string]$RepoRoot, [string]$GitTag)
    # CI runners have no git identity; configure a bot identity if none is set.
    $currentName = & git -C $RepoRoot config --get user.name 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($currentName -join ''))) {
        $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('config', 'user.name', 'github-actions[bot]')
    }
    $currentEmail = & git -C $RepoRoot config --get user.email 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($currentEmail -join ''))) {
        $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('config', 'user.email', '41898282+github-actions[bot]@users.noreply.github.com')
    }

    # Stage only the package files listed in the config.
    $changedFiles = @($Config.replacements | ForEach-Object { Get-StringProperty $_ 'file' } | Select-Object -Unique)
    foreach ($file in $changedFiles) {
        $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('add', '--', $file)
    }
    $status = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain')
    if ([string]::IsNullOrWhiteSpace($status)) {
        throw "No package file changes to commit for $GitTag."
    }
    $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('commit', '-m', $GitTag)

    # Create a lightweight tag named after the version (for example v1.2.3).
    $existingTag = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('tag', '--list', $GitTag)
    if ([string]::IsNullOrWhiteSpace($existingTag)) {
        $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('tag', $GitTag)
    }

    # Push branch and tag in one atomic operation so we never leave a half-pushed state.
    $branch = $env:GITHUB_REF_NAME
    if ([string]::IsNullOrWhiteSpace($branch)) {
        $branch = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    }
    $null = Invoke-Git -RepoRoot $RepoRoot -GitArgs @('push', '--atomic', 'origin', "HEAD:refs/heads/$branch", "refs/tags/$GitTag")
    Write-Host "Pushed commit and tag $GitTag to origin/$branch"
}

# Run the installed executable and check that its output contains the expected
# package version. Falls back through the configured command list.
function Invoke-VerifyInstall {
    param([string]$PackageId, [string]$VersionToCheck, $VerifyConfig, [System.Collections.IDictionary]$Tokens)

    # Add Chocolatey's shim directory to this session's PATH. A new package
    # creates its command shim there, pointing at the real installed binary.
    $chocoBin = 'C:\ProgramData\chocolatey\bin'
    if (-not [string]::IsNullOrWhiteSpace($env:ChocolateyInstall)) {
        $chocoBin = Join-Path $env:ChocolateyInstall 'bin'
    }
    if ((Test-Path -LiteralPath $chocoBin) -and ($env:Path -notlike "*$chocoBin*")) {
        $env:Path = "$chocoBin;$env:Path"
    }
    foreach ($scope in @('Machine', 'User')) {
        try {
            $scopePath = [Environment]::GetEnvironmentVariable('Path', $scope)
            if (-not [string]::IsNullOrWhiteSpace($scopePath) -and ($env:Path -notlike "*$scopePath*")) {
                $env:Path = "$env:Path;$scopePath"
            }
        } catch {
            # Ignore PATH scopes that are unavailable.
        }
    }

    $commands = @($VerifyConfig.commands)
    # Match the version as a standalone number so 1.2.3 does not match 11.2.3.
    $versionRegex = '(?<![\d.])' + [regex]::Escape($VersionToCheck) + '(?![\d.])'
    $attemptErrors = @()
    foreach ($cmdCfg in $commands) {
        $exe = Expand-Template (Get-StringProperty $cmdCfg 'command') $Tokens
        $cmdArgs = @()
        $argsProp = $cmdCfg.PSObject.Properties['args']
        if ($null -ne $argsProp -and $null -ne $argsProp.Value) {
            foreach ($a in @($argsProp.Value)) {
                $cmdArgs += (Expand-Template ([string]$a) $Tokens)
            }
        }
        if ($null -eq (Get-Command $exe -ErrorAction SilentlyContinue)) {
            $attemptErrors += "command not found: $exe"
            continue
        }
        # Do not expose CI secrets to the downloaded upstream executable while it
        # runs for verification. Remove them from the child process environment,
        # then restore them for the remaining publish steps.
        $secretNames = @('CHOCO_API_KEY', 'GITHUB_TOKEN')
        $savedSecrets = @{}
        foreach ($secretName in $secretNames) {
            $secretValue = [Environment]::GetEnvironmentVariable($secretName, 'Process')
            if ($null -ne $secretValue) {
                $savedSecrets[$secretName] = $secretValue
                [Environment]::SetEnvironmentVariable($secretName, $null, 'Process')
            }
        }
        try {
            $raw = & $exe @cmdArgs 2>&1
            $exitCode = $LASTEXITCODE
            $output = ($raw | Out-String).Trim()
        } catch {
            $attemptErrors += "$exe $($cmdArgs -join ' ') threw: $($_.Exception.Message)"
            continue
        } finally {
            foreach ($secretName in $savedSecrets.Keys) {
                [Environment]::SetEnvironmentVariable($secretName, $savedSecrets[$secretName], 'Process')
            }
        }
        $display = "$exe $($cmdArgs -join ' ')".Trim()
        Write-Host "Verify: $display -> exit $exitCode; output: $output"
        if ($exitCode -eq 0 -and $output -match $versionRegex) {
            return [pscustomobject]@{
                Command = $display
                Output  = $output
            }
        }
        $attemptErrors += "$display -> exit $exitCode; output: $output"
    }

    throw "Installed package version verification failed. Tried: $($attemptErrors -join ' | ')"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# STEP 0: Load per-package configuration (.github/choco-package.json).
# This supplies the upstream repo/tag format, assets, file replacements, and
# verification commands so the same script works for any configured package.
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
$packageId = Get-StringProperty $config 'packageId'
$nuspecRel = Get-StringProperty $config 'nuspec'
$upstreamRepo = Get-StringProperty $config.upstream 'repo'
$upstreamTagPrefix = Get-StringProperty $config.upstream 'tagPrefix'
$versionPattern = Get-StringProperty $config.upstream 'versionPattern'
$includePrerelease = $false
$includePreProp = $config.upstream.PSObject.Properties['includePrerelease']
if ($null -ne $includePreProp -and $null -ne $includePreProp.Value) {
    $includePrerelease = [bool]$includePreProp.Value
}
$gitTagPrefix = Get-StringProperty $config 'gitTagPrefix' 'v'

# Normalize an explicitly supplied version. Accept either the upstream tag form
# or the package git tag form (for example v1.2.3 or 1.2.3).
$requestedVersion = $Version.Trim()
if (-not [string]::IsNullOrWhiteSpace($requestedVersion) -and
    -not $requestedVersion.StartsWith($upstreamTagPrefix, [System.StringComparison]::Ordinal) -and
    -not [string]::IsNullOrWhiteSpace($gitTagPrefix) -and
    $requestedVersion.StartsWith($gitTagPrefix, [System.StringComparison]::Ordinal)) {
    $withoutGitPrefix = $requestedVersion.Substring($gitTagPrefix.Length)
    if ($withoutGitPrefix -match $versionPattern) {
        $requestedVersion = $withoutGitPrefix
    }
}

# STEP 1: Find the target upstream release (latest stable, or explicit -Version).
$selected = Get-UpstreamRelease -UpstreamRepo $upstreamRepo -TagPrefix $upstreamTagPrefix -VersionPattern $versionPattern -IncludePrerelease $includePrerelease -RequestedVersion $requestedVersion
if ($null -eq $selected) {
    Write-Summary "## $packageId`: no matching stable upstream release found`n`nNo action taken."
    Set-GitHubOutput -Name 'has_update' -Value 'false'
    exit 0
}

# Derived names for this package version:
#   upstream tag v1.2.3 -> version 1.2.3, git tag v1.2.3, dashVersion 1-2-3
#   upstream tag tool-v1.2.3 -> version 1.2.3, git tag v1.2.3
$version = $selected.Version
$upstreamTag = $selected.UpstreamTag
$release = $selected.Release
$gitTag = $gitTagPrefix + $version
$dashVersion = $version -replace '\.', '-'

# Tokens expanded inside config templates such as releaseNotes and file replacements.
$baseTokens = @{
    'version'      = $version
    'upstreamTag'  = $upstreamTag
    'gitTag'       = $gitTag
    'dashVersion'  = $dashVersion
}
$releaseNotes = Expand-Template (Get-StringProperty $config 'releaseNotes') $baseTokens
$baseTokens['releaseNotes'] = $releaseNotes

# STEP 2: Skip entirely if this version already has a package git tag or is
# already visible on Chocolatey. -SmokeTest deliberately bypasses these checks
# so an existing version can be exercised without publishing.
if (-not $SmokeTest) {
    # fetch-depth: 0 in the workflow ensures all remote tags are present locally.
    $tagRaw = & git -C $RepoRoot tag --list 2>&1
    $tagExit = $LASTEXITCODE
    if ($tagExit -ne 0) {
        throw "git tag --list failed: $(($tagRaw | Out-String).Trim())"
    }
    $existingLocalTags = @($tagRaw | ForEach-Object { ([string]$_).Trim() })
    if ($existingLocalTags -contains $gitTag) {
        $msg = "## $packageId $version`: no action taken`n`nReason: git tag ``$gitTag`` already exists in the package repository."
        Write-Summary $msg
        Set-GitHubOutput -Name 'has_update' -Value 'false'
        Set-GitHubOutput -Name 'version' -Value $version
        exit 0
    }

    if (Test-ChocolateyVersionPresent -PackageId $packageId -VersionToCheck $version) {
        $msg = "## $packageId $version`: no action taken`n`nReason: version ``$version`` is already present on Chocolatey (approved, pending review, or another visible status)."
        Write-Summary $msg
        Set-GitHubOutput -Name 'has_update' -Value 'false'
        Set-GitHubOutput -Name 'version' -Value $version
        exit 0
    }
}

# STEP 3: Expand asset definitions and ensure the GitHub release has finished
# uploading all required archives.
$assetDefs = Get-AssetDefinitions -Config $config -UpstreamRepo $upstreamRepo -UpstreamTag $upstreamTag -Tokens $baseTokens
Assert-ReleaseAssetsReady -Release $release -AssetDefs $assetDefs

# Temporary directory for downloaded archives, manifests, and extracted test files.
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ('choco-update-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$published = $false
$chocoPushed = $false
$verifyResult = $null
$packOutput = ''
$installOutput = ''
$nupkgPath = ''
$diffText = ''
$errorMessage = $null

try {
    # STEP 4: Download archives, verify size/digest/checksum, and test zip extraction.
    Resolve-Assets -Config $config -UpstreamRepo $upstreamRepo -UpstreamTag $upstreamTag -BaseTokens $baseTokens -AssetDefs $assetDefs -WorkDir $workDir

    # Build the complete token set used by the package file replacements.
    $tokens = @{}
    foreach ($key in $baseTokens.Keys) { $tokens[$key] = $baseTokens[$key] }
    foreach ($asset in $assetDefs.Values) {
        $tokens["assets.$($asset.Key).url"] = $asset.Url
        $tokens["assets.$($asset.Key).checksum"] = $asset.Checksum
        $tokens["assets.$($asset.Key).name"] = $asset.Name
    }

    # STEP 5: Update nuspec version/releaseNotes and installer URLs/checksums.
    Update-PackageFiles -Config $config -RepoRoot $RepoRoot -Tokens $tokens

    # Capture the diff now, before any publish commit hides the working-tree changes.
    $changedFiles = @($config.replacements | ForEach-Object { Get-StringProperty $_ 'file' } | Select-Object -Unique)
    $diffRaw = & git -C $RepoRoot diff -- $changedFiles 2>&1
    $diffExit = $LASTEXITCODE
    if ($diffExit -eq 0) {
        $diffText = ($diffRaw | Out-String).Trim()
    } else {
        $diffText = ''
    }

    # Run chocolatey commands from the repository root so "-source ." is the repo.
    # The build/test steps are the same in dry-run, smoke-test, and publish modes.
    Push-Location -LiteralPath $RepoRoot
    try {
        # Remove old local packages so we never install or accidentally push a stale .nupkg.
        Get-ChildItem -LiteralPath $RepoRoot -Filter '*.nupkg' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

        # STEP 6: "choco pack" builds <id>.<version>.nupkg from the updated nuspec/tools.
        $packRaw = & choco pack 2>&1
        $packExit = $LASTEXITCODE
        $packOutput = ($packRaw | Out-String).Trim()
        Write-Host $packOutput
        if ($packExit -ne 0) {
            throw "choco pack failed (exit $packExit): $packOutput"
        }

        $expectedNupkg = Join-Path $RepoRoot "$packageId.$version.nupkg"
        if (Test-Path -LiteralPath $expectedNupkg) {
            $nupkgPath = $expectedNupkg
        } else {
            $fallbackNupkg = Get-ChildItem -LiteralPath $RepoRoot -Filter '*.nupkg' -File | Select-Object -First 1
            if ($null -eq $fallbackNupkg) {
                throw "choco pack did not produce a .nupkg file for $packageId $version."
            }
            $nupkgPath = $fallbackNupkg.FullName
        }

        # Start from a clean local state on the runner. Failure here is harmless
        # when the package was not previously installed.
        $null = & choco uninstall $packageId -y --no-progress 2>&1
        $uninstallExit = $LASTEXITCODE
        if ($uninstallExit -ne 0) {
            Write-Host "choco uninstall before test returned exit $uninstallExit (continuing with fresh install test)."
        }

        # STEP 7: Install the just-built package from the local directory.
        # Chocolatey verifies the checksum from chocolateyInstall.ps1 during this step.
        $installRaw = & choco install $packageId --version $version --source . --debug --verbose -y 2>&1
        $installExit = $LASTEXITCODE
        $installOutput = ($installRaw | Out-String).Trim()
        Write-Host $installOutput
        if ($installExit -ne 0) {
            throw "choco install failed (exit $installExit): $installOutput"
        }
        if ($installOutput -match '(?im)checksum.*(mismatch|not match|does not match)') {
            throw "choco install reported a checksum problem: $installOutput"
        }
    } finally {
        Pop-Location
    }

    # STEP 8: Run the configured verification command(s) and confirm the
    # installed executable reports the expected version.
    $verifyResult = Invoke-VerifyInstall -PackageId $packageId -VersionToCheck $version -VerifyConfig $config.verify -Tokens $tokens

    # STEP 9: Publish mode only. Push to Chocolatey first; only after that succeeds
    # do we commit/tag/push git. If choco push fails, git remains untouched and the
    # next scheduled/manual run will retry the same version. Dry-run and smoke-test
    # runs stop here.
    if ($Publish) {
        $pushRaw = & choco push $nupkgPath --source $script:PushSource --api-key $env:CHOCO_API_KEY 2>&1
        $pushExit = $LASTEXITCODE
        $pushOutput = ($pushRaw | Out-String).Trim()
        Write-Host $pushOutput
        if ($pushExit -ne 0) {
            throw "choco push failed (exit $pushExit): $pushOutput"
        }
        $chocoPushed = $true
        Invoke-PublishGit -Config $config -RepoRoot $RepoRoot -GitTag $gitTag
        $published = $true
    }
} catch {
    # Remember the failure for the run summary, then rethrow so the step fails.
    $errorMessage = $_.Exception.Message
    throw
} finally {
    # Always remove the temporary download/extract directory.
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Write a human-readable GitHub Actions summary of what happened.
    if ($null -ne $verifyResult) {
        $lines = @()
        if ($null -ne $errorMessage) {
            $lines += "## $packageId $version`: FAILED"
            $lines += ''
            $lines += '```'
            $lines += $errorMessage
            $lines += '```'
            if ($Publish -and $chocoPushed) {
                $lines += ''
                $lines += 'Note: the Chocolatey push succeeded, but the subsequent git commit/tag/push failed. The package version is now present on Chocolatey, so future runs will skip it; update git manually if needed.'
            } elseif ($Publish -and -not $chocoPushed) {
                $lines += ''
                $lines += 'No git commit/tag was pushed because the failure happened before git publishing; the next run will retry.'
            }
        } else {
            if ($SmokeTest) {
                $lines += "## $packageId $version`: smoke test passed (dry run, existing version ignored)"
            } elseif ($Publish -and $published) {
                $lines += "## $packageId $version`: published"
            } elseif ($Publish) {
                $lines += "## $packageId $version`: prepared but publish failed"
            } else {
                $lines += "## $packageId $version`: dry run passed"
            }
            $lines += ''
            $lines += "| Field | Value |"
            $lines += "|---|---|"
            $lines += "| Package | ``$packageId`` |"
            $lines += "| Version | ``$version`` |"
            $lines += "| Upstream tag | ``$upstreamTag`` |"
            $lines += "| Upstream release | $($release.html_url) |"
            $lines += "| Release notes URL | $releaseNotes |"
            $lines += "| Package git tag | ``$gitTag`` |"
            $lines += "| Mode | $(if ($SmokeTest) { 'smoke test' } elseif ($Publish) { 'publish' } else { 'dry run' }) |"
            $lines += ''
            $lines += '### Assets and checksums'
            foreach ($asset in $assetDefs.Values) {
                $lines += "- ``$($asset.Name)``: $($asset.Algorithm) ``$($asset.Checksum)`` ($($asset.ChecksumFrom)), archive validated"
            }
            $lines += ''
            $lines += '### Validation'
            $lines += '- `choco pack`: OK'
            $lines += "- ``choco install $packageId --version $version --source . --debug --verbose -y``: OK"
            $lines += "- Version check ``$($verifyResult.Command)`` returned: ``$($verifyResult.Output)``"
            $lines += ''
            $lines += '### Package file diff'
            if ([string]::IsNullOrWhiteSpace($diffText)) {
                $lines += 'No file changes (the smoke-tested version already matched the current package files).'
            } else {
                $lines += '```diff'
                $lines += $diffText
                $lines += '```'
            }
            if ($SmokeTest) {
                $lines += ''
                $lines += 'Smoke test mode: existing-version checks were skipped and no git or Chocolatey changes were pushed.'
            } elseif ($Publish -and $published) {
                $lines += ''
                $lines += "- Package pushed to $script:PushSource."
                $lines += "- Git commit and tag ``$gitTag`` pushed."
            } elseif ($Publish) {
                $lines += ''
                $lines += 'Publishing did not complete; check the log above.'
            } else {
                $lines += ''
                $lines += "Dry run: nothing was committed, tagged, or pushed. The built package is available as a workflow artifact."
                $lines += 'To publish this version: run the workflow manually with `publish=true`, or set the repository variable `AUTO_PUBLISH=true` and let the next scheduled run publish it.'
            }
            Set-GitHubOutput -Name 'has_update' -Value 'true'
            Set-GitHubOutput -Name 'version' -Value $version
            Set-GitHubOutput -Name 'published' -Value ([string]$published).ToLowerInvariant()
        }
        Write-Summary ($lines -join "`n")
    }
}
