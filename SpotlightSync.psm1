#Requires -Version 5.1
Set-StrictMode -Version 3.0

#region Configuration

function Get-SpotlightConfig {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [string] $AppDir      = (Join-Path $env:LOCALAPPDATA 'SpotlightSync'),
        [string] $PictureRoot = (Join-Path ([Environment]::GetFolderPath('MyPictures')) 'Spotlight'),
        [string] $Version     = '0.0.0'
    )
    @{
        Version          = $Version
        TaskName         = 'SpotlightSync'
        MutexName        = 'Local\SpotlightSync'
        AppDir           = $AppDir
        BinDir           = Join-Path $AppDir 'bin'
        PictureRoot      = $PictureRoot
        StateFile        = Join-Path $AppDir 'state.json'
        SettingsFile     = Join-Path $AppDir 'settings.json'
        LogFile          = Join-Path $AppDir 'spotlight.log'
        HistoryName      = 'history.txt'
        GuideName        = 'SpotlightSync guide.html'
        KeepPictures     = 30
        KeepHistory      = 500
        KeepHistoryLines = 365
        MaxLogBytes      = 256KB
        MinImageBytes    = 50KB
        MaxImageBytes    = 30MB
        MaxFeedBytes     = 2MB
        MaxRedirects     = 3
        RetryAttempts    = 3
        FeedTimeoutSec   = 20
        ImageTimeoutSec  = 60
        MaxPackageBytes  = 5MB
        AllowedHosts     = @('.microsoft', '.microsoft.com', '.msn.com')
        UpdateHosts      = @('github.com', '.githubusercontent.com')
        Repository       = 'nebu0/SpotlightSync'
        UpdateIntervalDays = 7
        UserAgent        = "SpotlightSync/$Version"
    }
}

function Get-SurfaceDefinition {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    if ($Surface -eq 'Lock') { return [pscustomobject]@{ Name = 'Lock'; Label = 'Lock screen'; Folder = 'Lock screen' } }
    [pscustomobject]@{ Name = 'Desktop'; Label = 'Desktop'; Folder = 'Desktop' }
}

function Resolve-SurfaceList {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop', 'All')][string] $Surface)
    if ($Surface -eq 'All') { 'Lock'; 'Desktop'; return }
    $Surface
}

function Get-SurfaceFolder {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    Join-Path $Script:Config.PictureRoot (Get-SurfaceDefinition $Surface).Folder
}

#endregion
#region Utilities

function Get-PropertyValue {
    # PSObject.Properties[] stays safe under strict mode, even on an empty JSON object.
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][AllowNull()] $InputObject,
        [Parameter(Mandatory, Position = 1)][string[]] $Path
    )
    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        $property = $current.PSObject.Properties[$name]
        if (-not $property) { return $null }
        $current = $property.Value
    }
    $current
}

function Get-RegistryValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Name)
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $key) { return $null }
    $key.GetValue($Name, $null)
}

function Test-SamePath {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $Left, [AllowEmptyString()][string] $Right)
    [string]::Equals($Left, $Right, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-PlainText {
    # Feed text ends up in file names and logs: drop control characters (line injection)
    # and format characters such as U+202E (file name spoofing).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string] $Text)
    ([string] $Text -replace '[\p{Cc}\p{Cf}]', ' ' -replace '\s+', ' ').Trim()
}

function Invoke-WithMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][scriptblock] $ScriptBlock,
        $OnBusy = $null
    )
    $mutex = New-Object Threading.Mutex($false, $Name)
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { return $OnBusy }
        & $ScriptBlock
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Initialize-Folder {
    # Also runs during a dry run: the log needs its folder.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]] $Path)
    foreach ($folder in $Path) {
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force -WhatIf:$false -Confirm:$false | Out-Null }
    }
}

#endregion
#region Settings and state

function ConvertFrom-SettingJson {
    # Saved lists the keys found in the file, so an install can tell "never chosen" from "turned off".
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyString()][string] $Json)
    $settings = @{ RespectUserChoice = $true; AutoUpdate = $false; Saved = @() }
    $saved = if ($Json) { $Json | ConvertFrom-Json } else { $null }
    foreach ($name in 'RespectUserChoice', 'AutoUpdate') {
        $value = Get-PropertyValue $saved $name
        if ($value -is [bool]) { $settings[$name] = $value; $settings.Saved += $name }
    }
    $settings
}

function Read-SpotlightSetting {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $file = $Script:Config.SettingsFile
    if (-not (Test-Path -LiteralPath $file)) { return ConvertFrom-SettingJson '' }
    try { ConvertFrom-SettingJson ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)) }
    catch {
        Write-SpotlightLog "Unreadable settings file, defaults used: $($_.Exception.Message)" 'WARN'
        ConvertFrom-SettingJson ''
    }
}

function Save-SpotlightSetting {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable] $Setting)
    $file = $Script:Config.SettingsFile
    if (-not $PSCmdlet.ShouldProcess($file, 'Save settings')) { return }
    $values = [ordered]@{}
    foreach ($name in 'RespectUserChoice', 'AutoUpdate') {
        if (@($Setting['Saved']) -contains $name) { $values[$name] = [bool] $Setting[$name] }
    }
    [IO.File]::WriteAllText($file, ($values | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
}

function Save-SettingValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('RespectUserChoice', 'AutoUpdate')][string] $Name, [Parameter(Mandatory)][bool] $Value)
    Initialize-Folder $Script:Config.AppDir
    $settings = Read-SpotlightSetting
    $settings[$Name] = $Value
    $settings.Saved = @(@($settings.Saved) + $Name | Select-Object -Unique)
    Save-SpotlightSetting -Setting $settings -Confirm:$false -WhatIf:$false
}

function ConvertTo-SurfaceState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()] $InputObject)
    $state = [pscustomobject]@{ LastAppliedDate = ''; LastFile = ''; History = @() }
    if ($null -eq $InputObject) { return $state }
    foreach ($name in 'LastAppliedDate', 'LastFile') {
        $value = Get-PropertyValue $InputObject $name
        if ($value) { $state.$name = [string] $value }
    }
    $history = Get-PropertyValue $InputObject 'History'
    if ($history) { $state.History = @($history) }
    $state
}

function ConvertFrom-StateJson {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyString()][string] $Json)
    $saved = if ($Json) { $Json | ConvertFrom-Json } else { $null }
    $surfaces = Get-PropertyValue $saved 'Surfaces'
    @{
        Lock    = ConvertTo-SurfaceState (Get-PropertyValue $surfaces 'Lock')
        Desktop = ConvertTo-SurfaceState (Get-PropertyValue $surfaces 'Desktop')
        Update  = [pscustomobject]@{
            LastCheck = [string] (Get-PropertyValue $saved 'Update', 'LastCheck')
            Notice    = [string] (Get-PropertyValue $saved 'Update', 'Notice')
        }
    }
}

function ConvertTo-StateJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable] $State, [Parameter(Mandatory)][int] $KeepHistory)
    $surfaces = [ordered]@{}
    foreach ($name in 'Lock', 'Desktop') {
        $s = $State[$name]
        $surfaces[$name] = [ordered]@{
            LastAppliedDate = $s.LastAppliedDate
            LastFile        = $s.LastFile
            History         = @($s.History | Select-Object -Last $KeepHistory)
        }
    }
    $update = [ordered]@{ LastCheck = $State.Update.LastCheck; Notice = $State.Update.Notice }
    [ordered]@{ Version = 2; Surfaces = $surfaces; Update = $update } | ConvertTo-Json -Depth 5
}

function Read-SpotlightState {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $file = $Script:Config.StateFile
    if (-not (Test-Path -LiteralPath $file)) { return ConvertFrom-StateJson '' }
    try {
        ConvertFrom-StateJson ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8))
    } catch {
        Write-SpotlightLog "Unreadable state file, reset: $($_.Exception.Message)" 'WARN'
        ConvertFrom-StateJson ''
    }
}

function Save-SpotlightState {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable] $State)
    $file = $Script:Config.StateFile
    if (-not $PSCmdlet.ShouldProcess($file, 'Save state')) { return }
    $tmp = "$file.tmp"
    $json = ConvertTo-StateJson -State $State -KeepHistory $Script:Config.KeepHistory
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $file -Force -Confirm:$false
}

function Get-CombinedHistory {
    # Shared across screens so a photo never shows up on both.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][hashtable] $State)
    @($State.Lock.History) + @($State.Desktop.History) | Where-Object { $_ }
}

#endregion
#region Log

function Format-LogLine {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][datetime] $Time,
        [Parameter(Mandatory)][string] $Level,
        [Parameter(Mandatory)][AllowEmptyString()][string] $Message,
        [string] $Surface = ''
    )
    $scope = if ($Surface) { "[$Surface] " } else { '' }
    '{0:yyyy-MM-ddTHH:mm:ss} {1,-5} {2}{3}' -f $Time, $Level, $scope, (ConvertTo-PlainText $Message)
}

function Write-SpotlightLog {
    # Written even during a dry run; a logging failure never fails the run.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string] $Level = 'INFO',
        [string] $Surface = ''
    )
    $line = Format-LogLine -Time (Get-Date) -Level $Level -Message $Message -Surface $Surface
    Write-Verbose $line
    $file = $Script:Config.LogFile
    try {
        if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt $Script:Config.MaxLogBytes) {
            Move-Item -LiteralPath $file -Destination "$file.old" -Force -WhatIf:$false -Confirm:$false
        }
        Add-Content -LiteralPath $file -Value $line -Encoding UTF8 -WhatIf:$false -Confirm:$false
    } catch { Write-Verbose "Log unavailable: $($_.Exception.Message)" }
}

function Get-SpotlightLogTail {
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateRange(1, 10000)][int] $Count = 20)
    $file = $Script:Config.LogFile
    if (-not (Test-Path -LiteralPath $file)) { return }
    Get-Content -LiteralPath $file -Encoding UTF8 -Tail $Count | Where-Object { $_ }
}

#endregion
#region Network

function Get-HttpStatusCode {
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()] $Exception)
    $response = Get-PropertyValue $Exception 'Response'
    if ($response) { return [int] $response.StatusCode }
    0
}

function Test-RetryableStatus {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][int] $StatusCode)
    -not ($StatusCode -ge 400 -and $StatusCode -lt 500 -and $StatusCode -notin 408, 429)
}

function Invoke-WithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][scriptblock] $Action,
        [int] $Attempts = $Script:Config.RetryAttempts
    )
    for ($i = 1; $i -le $Attempts; $i++) {
        try { return & $Action }
        catch {
            $retryable = Test-RetryableStatus (Get-HttpStatusCode $_.Exception)
            if (-not $retryable -or $i -eq $Attempts) { throw }
            $delay = [math]::Pow(2, $i) * 2
            Write-SpotlightLog "Attempt $i/$Attempts failed ($($_.Exception.Message)), retrying in $delay s." 'WARN'
            Start-Sleep -Seconds $delay
        }
    }
}

function Test-AllowedUri {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string] $Uri,
        [string[]] $AllowedHosts = $Script:Config.AllowedHosts
    )
    $parsed = $null
    if (-not [uri]::TryCreate($Uri, [UriKind]::Absolute, [ref] $parsed)) { return $false }
    if ($parsed.Scheme -ne 'https') { return $false }
    # '.example.com' matches any subdomain; 'example.com' matches that host only (not 'evilexample.com').
    $hostName = $parsed.Host
    @($AllowedHosts | Where-Object { $hostName -eq $_ -or ($_.StartsWith('.') -and $hostName.EndsWith($_, [StringComparison]::OrdinalIgnoreCase)) }).Count -gt 0
}

function Resolve-RedirectTarget {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int] $StatusCode,
        [AllowEmptyString()][string] $Location,
        [Parameter(Mandatory)][string] $BaseUri
    )
    if ($StatusCode -notin 301, 302, 303, 307, 308) { return $null }
    if (-not $Location) { throw "Redirect ($StatusCode) without a Location header." }
    (New-Object Uri ([uri] $BaseUri), $Location).AbsoluteUri
}

function Read-CappedStream {
    # The CDN uses chunked encoding (no Content-Length), so the cap is enforced while reading.
    [CmdletBinding()]
    [OutputType([byte[]], [Array])]
    param([Parameter(Mandatory)][IO.Stream] $Stream, [Parameter(Mandatory)][long] $MaxBytes)
    $buffer = New-Object byte[] 81920
    $memory = New-Object IO.MemoryStream
    try {
        while (($read = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            if ($memory.Length + $read -gt $MaxBytes) { throw "Response larger than $MaxBytes bytes: download aborted." }
            $memory.Write($buffer, 0, $read)
        }
        , $memory.ToArray()
    } finally { $memory.Dispose() }
}

function Invoke-HttpGet {
    # Redirects are followed by hand so every hop goes through Test-AllowedUri.
    # Returns an object so the byte array is not unrolled by the pipeline.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][long] $MaxBytes,
        [Parameter(Mandatory)][int] $TimeoutSec,
        [string[]] $AllowedHosts = $Script:Config.AllowedHosts
    )
    $current = $Uri
    for ($hop = 0; $hop -le $Script:Config.MaxRedirects; $hop++) {
        if (-not (Test-AllowedUri $current $AllowedHosts)) { throw "Blocked address (HTTPS on an allowed domain required): $current" }
        $response = Get-HttpResponse -Uri $current -TimeoutSec $TimeoutSec
        try {
            $target = Resolve-RedirectTarget -StatusCode ([int] $response.StatusCode) -Location $response.Headers['Location'] -BaseUri $current
            if (-not $target) {
                $stream = $response.GetResponseStream()
                try { return [pscustomobject]@{ Uri = $current; Bytes = (Read-CappedStream -Stream $stream -MaxBytes $MaxBytes) } }
                finally { $stream.Dispose() }
            }
        } finally { $response.Close() }
        $current = $target
    }
    throw "Too many redirects (more than $($Script:Config.MaxRedirects)) for $Uri."
}

function Get-FeedText {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Uri', Justification = 'Used in the retry block.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Uri)
    $body = Invoke-WithRetry { Invoke-HttpGet -Uri $Uri -MaxBytes $Script:Config.MaxFeedBytes -TimeoutSec $Script:Config.FeedTimeoutSec }
    [Text.Encoding]::UTF8.GetString($body.Bytes)
}

function Get-NetworkRefusal {
    # Same rules as Windows Spotlight.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Connectivity, [AllowNull()] $Cost)
    if ($Connectivity -ne 'InternetAccess') { return 'no Internet access' }
    if ($null -eq $Cost) { return $null }
    if ($Cost.Roaming) { return 'roaming' }
    if ($Cost.OverDataLimit -or [string] $Cost.NetworkCostType -in 'Fixed', 'Variable') { return 'metered connection' }
    if ($Cost.BackgroundDataUsageRestricted) { return 'background data restricted' }
    $null
}

function Get-NetworkBlockReason {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    try {
        $connectionProfile = Get-InternetConnectionProfile
        if ($null -eq $connectionProfile) { return 'offline' }
        Get-NetworkRefusal -Connectivity ([string] $connectionProfile.GetNetworkConnectivityLevel()) -Cost $connectionProfile.GetConnectionCost()
    } catch {
        Write-SpotlightLog "Network state unknown, trying anyway: $($_.Exception.Message)" 'WARN'
        $null
    }
}

function Get-SecureProtocol {
    # TLS 1.3 is only available in Schannel from build 20348.
    [CmdletBinding()]
    [OutputType([Net.SecurityProtocolType])]
    param([Parameter(Mandatory)][int] $Build)
    $protocol = [Net.SecurityProtocolType]::Tls12
    $tls13 = 'Tls13' -as [Net.SecurityProtocolType]
    if ($tls13 -and $Build -ge 20348) { $protocol = $protocol -bor $tls13 }
    $protocol
}

#endregion
#region Feed

# Lock screen: arc.msn.com v3, placement 338387 (ContentDeliveryManager).
# Desktop: fd.api.iris.microsoft.com v4, placement 88000820 (DesktopSpotlight).

function ConvertTo-QueryString {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][Collections.IDictionary] $Query)
    (@($Query.GetEnumerator() | ForEach-Object { '{0}={1}' -f $_.Key, [uri]::EscapeDataString([string] $_.Value) })) -join '&'
}

function Get-FeedUri {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)][hashtable] $Context
    )
    if ($Surface -eq 'Lock') {
        $query = [ordered]@{
            pid = '338387'; fmt = 'json'; rafb = '0'; ua = 'WindowsShellClient/0'; cdm = '1'
            disphorzres = $Context.Width; dispvertres = $Context.Height; lo = '80217'
            pl = $Context.Culture; lc = $Context.Culture; ctry = $Context.Region
            time = $Context.Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        return 'https://arc.msn.com/v3/Delivery/Placement?' + (ConvertTo-QueryString $query)
    }
    # The server always answers in 3840x2160, whatever resolution is sent.
    $query = [ordered]@{
        asid = $Context.RequestId; placement = '88000820'; bcnt = '4'
        country = $Context.Region; locale = $Context.Culture; lc = $Context.Culture; pl = $Context.Culture
        fmt = 'json'; clr = 'cdmlite'; devfam = 'Windows.Desktop'; devosver = $Context.OsVersion
        disphorzres = $Context.Width; dispvertres = $Context.Height; ldisphorzres = $Context.Width; ldispvertres = $Context.Height
    }
    'https://fd.api.iris.microsoft.com/v4/api/selection?' + (ConvertTo-QueryString $query)
}

function Get-FeedAd {
    # Each item is itself a JSON string.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Json)
    $items = Get-PropertyValue ($Json | ConvertFrom-Json) 'batchrsp', 'items'
    if (-not $items) { throw 'Spotlight response without content (unexpected format or no photo available).' }
    foreach ($entry in $items) {
        try { Get-PropertyValue ($entry.item | ConvertFrom-Json) 'ad' }
        catch { Write-SpotlightLog "Unreadable Spotlight item skipped: $($_.Exception.Message)" 'WARN' }
    }
}

function ConvertTo-SpotlightCandidate {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string] $Url,
        [AllowEmptyString()][string] $Title = '',
        [AllowEmptyString()][string] $Location = '',
        [AllowEmptyString()][string] $Copyright = '',
        [AllowEmptyString()][string] $InfoUri = ''
    )
    [pscustomobject]@{
        Id        = ([uri] $Url).Segments[-1]
        Url       = $Url
        Title     = ConvertTo-PlainText $Title
        Location  = ConvertTo-PlainText $Location
        Copyright = ConvertTo-PlainText $Copyright
        InfoUri   = if ($InfoUri -match '^https://\S+$') { $InfoUri } else { '' }
    }
}

function ConvertFrom-LockAd {
    # On the lock screen feed, 'title_text' holds the location.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ad, [Parameter(Mandatory)][ValidateSet('Landscape', 'Portrait')][string] $Orientation)
    $url = Get-PropertyValue $Ad ('image_fullscreen_001_' + $Orientation.ToLowerInvariant()), 'u'
    if (-not $url) { return $null }
    ConvertTo-SpotlightCandidate -Url $url -Location ([string] (Get-PropertyValue $Ad 'title_text', 'tx')) `
        -Copyright ([string] (Get-PropertyValue $Ad 'copyright_text', 'tx'))
}

function ConvertFrom-DesktopAd {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ad, [Parameter(Mandatory)][ValidateSet('Landscape', 'Portrait')][string] $Orientation)
    $url = Get-PropertyValue $Ad ($Orientation.ToLowerInvariant() + 'Image'), 'asset'
    if (-not $url) { return $null }
    $hover = [string] (Get-PropertyValue $Ad 'iconHoverText')
    ConvertTo-SpotlightCandidate -Url $url -Title ([string] (Get-PropertyValue $Ad 'title')) -Location (($hover -split "`r?`n")[0]) `
        -Copyright ([string] (Get-PropertyValue $Ad 'copyright')) -InfoUri ([string] (Get-PropertyValue $Ad 'ctaUri'))
}

function ConvertFrom-SpotlightFeed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Json,
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)][ValidateSet('Landscape', 'Portrait')][string] $Orientation
    )
    foreach ($ad in Get-FeedAd $Json) {
        $candidate = if ($Surface -eq 'Lock') { ConvertFrom-LockAd $ad $Orientation } else { ConvertFrom-DesktopAd $ad $Orientation }
        if ($candidate -and (Test-AllowedUri $candidate.Url)) { $candidate }
    }
}

function Get-Orientation {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int] $Width, [Parameter(Mandatory)][int] $Height)
    if ($Height -gt $Width) { return 'Portrait' }
    'Landscape'
}

function Get-FeedContext {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $size = Get-DisplaySize
    @{
        Culture   = (Get-Culture).Name
        Region    = [Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName
        Width     = $size.W
        Height    = $size.H
        OsVersion = Get-OsVersion
        Now       = Get-Date
        RequestId = [guid]::NewGuid().ToString('N').ToUpperInvariant()
    }
}

function Get-SpotlightCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    $context = Get-FeedContext
    $json = Get-FeedText -Uri (Get-FeedUri -Surface $Surface -Context $context)
    ConvertFrom-SpotlightFeed -Json $json -Surface $Surface -Orientation (Get-Orientation $context.Width $context.Height)
}

function Select-NewCandidate {
    # Repeats are accepted once every candidate has been shown.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][object[]] $Candidate = @(), [AllowEmptyCollection()][string[]] $History = @())
    $new = @($Candidate | Where-Object { $History -notcontains $_.Id })
    if ($new.Count -gt 0) { return $new | Write-Output }
    $Candidate | Write-Output
}

function Get-CandidateLabel {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Candidate)
    if ($Candidate.Title -and $Candidate.Location) { return '{0} ({1})' -f $Candidate.Title, $Candidate.Location }
    if ($Candidate.Title) { return $Candidate.Title }
    if ($Candidate.Location) { return $Candidate.Location }
    'Spotlight'
}

#endregion
#region Pictures

$Script:PictureNamePattern = '^\d{4}-\d{2}-\d{2} - .+\.jpg$'

function Test-JpegSignature {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][byte[]] $Header = @())
    $Header.Count -ge 3 -and $Header[0] -eq 0xFF -and $Header[1] -eq 0xD8 -and $Header[2] -eq 0xFF
}

function Test-SofMarker {
    # C0-CF, except DHT (C4), JPG (C8) and DAC (CC).
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][int] $Marker)
    $Marker -ge 0xC0 -and $Marker -le 0xCF -and $Marker -notin 0xC4, 0xC8, 0xCC
}

function Get-JpegSize {
    # Reads the frame header instead of decoding untrusted data with GDI+.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyCollection()][byte[]] $Bytes = @())
    $i = 2
    while ($i + 8 -lt $Bytes.Length) {
        if ($Bytes[$i] -ne 0xFF) { return $null }
        $marker = $Bytes[$i + 1]
        if ($marker -eq 0xFF) { $i++; continue }
        if (Test-SofMarker $marker) { return @{ H = $Bytes[$i + 5] * 256 + $Bytes[$i + 6]; W = $Bytes[$i + 7] * 256 + $Bytes[$i + 8] } }
        $i += 2 + $Bytes[$i + 2] * 256 + $Bytes[$i + 3]
    }
    $null
}

function Test-ImageFitsScreen {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][int] $ImageWidth, [Parameter(Mandatory)][int] $ImageHeight,
        [Parameter(Mandatory)][int] $ScreenWidth, [Parameter(Mandatory)][int] $ScreenHeight,
        [int] $MinSide = 1080
    )
    $sameOrientation = ($ImageWidth -gt $ImageHeight) -eq ($ScreenWidth -gt $ScreenHeight)
    $required = [math]::Min($MinSide, [math]::Min($ScreenWidth, $ScreenHeight))
    $sameOrientation -and [math]::Min($ImageWidth, $ImageHeight) -ge $required
}

function Get-ImageRejection {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()][byte[]] $Bytes = @(),
        [Parameter(Mandatory)][hashtable] $Screen,
        [long] $MinBytes = $Script:Config.MinImageBytes
    )
    if ($Bytes.Length -lt $MinBytes) { return "file too small ($($Bytes.Length) bytes)" }
    if (-not (Test-JpegSignature $Bytes[0..2])) { return 'not a JPEG file' }
    $size = Get-JpegSize $Bytes
    if (-not $size) { return 'malformed JPEG header' }
    if (-not (Test-ImageFitsScreen -ImageWidth $size.W -ImageHeight $size.H -ScreenWidth $Screen.W -ScreenHeight $Screen.H)) {
        return "{0}x{1} does not suit a {2}x{3} screen" -f $size.W, $size.H, $Screen.W, $Screen.H
    }
    $null
}

function ConvertTo-SafeFileName {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Text, [int] $MaxLength = 100)
    $clean = ((ConvertTo-PlainText $Text) -replace '[\\/:*?"<>|]', '' -replace '\s+', ' ').Trim().TrimEnd('.')
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength).Trim() }
    if (-not $clean) { return 'Spotlight' }
    $clean
}

function Get-PictureBaseName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime] $Date, [Parameter(Mandatory)] $Candidate)
    '{0:yyyy-MM-dd} - {1}' -f $Date, (ConvertTo-SafeFileName (Get-CandidateLabel $Candidate))
}

function Get-UniquePicturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $BaseName)
    $path = Join-Path $Folder "$BaseName.jpg"
    for ($n = 2; Test-Path -LiteralPath $path; $n++) { $path = Join-Path $Folder "$BaseName ($n).jpg" }
    $path
}

function Save-SpotlightImage {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Candidate, [Parameter(Mandatory)][string] $Folder)
    if (-not $PSCmdlet.ShouldProcess($Candidate.Url, 'Download')) { return '(dry run)' }
    $body = Invoke-WithRetry { Invoke-HttpGet -Uri $Candidate.Url -MaxBytes $Script:Config.MaxImageBytes -TimeoutSec $Script:Config.ImageTimeoutSec }
    $rejection = Get-ImageRejection -Bytes $body.Bytes -Screen (Get-DisplaySize)
    if ($rejection) { throw "invalid download: $rejection" }
    $destination = Get-UniquePicturePath -Folder $Folder -BaseName (Get-PictureBaseName -Date (Get-Date) -Candidate $Candidate)
    $tmp = Join-Path $Script:Config.AppDir ('download-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllBytes($tmp, $body.Bytes)
        Move-Item -LiteralPath $tmp -Destination $destination -Force -Confirm:$false
        $destination
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -Confirm:$false -ErrorAction SilentlyContinue }
    }
}

function Select-ExpiredPicture {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][IO.FileInfo[]] $File = @(),
        [Parameter(Mandatory)][int] $Keep,
        [AllowEmptyString()][string] $Exclude = ''
    )
    $File | Where-Object { $_.Name -match $Script:PictureNamePattern -and -not (Test-SamePath $_.FullName $Exclude) } |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip ([math]::Max(0, $Keep - 1))
}

function Remove-OldPicture {
    # Only files matching PictureNamePattern are deleted; pictures added by hand are left alone.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Folder, [AllowEmptyString()][string] $Keep = '')
    $files = @(Get-ChildItem -LiteralPath $Folder -Filter '*.jpg' -File -ErrorAction SilentlyContinue)
    Select-ExpiredPicture -File $files -Keep $Script:Config.KeepPictures -Exclude $Keep |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Format-HistoryLine {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Date, [Parameter(Mandatory)] $Candidate)
    (@($Date, (Get-CandidateLabel $Candidate), $Candidate.Copyright, $Candidate.InfoUri) | Where-Object { $_ }) -join '  '
}

function Add-HistoryLine {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $Line)
    $file = Join-Path $Folder $Script:Config.HistoryName
    if (-not $PSCmdlet.ShouldProcess($file, 'Append to history')) { return }
    $lines = @()
    if (Test-Path -LiteralPath $file) { $lines = @(Get-Content -LiteralPath $file -Encoding UTF8) }
    $lines = @(@($lines) + $Line | Select-Object -Last $Script:Config.KeepHistoryLines)
    Set-Content -LiteralPath $file -Value $lines -Encoding UTF8
}

function Clear-OrphanFile {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    Get-ChildItem -LiteralPath $Script:Config.AppDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'download-*.tmp' -or $_.Name -like '*.json.tmp' } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

#endregion
#region Policies and user choice

# Policy names as shown in the Windows ADMX templates (CloudContent.admx, ControlPanelDisplay.admx).

function Get-PolicyRule {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    $cloud = 'HKCU:\Software\Policies\Microsoft\Windows\CloudContent'
    $rules = @(
        @{ Path = $cloud; Name = 'DisableWindowsSpotlightFeatures'; Value = 1; Why = 'policy "Turn off all Windows spotlight features"' }
    )
    if ($Surface -eq 'Lock') {
        $rules += @{ Path = $cloud; Name = 'ConfigureWindowsSpotlight'; Value = 2; Why = 'policy "Configure Windows spotlight on lock screen" is disabled' }
        $rules += @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'; Name = 'NoChangingLockScreen'; Value = 1; Why = 'policy "Prevent changing lock screen and logon image"' }
    } else {
        $rules += @{ Path = $cloud; Name = 'DisableSpotlightCollectionOnDesktop'; Value = 1; Why = 'policy "Turn off Spotlight collection on Desktop"' }
        $rules += @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\ActiveDesktop'; Name = 'NoChangingWallPaper'; Value = 1; Why = 'policy "Prevent changing desktop background"' }
    }
    $rules
}

function Get-ForcedImageRule {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    if ($Surface -eq 'Lock') { return @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'; Name = 'LockScreenImage' } }
    @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\System'; Name = 'Wallpaper' }
}

function Test-PolicyMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][hashtable] $Rule, [AllowNull()] $Value)
    $null -ne $Value -and [string] $Value -eq [string] $Rule.Value
}

function Get-BlockReason {
    # Honored in both modes.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface)
    foreach ($rule in Get-PolicyRule $Surface) {
        if (Test-PolicyMatch $rule (Get-RegistryValue -Path $rule.Path -Name $rule.Name)) { return $rule.Why }
    }
    $forced = Get-ForcedImageRule $Surface
    $image = Get-RegistryValue -Path $forced.Path -Name $forced.Name
    if ($image) { return "image forced by policy ($image)" }
    try { if (Test-EnergySaverOn) { return 'energy saver is on' } }
    catch { Write-SpotlightLog "Energy saver state unavailable: $($_.Exception.Message)" 'WARN' }
    $null
}

function Get-BackgroundTypeLabel {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] $BackgroundType)
    switch ([string] $BackgroundType) {
        '1'     { 'Solid color selected in Settings' }
        '2'     { 'Slideshow selected in Settings' }
        '3'     { 'Windows spotlight selected in Settings' }
        default { $null }
    }
}

function Get-ImageChangeReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Current, [Parameter(Mandatory)][string] $Expected)
    if ($Current -and -not (Test-SamePath $Current $Expected)) { return "another picture selected in Settings ($Current)" }
    $null
}

function Get-LockOverrideReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $LastFile)
    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    if ((Get-RegistryValue -Path $cdm -Name 'RotatingLockScreenEnabled') -eq 1) { return Get-BackgroundTypeLabel 3 }
    if ((Get-RegistryValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lock Screen' -Name 'SlideshowEnabled') -eq 1) { return Get-BackgroundTypeLabel 2 }
    try { Get-ImageChangeReason -Current (Get-CurrentLockScreenPath) -Expected $LastFile }
    catch { Write-SpotlightLog "Current image unknown: $($_.Exception.Message)" 'WARN'; $null }
}

function Get-DesktopOverrideReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $LastFile)
    $mode = Get-BackgroundTypeLabel (Get-BackgroundType)
    if ($mode) { return $mode }
    Get-ImageChangeReason -Current (Get-CurrentWallpaperPath) -Expected $LastFile
}

function Get-UserOverrideReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface, [Parameter(Mandatory)] $SurfaceState)
    if (-not $SurfaceState.LastFile) { return $null }
    if ($Surface -eq 'Lock') { return Get-LockOverrideReason -LastFile $SurfaceState.LastFile }
    Get-DesktopOverrideReason -LastFile $SurfaceState.LastFile
}

#endregion
#region Platform

$Script:WallpaperKey   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers'
$Script:DesktopKey     = 'HKCU:\Control Panel\Desktop'
$Script:EnvironmentKey = 'HKCU:\Environment'

function Initialize-Native {
    if ('SpotlightSync.Native' -as [type]) { return }
    Add-Type -Namespace SpotlightSync -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
[DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
[DllImport("gdi32.dll")]  public static extern int GetDeviceCaps(IntPtr hdc, int nIndex);
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, string pvParam, uint fWinIni);
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
}

function Get-NativeDisplaySize {
    # DESKTOPHORZRES (118) / DESKTOPVERTRES (117): physical pixels, unaffected by display scaling.
    Initialize-Native
    $hdc = [SpotlightSync.Native]::GetDC([IntPtr]::Zero)
    try { @{ W = [SpotlightSync.Native]::GetDeviceCaps($hdc, 118); H = [SpotlightSync.Native]::GetDeviceCaps($hdc, 117) } }
    finally { [void] [SpotlightSync.Native]::ReleaseDC([IntPtr]::Zero, $hdc) }
}

function Get-DisplaySize {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    if ($Script:Runtime.DisplaySize) { return $Script:Runtime.DisplaySize }
    try {
        $size = Get-NativeDisplaySize
        if ($size.W -gt 0 -and $size.H -gt 0) { $Script:Runtime.DisplaySize = $size; return $size }
    } catch { Write-SpotlightLog "Resolution unavailable: $($_.Exception.Message)" 'WARN' }
    @{ W = 1920; H = 1080 }
}

function Get-OsVersion {
    $cv = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    '10.0.{0}.{1}' -f $cv.GetValue('CurrentBuild'), $cv.GetValue('UBR')
}

function Get-WindowsBuild { [Environment]::OSVersion.Version.Build }

function New-HttpRequest {
    # Certificate validation is left to Windows.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][int] $TimeoutSec)
    $request = [Net.HttpWebRequest]::Create($Uri)
    $request.Method                 = 'GET'
    $request.AllowAutoRedirect      = $false
    $request.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $request.UserAgent              = $Script:Config.UserAgent
    $request.Timeout                = $TimeoutSec * 1000
    $request.ReadWriteTimeout       = $TimeoutSec * 1000
    $request
}

function Get-HttpResponse {
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][int] $TimeoutSec)
    # PowerShell wraps .NET errors; the WebException inside carries the HTTP status and a readable message.
    try { (New-HttpRequest -Uri $Uri -TimeoutSec $TimeoutSec).GetResponse() }
    catch [Management.Automation.MethodInvocationException] { throw $_.Exception.InnerException }
}

function Set-SecureTransport {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Process-local setting.')]
    [CmdletBinding()]
    param()
    [Net.ServicePointManager]::SecurityProtocol = Get-SecureProtocol -Build (Get-WindowsBuild)
}

function Initialize-WinRt {
    if ($Script:Runtime.AsTaskOp) { return }
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 }
    $Script:Runtime.AsTaskAction = $asTask | Where-Object { $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction' } | Select-Object -First 1
    $Script:Runtime.AsTaskOp     = $asTask | Where-Object { $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
}

function Wait-WinRtOperation {
    param([Parameter(Mandatory)] $Operation, [Parameter(Mandatory)][type] $ResultType)
    Initialize-WinRt
    $task = $Script:Runtime.AsTaskOp.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    if (-not $task.Wait(30000)) { throw 'Timed out (WinRT operation).' }
    $task.Result
}

function Wait-WinRtAction {
    param([Parameter(Mandatory)] $Action)
    Initialize-WinRt
    $task = $Script:Runtime.AsTaskAction.Invoke($null, @($Action))
    if (-not $task.Wait(30000)) { throw 'Timed out (WinRT action).' }
}

function Get-StorageFile {
    param([Parameter(Mandatory)][string] $Path)
    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    Wait-WinRtOperation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($Path)) ([Windows.Storage.StorageFile])
}

function Get-InternetConnectionProfile {
    $null = [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
}

function Test-EnergySaverOn {
    $null = [Windows.System.Power.PowerManager, Windows.System.Power, ContentType = WindowsRuntime]
    [string] [Windows.System.Power.PowerManager]::EnergySaverStatus -eq 'On'
}

function Get-CurrentLockScreenPath {
    $null = [Windows.System.UserProfile.LockScreen, Windows.System.UserProfile, ContentType = WindowsRuntime]
    $file = [Windows.System.UserProfile.LockScreen]::OriginalImageFile
    if ($file -and $file.IsFile) { return $file.LocalPath }
    $null
}

function Get-CurrentWallpaperPath { [string] (Get-RegistryValue -Path $Script:DesktopKey -Name 'WallPaper') }

function Get-BackgroundType {
    # 0 picture, 1 solid color, 2 slideshow, 3 Windows spotlight.
    Get-RegistryValue -Path $Script:WallpaperKey -Name 'BackgroundType'
}

function Set-LockScreenImage {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Path)
    if (-not $PSCmdlet.ShouldProcess($Path, 'Set as lock screen')) { return }
    $null = [Windows.System.UserProfile.LockScreen, Windows.System.UserProfile, ContentType = WindowsRuntime]
    Wait-WinRtAction ([Windows.System.UserProfile.LockScreen]::SetImageFileAsync((Get-StorageFile $Path)))
}

function Set-DesktopWallpaper {
    # Windows leaves BackgroundType at 3 after SystemParametersInfo when desktop Spotlight was on;
    # Settings writes 0 for a picture, so do the same.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Path)
    if (-not $PSCmdlet.ShouldProcess($Path, 'Set as desktop background')) { return }
    Set-ItemProperty -LiteralPath $Script:DesktopKey -Name 'WallpaperStyle' -Value '10'
    Set-ItemProperty -LiteralPath $Script:DesktopKey -Name 'TileWallpaper'  -Value '0'
    Invoke-SystemWallpaper -Path $Path
    if (Test-Path -LiteralPath $Script:WallpaperKey) {
        Set-ItemProperty -LiteralPath $Script:WallpaperKey -Name 'BackgroundType' -Value 0 -Type DWord
    }
}

function Invoke-SystemWallpaper {
    # SPI_SETDESKWALLPAPER, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
    param([Parameter(Mandatory)][string] $Path)
    Initialize-Native
    if (-not [SpotlightSync.Native]::SystemParametersInfo(0x14, 0, $Path, 3)) {
        throw "SystemParametersInfo failed (code $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))."
    }
}

function Set-SurfaceImage {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface, [Parameter(Mandatory)][string] $Path)
    if (-not $PSCmdlet.ShouldProcess($Path, "Apply ($Surface)")) { return }
    if ($Surface -eq 'Lock') { Set-LockScreenImage -Path $Path -Confirm:$false } else { Set-DesktopWallpaper -Path $Path -Confirm:$false }
}

function Get-UserPathValue {
    # Read unexpanded so %VARIABLES% survive the write-back.
    $key = Get-Item -LiteralPath $Script:EnvironmentKey -ErrorAction SilentlyContinue
    if ($null -eq $key) { return '' }
    [string] $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
}

function Set-UserPathValue {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)
    if (-not $PSCmdlet.ShouldProcess('HKCU\Environment\Path', 'Update the user PATH')) { return }
    if (-not (Test-Path -LiteralPath $Script:EnvironmentKey)) { New-Item -Path $Script:EnvironmentKey -Force | Out-Null }
    Set-ItemProperty -LiteralPath $Script:EnvironmentKey -Name 'Path' -Value $Value -Type ExpandString
    Send-EnvironmentChange
}

function Send-EnvironmentChange {
    # WM_SETTINGCHANGE "Environment" to HWND_BROADCAST, SMTO_ABORTIFHUNG, 5 s.
    Initialize-Native
    $result = [UIntPtr]::Zero
    [void] [SpotlightSync.Native]::SendMessageTimeout([IntPtr] 0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref] $result)
}

#endregion
#region Pipeline

function New-SurfaceDecision {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('Skip', 'Renew')][string] $Action, [string] $Reason = '')
    [pscustomobject]@{ Action = $Action; Reason = $Reason }
}

function New-SurfaceResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop', 'All')][string] $Surface,
        [Parameter(Mandatory)][ValidateSet('Applied', 'Skipped', 'DryRun', 'Failed')][string] $Outcome,
        [Parameter(Mandatory)][string] $Message,
        [string] $Path = ''
    )
    [pscustomobject]@{ PSTypeName = 'SpotlightSync.Result'; Surface = $Surface; Outcome = $Outcome; Message = $Message; Path = $Path }
}

function Get-SurfaceDecision {
    # Policies and energy saver always win. -Force skips the "done today" and user-choice checks;
    # -Daily lets the user's choice stand only until the next day's photo.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)] $SurfaceState,
        [Parameter(Mandatory)][string] $Today,
        [switch] $Force,
        [switch] $Daily
    )
    $doneToday = -not $Force -and $SurfaceState.LastAppliedDate -eq $Today
    $override = if ($Force -or ($doneToday -and -not $Daily)) { $null } else { Get-UserOverrideReason -Surface $Surface -SurfaceState $SurfaceState }
    if ($doneToday -and $override) { return New-SurfaceDecision Skip "Your choice is kept until tomorrow's photo: $override." }
    if ($doneToday) { return New-SurfaceDecision Skip "Today's photo is already applied ($(Split-Path $SurfaceState.LastFile -Leaf))." }
    $block = Get-BlockReason -Surface $Surface
    if ($block) { return New-SurfaceDecision Skip "Paused: $block. Image kept." }
    if ($override -and -not $Daily) { return New-SurfaceDecision Skip "Your choice is respected: $override. Run 'spotlight next' to resume." }
    $network = Get-NetworkBlockReason
    if ($network) { return New-SurfaceDecision Skip "Network not suitable ($network): image kept, retry at the next trigger." }
    New-SurfaceDecision Renew
}

function Select-SpotlightPhoto {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [AllowEmptyCollection()][string[]] $History = @()
    )
    $folder = Get-SurfaceFolder $Surface
    foreach ($candidate in Select-NewCandidate -Candidate @(Get-SpotlightCandidate -Surface $Surface) -History $History) {
        try {
            $path = Save-SpotlightImage -Candidate $candidate -Folder $folder
            return $candidate | Add-Member -NotePropertyName Path -NotePropertyValue $path -PassThru -Force
        } catch { Write-SpotlightLog -Message "Photo '$(Get-CandidateLabel $candidate)' rejected: $($_.Exception.Message)" -Level WARN -Surface $Surface }
    }
    $null
}

function Publish-SpotlightPhoto {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)] $Chosen,
        [Parameter(Mandatory)][hashtable] $State,
        [Parameter(Mandatory)][string] $Today
    )
    $label = (Get-SurfaceDefinition $Surface).Label
    if (-not $PSCmdlet.ShouldProcess($Chosen.Path, "Apply ($label)")) { return $false }
    Set-SurfaceImage -Surface $Surface -Path $Chosen.Path -Confirm:$false
    $surfaceState = $State[$Surface]
    $surfaceState.LastAppliedDate = $Today
    $surfaceState.LastFile        = $Chosen.Path
    $surfaceState.History         = @($surfaceState.History) + $Chosen.Id
    Save-SpotlightState -State $State -Confirm:$false
    $folder = Get-SurfaceFolder $Surface
    Remove-OldPicture -Folder $folder -Keep $Chosen.Path -Confirm:$false
    Add-HistoryLine -Folder $folder -Line (Format-HistoryLine -Date $Today -Candidate $Chosen) -Confirm:$false
    $true
}

function Complete-SurfaceRun {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)][string] $Outcome,
        [Parameter(Mandatory)][string] $Message,
        [string] $Path = ''
    )
    $level = if ($Outcome -eq 'Failed') { 'ERROR' } else { 'INFO' }
    Write-SpotlightLog -Message $Message -Level $level -Surface $Surface
    New-SurfaceResult -Surface $Surface -Outcome $Outcome -Message $Message -Path $Path
}

function Invoke-SpotlightRenewal {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface, [Parameter(Mandatory)][hashtable] $State, [Parameter(Mandatory)][string] $Today)
    $chosen = Select-SpotlightPhoto -Surface $Surface -History (Get-CombinedHistory $State)
    if (-not $chosen) { return Complete-SurfaceRun -Surface $Surface -Outcome Failed -Message 'No usable photo in the feed. Image unchanged.' }
    $label = Get-CandidateLabel $chosen
    if (-not (Publish-SpotlightPhoto -Surface $Surface -Chosen $chosen -State $State -Today $Today)) {
        return Complete-SurfaceRun -Surface $Surface -Outcome DryRun -Message "Would apply '$label'."
    }
    Complete-SurfaceRun -Surface $Surface -Outcome Applied -Message "Applied '$label'." -Path $chosen.Path
}

function Invoke-SpotlightSurface {
    # Never throws: errors become a Failed result.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface,
        [Parameter(Mandatory)][hashtable] $State,
        [Parameter(Mandatory)][string] $Today,
        [switch] $Force,
        [switch] $Daily
    )
    try {
        $decision = Get-SurfaceDecision -Surface $Surface -SurfaceState $State[$Surface] -Today $Today -Force:$Force -Daily:$Daily
        if ($decision.Action -eq 'Skip') { return Complete-SurfaceRun -Surface $Surface -Outcome Skipped -Message $decision.Reason }
        Invoke-SpotlightRenewal -Surface $Surface -State $State -Today $Today
    } catch {
        Complete-SurfaceRun -Surface $Surface -Outcome Failed -Message "Failed: $($_.Exception.Message)"
    }
}

#endregion
#region Package

function Get-PackageItem {
    [CmdletBinding()]
    [OutputType([string], [Array])]
    param()
    # Runtime files only: tests and build scripts stay in the repository.
    'SpotlightSync.psd1', 'SpotlightSync.psm1', 'spotlight.ps1', 'Install.cmd', 'guide.html', 'README.md', 'LICENSE', 'bin'
}

function Copy-SpotlightPackage {
    # Copied to .staging first, then moved in place: a failed copy leaves the installed version intact.
    # Items are replaced rather than merged so files dropped in a newer version do not linger.
    # Unblock-File removes the Mark of the Web added to files extracted from a downloaded ZIP.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Source, [Parameter(Mandatory)][string] $Destination)
    if (Test-SamePath ([IO.Path]::GetFullPath($Source).TrimEnd('\')) ([IO.Path]::GetFullPath($Destination).TrimEnd('\'))) { return }
    if (-not $PSCmdlet.ShouldProcess($Destination, "Copy SpotlightSync $($Script:Config.Version)")) { return }
    $staging = Join-Path $Destination '.staging'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -Confirm:$false }
    Initialize-Folder $staging
    $names = @(Get-PackageItem | Where-Object { Test-Path -LiteralPath (Join-Path $Source $_) })
    foreach ($name in $names) { Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $staging $name) -Recurse -Force -Confirm:$false }
    Get-ChildItem -LiteralPath $staging -Recurse -File | Unblock-File -Confirm:$false
    foreach ($name in $names) {
        $to = Join-Path $Destination $name
        if (Test-Path -LiteralPath $to) { Remove-Item -LiteralPath $to -Recurse -Force -Confirm:$false }
        Move-Item -LiteralPath (Join-Path $staging $name) -Destination $to -Confirm:$false
    }
    Remove-Item -LiteralPath $staging -Recurse -Force -Confirm:$false
    "Files copied to $Destination"
}

function Get-NormalizedPathEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Entry)
    [Environment]::ExpandEnvironmentVariables($Entry.Trim()).TrimEnd('\')
}

function Test-PathEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    $wanted = Get-NormalizedPathEntry $Entry
    @($PathValue -split ';' | Where-Object { Test-SamePath (Get-NormalizedPathEntry $_) $wanted }).Count -gt 0
}

function Get-PathWithEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    if (Test-PathEntry $PathValue $Entry) { return $PathValue }
    (@($PathValue -split ';' | Where-Object { $_ }) + $Entry) -join ';'
}

function Get-PathWithoutEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    $wanted = Get-NormalizedPathEntry $Entry
    (@($PathValue -split ';' | Where-Object { $_ -and -not (Test-SamePath (Get-NormalizedPathEntry $_) $wanted) })) -join ';'
}

function Get-BinPathEntry {
    # Stored as %LOCALAPPDATA%\... so the entry survives a profile rename.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $BinDir, [AllowEmptyString()][string] $LocalAppData = $env:LOCALAPPDATA)
    $prefix = $LocalAppData.TrimEnd('\') + '\'
    if ($LocalAppData -and $BinDir.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return '%LOCALAPPDATA%\' + $BinDir.Substring($prefix.Length) }
    $BinDir
}

function Add-SpotlightToPath {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Delegated to Set-UserPathValue.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    $current = Get-UserPathValue
    $updated = Get-PathWithEntry $current (Get-BinPathEntry $Script:Config.BinDir)
    if ($updated -eq $current) { return "Command 'spotlight' already on your PATH" }
    Set-UserPathValue -Value $updated
    if ($WhatIfPreference) { return }
    "Command 'spotlight' added to your PATH"
}

function Remove-SpotlightFromPath {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Delegated to Set-UserPathValue.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    $current = Get-UserPathValue
    $updated = Get-PathWithoutEntry $current $Script:Config.BinDir
    if ($updated -eq $current) { return }
    Set-UserPathValue -Value $updated
    if ($WhatIfPreference) { return }
    "Command 'spotlight' removed from your PATH"
}

function Get-TaskCommand {
    # conhost --headless (build 17763+) runs without a window; older builds get a hidden window that may flash.
    # --quiet: nobody reads this console, so the update notice is kept for the next interactive command.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][int] $Build, [Parameter(Mandatory)][string] $WindowsDir, [Parameter(Mandatory)][string] $Entry)
    $powershell = Join-Path $WindowsDir 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments  = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Entry`" --quiet"
    if ($Build -ge 17763) { return @{ Execute = Join-Path $WindowsDir 'System32\conhost.exe'; Argument = "--headless `"$powershell`" $arguments" } }
    @{ Execute = $powershell; Argument = "-WindowStyle Hidden $arguments" }
}

function Register-SpotlightTask {
    # The sign-in delay gives the network time to come up.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    $user    = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $command = Get-TaskCommand -Build (Get-WindowsBuild) -WindowsDir $env:WINDIR -Entry (Join-Path $Script:Config.AppDir 'spotlight.ps1')
    $action  = New-ScheduledTaskAction -Execute $command.Execute -Argument $command.Argument
    $logon   = New-ScheduledTaskTrigger -AtLogOn -User $user
    $logon.Delay = 'PT2M'
    $daily   = New-ScheduledTaskTrigger -Daily -At '00:05'
    $class   = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger'
    $unlock  = New-CimInstance -CimClass $class -ClientOnly -Property @{ StateChange = 8; UserId = $user; Enabled = $true; Delay = 'PT1M' }
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    if (-not $PSCmdlet.ShouldProcess($Script:Config.TaskName, 'Register the scheduled task')) { return }
    Register-ScheduledTask -TaskName $Script:Config.TaskName -Action $action -Trigger $logon, $unlock, $daily -Settings $settings `
        -Principal $principal -Description 'Daily Windows Spotlight photos on the lock screen and the desktop (SpotlightSync).' -Force | Out-Null
    Write-SpotlightLog "Scheduled task '$($Script:Config.TaskName)' registered."
    "Scheduled task '$($Script:Config.TaskName)' registered (sign-in, unlock, 00:05)"
}

function Remove-ScheduledTaskIfPresent {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $TaskName)
    if (-not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) { return }
    if (-not $PSCmdlet.ShouldProcess($TaskName, 'Remove the scheduled task')) { return }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-SpotlightLog "Scheduled task '$TaskName' removed."
    "Scheduled task '$TaskName' removed"
}

function Publish-SpotlightGuide {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    $source = Join-Path $Script:ModuleRoot 'guide.html'
    $target = Join-Path $Script:Config.PictureRoot $Script:Config.GuideName
    if (-not (Test-Path -LiteralPath $source)) { return }
    if (-not $PSCmdlet.ShouldProcess($target, 'Copy the user guide')) { return }
    Copy-Item -LiteralPath $source -Destination $target -Force -Confirm:$false
    "User guide saved to $target"
}

function Get-GuidePath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $candidates = (Join-Path $Script:Config.PictureRoot $Script:Config.GuideName), (Join-Path $Script:ModuleRoot 'guide.html')
    $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}

function Remove-FolderDeferred {
    # 'uninstall --purge' runs from the folder being deleted, and cmd.exe still has to read
    # bin\spotlight.cmd after PowerShell exits, so the deletion waits a few seconds.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Path)
    if (-not $PSCmdlet.ShouldProcess($Path, 'Delete the folder once SpotlightSync exits')) { return }
    $command = '/d /c ping -n 4 127.0.0.1 >nul & rd /s /q "{0}"' -f $Path
    Start-Process -FilePath $env:ComSpec -ArgumentList $command -WindowStyle Hidden
}

function Open-Document {
    param([Parameter(Mandatory)][string] $Path)
    Invoke-Item -LiteralPath $Path
}

#endregion
#region Update

function Get-ManifestVersion {
    [CmdletBinding()]
    [OutputType([version])]
    param([Parameter(Mandatory)][string] $Path)
    $match = [regex]::Match([IO.File]::ReadAllText($Path), "ModuleVersion\s*=\s*'(\d+\.\d+\.\d+)'")
    if (-not $match.Success) { throw "No module version in $Path." }
    [version] $match.Groups[1].Value
}

function ConvertTo-ReleaseVersion {
    [CmdletBinding()]
    [OutputType([version])]
    param([AllowEmptyString()][string] $Location)
    if ($Location -notmatch '/releases/tag/v?(\d+\.\d+\.\d+)$') { throw "No release published on github.com/$($Script:Config.Repository)." }
    [version] $Matches[1]
}

function Get-LatestVersion {
    # /releases/latest redirects to /releases/tag/vX.Y.Z; reading the redirect avoids the GitHub API and its rate limit.
    [CmdletBinding()]
    [OutputType([version])]
    param()
    Set-SecureTransport
    $uri = "https://github.com/$($Script:Config.Repository)/releases/latest"
    $location = try {
        Invoke-WithRetry {
            $response = Get-HttpResponse -Uri $uri -TimeoutSec $Script:Config.FeedTimeoutSec
            try { [string] $response.Headers['Location'] } finally { $response.Close() }
        }
    } catch {
        # A private or missing repository answers 404: same outcome as a repository without release.
        if ((Get-HttpStatusCode $_.Exception) -ne 404) { throw }
        ''
    }
    ConvertTo-ReleaseVersion $location
}

function Expand-Package {
    # ZipFile refuses entries that would land outside the destination.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($Path, $Destination)
}

function Invoke-PackageInstaller {
    # --quiet: the update command prints the steps; errors still reach the console (stderr).
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string] $Entry)
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$Entry`" install --quiet"
    (Start-Process -FilePath $powershell -ArgumentList $arguments -Wait -NoNewWindow -PassThru).ExitCode
}

function Install-SpotlightUpdate {
    # Runs the installer of the downloaded version, so a release decides how it installs itself.
    # Returns one line per step, like Install-Spotlight.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][version] $Version)
    $uri  = "https://github.com/$($Script:Config.Repository)/releases/download/v$Version/SpotlightSync.zip"
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('SpotlightSync-' + [guid]::NewGuid().ToString('N'))
    try {
        Initialize-Folder $temp
        $download = Invoke-WithRetry { Invoke-HttpGet -Uri $uri -MaxBytes $Script:Config.MaxPackageBytes -TimeoutSec $Script:Config.ImageTimeoutSec -AllowedHosts $Script:Config.UpdateHosts }
        $zip = Join-Path $temp 'SpotlightSync.zip'
        [IO.File]::WriteAllBytes($zip, $download.Bytes)
        Expand-Package -Path $zip -Destination $temp
        $package = Join-Path $temp 'SpotlightSync'
        $found = Get-ManifestVersion (Join-Path $package 'SpotlightSync.psd1')
        if ($found -ne $Version) { throw "The downloaded package is version $found, not $Version." }
        'Downloaded and verified SpotlightSync.zip'
        $code = Invoke-PackageInstaller -Entry (Join-Path $package 'spotlight.ps1')
        if ($code -ne 0) { throw "The installer of version $Version stopped with exit code $code." }
        "Installed $Version in $($Script:Config.AppDir)"
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}

function Test-UpdateDue {
    # A date in the future (clock changed) counts as due, otherwise checks could stop for good.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $LastCheck, [Parameter(Mandatory)][datetime] $Now)
    $last = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($LastCheck, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref] $last)) { return $true }
    $days = ($Now.Date - $last).TotalDays
    $days -lt 0 -or $days -ge $Script:Config.UpdateIntervalDays
}

function Save-UpdateState {
    # Under the run lock: another process may be saving its photos at the same time.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Change', Justification = 'Used in the locked block.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Change)
    $null = Invoke-WithMutex -Name $Script:Config.MutexName -ScriptBlock {
        $state = Read-SpotlightState
        foreach ($name in $Change.Keys) { $state.Update.$name = [string] $Change[$name] }
        Save-SpotlightState -State $state -Confirm:$false -WhatIf:$false
    }
}

function Invoke-SpotlightAutoUpdate {
    # Weekly, never on a metered network. Errors are only logged: they never fail the run.
    # The check is recorded first, so an unreachable GitHub is retried a week later, not at every unlock.
    [CmdletBinding()]
    param([datetime] $Now = (Get-Date))
    if ((Get-SpotlightUpdateMode) -ne 'Auto') { return }
    if (-not (Test-UpdateDue -LastCheck (Read-SpotlightState).Update.LastCheck -Now $Now)) { return }
    if (Get-NetworkBlockReason) { return }
    try {
        Save-UpdateState @{ LastCheck = $Now.ToString('yyyy-MM-dd') }
        $result = Update-Spotlight -Confirm:$false
        if ($result.Updated) { Save-UpdateState @{ Notice = $result.Latest } }
    } catch { Write-SpotlightLog "Automatic update failed: $($_.Exception.Message)" 'WARN' }
}

#endregion
#region Terminal output

function Get-UiTheme {
    # Colors follow no-color.org; Unicode symbols only in terminals known to render them.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [switch] $NoColor,
        [switch] $Quiet,
        [hashtable] $Environment = @{},
        [bool] $Redirected = $false
    )
    # Text symbols, not emoji: U+2714 and U+2716 fall back to a color emoji font, two cells wide.
    $unicode = [bool] ($Environment['WT_SESSION'] -or $Environment['TERM_PROGRAM'] -or $Environment['ConEmuANSI'] -eq 'ON')
    $symbols = if ($unicode) {
        @{ Applied = [string] [char] 0x2713; Skipped = [string] [char] 0x2022; DryRun = [string] [char] 0x25CB; Failed = [string] [char] 0x2717; Arrow = [string] [char] 0x203A; Dot = [string] [char] 0x00B7 }
    } else {
        @{ Applied = '+'; Skipped = '-'; DryRun = '~'; Failed = 'x'; Arrow = '>'; Dot = '-' }
    }
    @{
        Color       = -not ($NoColor -or $Redirected -or $Environment['NO_COLOR'] -or $Environment['TERM'] -eq 'dumb')
        Quiet       = [bool] $Quiet
        Interactive = -not ($Quiet -or $Redirected)
        Started     = $false
        Symbol      = $symbols
    }
}

function Get-TerminalEnvironment {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $snapshot = @{}
    foreach ($name in 'NO_COLOR', 'TERM', 'WT_SESSION', 'TERM_PROGRAM', 'ConEmuANSI') {
        $snapshot[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $snapshot
}

function Get-OutcomeColor {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Outcome)
    $colors = @{ Applied = 'Green'; Skipped = 'DarkGray'; DryRun = 'Cyan'; Failed = 'Red' }
    $colors[$Outcome]
}

function Write-UiLine {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Console colors on Windows PowerShell 5.1.')]
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]] $Text = @(), [AllowEmptyCollection()][string[]] $Color = @())
    if ($Script:Ui.Quiet) { return }
    for ($i = 0; $i -lt $Text.Count; $i++) {
        $part = @{ Object = $Text[$i]; NoNewline = $true }
        if ($Script:Ui.Color -and $i -lt $Color.Count -and $Color[$i]) { $part.ForegroundColor = $Color[$i] }
        Write-Host @part
    }
    Write-Host ''
}

function Write-UiRaw {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The pipeline carries the exit code.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)
    Write-Host $Text
}

function Write-UiError {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message, [string] $Hint = '')
    $previous = [Console]::ForegroundColor
    if ($Script:Ui.Color) { [Console]::ForegroundColor = 'Red' }
    try { [Console]::Error.WriteLine("error: $Message") } finally { [Console]::ForegroundColor = $previous }
    if ($Hint) { [Console]::Error.WriteLine("hint: $Hint") }
}

function Write-UiHeader {
    [CmdletBinding()]
    param([string] $Subtitle = '')
    $text = @('SpotlightSync', " $($Script:Config.Version)")
    $color = @('Cyan', 'DarkGray')
    if ($Subtitle) { $text += "  $($Script:Ui.Symbol.Dot)  $Subtitle"; $color += 'DarkGray' }
    Write-UiLine -Text $text -Color $color
    $Script:Ui.Started = $true
}

function Write-UiField {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name, [AllowEmptyString()][string] $Value, [string] $Color = '', [int] $Indent = 2, [int] $Width = 10)
    Write-UiLine -Text ((' ' * $Indent) + $Name.PadRight($Width)), $Value -Color 'DarkGray', $Color
}

function Write-UiResult {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    $color = Get-OutcomeColor $Result.Outcome
    $label = if ($Result.Surface -eq 'All') { 'All screens' } else { (Get-SurfaceDefinition $Result.Surface).Label }
    Write-UiLine -Text '  ', $Script:Ui.Symbol[$Result.Outcome], (' {0,-12} ' -f $label), $Result.Message -Color '', $color, '', ''
}

function Write-UiStep {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]] $Step = @(), [ValidateSet('Applied', 'Skipped', 'DryRun')][string] $Outcome = 'Applied')
    foreach ($line in $Step) { Write-UiLine -Text '  ', $Script:Ui.Symbol[$Outcome], " $line" -Color '', (Get-OutcomeColor $Outcome), '' }
}

function Format-Duration {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][timespan] $Elapsed)
    $Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + ' s'
}

function Format-Count {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int] $Count, [Parameter(Mandatory)][string] $Noun)
    if ($Count -eq 1) { return "1 $Noun" }
    "$Count ${Noun}s"
}

#endregion
#region Command-line parsing

function Get-CliCommand {
    # Accepted arguments per command: $null for none, '*' for anything.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        run = $null; next = $null; status = $null; mode = @('daily', 'respect'); update = @('auto', 'manual')
        install = $null; uninstall = $null; log = $null; guide = $null; version = $null; help = '*'
    }
}

function Get-CliFlagTable {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        'help' = 'Switch:Help'; 'h' = 'Switch:Help'; '?' = 'Switch:Help'; 'version' = 'Switch:Version'
        'dry-run' = 'Switch:DryRun'; 'n' = 'Switch:DryRun'
        'json' = 'Switch:Json'; 'quiet' = 'Switch:Quiet'; 'q' = 'Switch:Quiet'; 'verbose' = 'Switch:Verbose'
        'no-color' = 'Switch:NoColor'; 'purge' = 'Switch:Purge'
        'surface' = 'Value:Surface'; 's' = 'Value:Surface'; 'lines' = 'Value:Lines'
    }
}

function New-CliRequest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    [pscustomobject]@{
        Command = ''; Argument = ''; Surface = 'All'; Lines = '20'
        Help = $false; Version = $false; DryRun = $false; Json = $false; Quiet = $false; Verbose = $false; NoColor = $false; Purge = $false
        Error = ''
    }
}

function Get-CliSuggestion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Word, [Parameter(Mandatory)][string[]] $Candidate)
    if ($Word.Length -lt 2) { return '' }
    $match = @($Candidate | Where-Object { $_.StartsWith($Word.Substring(0, 2), [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
    if ($match.Count -eq 0) { return '' }
    " (did you mean '$($match[0])'?)"
}

function Read-CliWord {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)][AllowEmptyString()][string] $Word)
    if ($Request.Command) {
        if ($Request.Argument) { $Request.Error = "unexpected argument '$Word'"; return }
        $Request.Argument = $Word
        return
    }
    $commands = @((Get-CliCommand).Keys)
    $name = $Word.ToLowerInvariant()
    if ($commands -contains $name) { $Request.Command = $name; return }
    $Request.Error = "unknown command '$Word'" + (Get-CliSuggestion -Word $Word -Candidate $commands)
}

function Read-CliFlag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Request,
        [Parameter(Mandatory)][string] $Token,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.Queue[string]] $Queue
    )
    $name, $value = ($Token -replace '^(--?|/)', '').ToLowerInvariant() -split '=', 2
    $spec = (Get-CliFlagTable)[$name]
    if (-not $spec) { $Request.Error = "unknown option '$Token'"; return }
    $kind, $target = $spec -split ':', 2
    if ($kind -eq 'Switch') { $Request.$target = $true; return }
    if ($null -eq $value) {
        if ($Queue.Count -eq 0) { $Request.Error = "option '$Token' needs a value"; return }
        $value = $Queue.Dequeue()
    }
    $Request.$target = $value
}

function Test-CliRequest {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Request)
    $surface = @('Lock', 'Desktop', 'All') -eq $Request.Surface
    if (-not $surface) { return "invalid surface '$($Request.Surface)' (use lock, desktop or all)" }
    $Request.Surface = [string] $surface[0]
    $lines = 0
    if (-not [int]::TryParse($Request.Lines, [ref] $lines) -or $lines -lt 1) { return "invalid line count '$($Request.Lines)' (use a positive number)" }
    $accepted = (Get-CliCommand)[$Request.Command]
    if (-not $Request.Argument -or $accepted -eq '*') { return '' }
    if ($null -eq $accepted) { return "'$($Request.Command)' takes no argument (got '$($Request.Argument)')" }
    if ($accepted -notcontains $Request.Argument) { return "invalid value '$($Request.Argument)' for '$($Request.Command)' (use $($accepted -join ' or '))" }
    $Request.Argument = $Request.Argument.ToLowerInvariant()
    ''
}

function ConvertFrom-CliArgument {
    # Parsing continues after the first error so that --help anywhere still wins.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][string[]] $Arguments = @())
    $request = New-CliRequest
    $queue = New-Object 'Collections.Generic.Queue[string]'
    foreach ($argument in $Arguments) { $queue.Enqueue($argument) }
    $firstError = ''
    while ($queue.Count -gt 0) {
        $token = $queue.Dequeue()
        if ($token -match '^(--?|/)[^-/]') { Read-CliFlag -Request $request -Token $token -Queue $queue } else { Read-CliWord -Request $request -Word $token }
        if ($request.Error -and -not $firstError) { $firstError = $request.Error }
    }
    $request.Error = $firstError
    if (-not $request.Command) { $request.Command = 'run' }
    if ($request.Help -or $request.Version) {
        $request.Command = if ($request.Help) { 'help' } else { 'version' }
        $request.Argument = ''
        $request.Error = ''
    }
    if (-not $request.Error) { $request.Error = Test-CliRequest $request }
    $request
}

function Get-CliHelpText {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    @'
Daily Windows Spotlight photos on your lock screen and desktop.

Usage
  spotlight [command] [options]

Commands
  run                       Apply today's photos if not done yet (default)
  next                      Get a new photo now
  status                    Show the mode, updates, scheduled task and each screen's photo
  mode [daily|respect]      Show or set what happens to a picture you pick in Settings
  update [auto|manual]      Install the latest release now, or turn weekly updates on or off
  install                   Install for the current user
  uninstall                 Remove the scheduled task and the command (photos are kept)
  log                       Show the latest log entries
  guide                     Open the user guide
  version                   Show version information
  help                      Show this help

Options
  -s, --surface <screen>    lock, desktop or all (default)
  -n, --dry-run             Show what would happen without changing anything
      --json                Machine-readable output (status, version)
      --lines <n>           Number of log entries to show (default: 20)
      --purge               With uninstall: also delete settings, state and log
  -q, --quiet               Print errors only
      --verbose             Print every step
      --no-color            Disable colors
  -h, --help                Show this help

Examples
  spotlight next --surface desktop
  spotlight status --json
  spotlight mode respect
  spotlight update manual

Exit codes
  0 success or nothing to do, 1 failure on a screen, 2 usage error, 3 unsupported environment
'@ -split "`r?`n"
}

#endregion
#region Command handlers

function Get-ExitCode {
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowEmptyCollection()][object[]] $Result = @())
    if (@($Result | Where-Object { $_.Outcome -eq 'Failed' }).Count -gt 0) { return 1 }
    0
}

function Write-UiResultBlock {
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowEmptyCollection()][object[]] $Result = @(), [Parameter(Mandatory)][timespan] $Elapsed)
    foreach ($item in $Result) { Write-UiResult $item }
    $code = Get-ExitCode $Result
    Write-UiLine
    if ($code -ne 0) {
        Write-UiError 'At least one screen failed.' -Hint "Run 'spotlight log' for details."
        return $code
    }
    Write-UiLine -Text "Done in $(Format-Duration $Elapsed)." -Color 'DarkGray'
    $code
}

function Invoke-CliRun {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $next = $Request.Command -eq 'next'
    $subtitle = if ($Request.DryRun) { 'dry run, nothing will change' } elseif ($next) { 'new photo' } else { "today's photo" }
    Write-UiHeader $subtitle
    Write-UiLine
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $results = @(Invoke-Spotlight -Surface $Request.Surface -Force:$next -WhatIf:$Request.DryRun)
    $code = Write-UiResultBlock -Result $results -Elapsed $watch.Elapsed
    # After the run and outside its lock: the new version's installer takes that lock for its first run.
    if (-not $next -and -not $Request.DryRun) { Invoke-SpotlightAutoUpdate }
    $code
}

function Write-UiSurfaceStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Surface)
    $state, $color = if ($Surface.Paused) { "Paused: $($Surface.Paused)", 'Yellow' } else { 'Active', 'Green' }
    Write-UiLine
    Write-UiLine -Text "  $($Surface.Label)" -Color 'White'
    Write-UiField 'Photo' $Surface.Photo -Indent 4
    Write-UiField 'Applied' $Surface.Applied -Indent 4
    Write-UiField 'State' $state -Color $color -Indent 4
    Write-UiField 'Seen' (Format-Count $Surface.Seen 'photo') -Indent 4
    Write-UiField 'Folder' $Surface.Folder -Indent 4
}

function Invoke-CliStatus {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $status = Get-SpotlightStatus
    if ($Request.Json) { Write-UiRaw ($status | ConvertTo-Json -Depth 5); return 0 }
    $task, $taskColor = if ($status.Task.Installed) { "$($status.Task.State), next run $($status.Task.NextRun)", '' } else { "Not installed (run 'spotlight install')", 'Yellow' }
    $path, $pathColor = if ($status.OnPath) { "'spotlight' is on your PATH", '' } else { "Not on your PATH (run 'spotlight install')", 'Yellow' }
    Write-UiHeader 'status'
    Write-UiLine
    Write-UiField 'Mode' (Get-ModeDescription $status.Mode -Short)
    Write-UiField 'Updates' (Format-UpdateStatus $status.Update)
    Write-UiField 'Task' $task -Color $taskColor
    Write-UiField 'Command' $path -Color $pathColor
    foreach ($surface in $status.Surfaces) { Write-UiSurfaceStatus $surface }
    0
}

function Get-ModeDescription {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Daily', 'Respect')][string] $Mode, [switch] $Short)
    $text = @{
        Daily = @('New photo every day', 'A picture picked in Settings stays until the next day, when a new photo replaces it. Group policies and energy saver are still honored.')
        Respect = @('Respect your choice', 'When you pick another picture, a slideshow or a color in Settings, SpotlightSync pauses on that screen until ''spotlight next''.')
    }
    if ($Short) { return $text[$Mode][0] }
    $text[$Mode][1]
}

function Invoke-CliMode {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    if ($Request.Argument) {
        $mode = (Get-Culture).TextInfo.ToTitleCase($Request.Argument)
        Set-SpotlightMode -Mode $mode -WhatIf:$Request.DryRun
    }
    $current = Get-SpotlightMode
    $other = if ($current -eq 'Respect') { 'daily' } else { 'respect' }
    Write-UiHeader 'mode'
    Write-UiLine
    Write-UiField 'Mode' (Get-ModeDescription $current -Short) -Color 'Cyan'
    Write-UiLine -Text '  ', (Get-ModeDescription $current) -Color '', ''
    Write-UiLine
    Write-UiLine -Text "  Switch with 'spotlight mode $other'." -Color 'DarkGray'
    0
}

function Get-UpdateModeDescription {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Auto', 'Manual')][string] $Mode, [switch] $Short)
    $text = @{
        Auto   = @('Automatic', 'Once a week, SpotlightSync checks GitHub and installs a newer release in the background.')
        Manual = @('Manual', "Nothing is checked. Run 'spotlight update' to install the latest release.")
    }
    if ($Short) { return $text[$Mode][0] }
    $text[$Mode][1]
}

function Format-UpdateStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Update)
    $text = Get-UpdateModeDescription $Update.Mode -Short
    if ($Update.Mode -ne 'Auto') { return $text }
    if ($Update.LastCheck) { return "$text, last check $($Update.LastCheck)" }
    "$text, not checked yet"
}

function Invoke-CliUpdateMode {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $mode = (Get-Culture).TextInfo.ToTitleCase($Request.Argument)
    Set-SpotlightUpdateMode -Mode $mode -WhatIf:$Request.DryRun
    $current = Get-SpotlightUpdateMode
    $other = if ($current -eq 'Auto') { 'manual' } else { 'auto' }
    Write-UiHeader 'update'
    Write-UiLine
    Write-UiField 'Updates' (Get-UpdateModeDescription $current -Short) -Color 'Cyan'
    Write-UiLine -Text '  ', (Get-UpdateModeDescription $current) -Color '', ''
    Write-UiLine
    Write-UiLine -Text "  Switch with 'spotlight update $other'." -Color 'DarkGray'
    0
}

function Invoke-CliUpdate {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    if ($Request.Argument) { return Invoke-CliUpdateMode $Request }
    Write-UiHeader 'update'
    Write-UiLine
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-UiLine -Text "  Checking github.com/$($Script:Config.Repository)..." -Color 'DarkGray'
    $latest = Get-LatestVersion
    $updated = $latest -gt [version] $Script:Config.Version -and -not $Request.DryRun
    if ($latest -le [version] $Script:Config.Version) { Write-UiStep "Up to date: $($Script:Config.Version) is the latest release" }
    elseif ($Request.DryRun) { Write-UiStep "Would update to $latest" -Outcome DryRun }
    else {
        Write-UiStep "Version $latest available"
        Write-SpotlightLog "Updating to $latest."
        Install-SpotlightUpdate -Version $latest | ForEach-Object { Write-UiStep $_ }
    }
    Write-UiLine
    Write-UiLine -Text "Done in $(Format-Duration $watch.Elapsed)." -Color 'DarkGray'
    if ($updated) { Write-UiLine -Text "What's new: https://github.com/$($Script:Config.Repository)/releases" -Color 'Cyan' }
    0
}

function Write-UiUpdateNotice {
    # Shown once, by the first interactive command of the new version. A notice newer than this
    # process comes from an update it just installed: it waits for the next command.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Request)
    if ($Request.Json -or -not $Script:Ui.Interactive) { return }
    try {
        $notice = (Read-SpotlightState).Update.Notice
        if (-not $notice) { return }
        $noticed = $notice -as [version]
        $current = [version] $Script:Config.Version
        if ($noticed -gt $current) { return }
        if ($noticed -eq $current) {
            Write-UiLine
            Write-UiLine -Text "Updated to $notice. What's new: https://github.com/$($Script:Config.Repository)/releases" -Color 'Green'
        }
        Save-UpdateState @{ Notice = '' }
    } catch { Write-SpotlightLog "Update notice skipped: $($_.Exception.Message)" 'WARN' }
}

function Invoke-CliInstall {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    Write-UiHeader 'install'
    Write-UiLine
    Write-UiStep @(Install-Spotlight -WhatIf:$Request.DryRun)
    if ($Request.DryRun) { return 0 }
    Write-UiLine
    Write-UiLine -Text '  First run' -Color 'White'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $code = Write-UiResultBlock -Result @(Invoke-Spotlight) -Elapsed $watch.Elapsed
    Write-UiLine -Text "Open a new terminal and type 'spotlight help' to get started." -Color 'Cyan'
    $code
}

function Invoke-CliUninstall {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    Write-UiHeader 'uninstall'
    Write-UiLine
    Write-UiStep @(Uninstall-Spotlight -Purge:$Request.Purge -WhatIf:$Request.DryRun)
    0
}

function Get-LogLineColor {
    [CmdletBinding()]
    [OutputType([string[]], [Array])]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Level)
    $levelColor = @{ INFO = 'DarkGray'; WARN = 'Yellow'; ERROR = 'Red' }[$Level.Trim()]
    'DarkGray', $levelColor, ''
}

function Invoke-CliLog {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $lines = @(Get-SpotlightLogTail -Count ([int] $Request.Lines))
    if ($lines.Count -eq 0) { Write-UiLine -Text "No log yet ($($Script:Config.LogFile))." -Color 'DarkGray'; return 0 }
    foreach ($line in $lines) {
        if ($line -match '^(\S+) (INFO |WARN |ERROR)(.*)$') {
            Write-UiLine -Text "$($Matches[1]) ", $Matches[2], $Matches[3] -Color (Get-LogLineColor $Matches[2])
        } else { Write-UiLine -Text $line }
    }
    0
}

function Invoke-CliGuide {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $guide = Get-GuidePath
    if (-not $guide) { Write-UiError 'User guide not found.' -Hint "Reinstall with 'spotlight install'."; return 1 }
    if (-not $Request.DryRun) { Open-Document -Path $guide }
    Write-UiLine -Text "Guide: $guide"
    0
}

function Get-VersionInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    [pscustomobject]@{
        name       = 'SpotlightSync'
        version    = $Script:Config.Version
        windows    = Get-OsVersion
        powershell = $PSVersionTable.PSVersion.ToString()
    }
}

function Invoke-CliVersion {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $info = Get-VersionInfo
    if ($Request.Json) { Write-UiRaw ($info | ConvertTo-Json); return 0 }
    Write-UiLine -Text "SpotlightSync $($info.version)", " (Windows $($info.windows), Windows PowerShell $($info.powershell))" -Color 'Cyan', 'DarkGray'
    0
}

function Invoke-CliHelp {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request', Justification = 'Common handler signature.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    Write-UiHeader
    # What you type is in Cyan, as in the other calls to action. Headings stay uncolored.
    $typed = @('Usage', 'Commands', 'Options', 'Examples')
    $section = ''
    foreach ($line in Get-CliHelpText) {
        if ($line -cmatch '^[A-Z][a-z ]*$') { $section = $line }
        if ($typed -contains $section -and $line -match '^(\s+\S.*?)(\s{2,}\S.*)?$') { Write-UiLine -Text $Matches[1], ([string] $Matches[2]) -Color 'Cyan', '' }
        else { Write-UiLine -Text $line }
    }
    0
}

#endregion
#region Public commands

function Invoke-Spotlight {
    <#
    .SYNOPSIS
        Applies the Spotlight photo of the day to the lock screen, the desktop, or both.
    .PARAMETER Surface
        Lock, Desktop or All (default).
    .PARAMETER Force
        Get a new photo even if today's photo is already applied or another picture was picked in Settings.
    .OUTPUTS
        SpotlightSync.Result: Surface, Outcome (Applied, Skipped, DryRun, Failed), Message, Path.
    .EXAMPLE
        Invoke-Spotlight -Surface Desktop -Force
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Delegated to the functions that change the system.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Used in the locked block.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType('SpotlightSync.Result')]
    param(
        [ValidateSet('Lock', 'Desktop', 'All')][string] $Surface = 'All',
        [switch] $Force
    )
    Initialize-Folder $Script:Config.AppDir
    Set-SecureTransport
    $daily = -not (Read-SpotlightSetting).RespectUserChoice
    $run = {
        Clear-OrphanFile -Confirm:$false -WhatIf:$WhatIfPreference
        if (-not $WhatIfPreference) { Initialize-Folder @('Lock', 'Desktop' | ForEach-Object { Get-SurfaceFolder $_ }) }
        $state = Read-SpotlightState
        $today = (Get-Date).ToString('yyyy-MM-dd')
        foreach ($name in Resolve-SurfaceList $Surface) {
            Invoke-SpotlightSurface -Surface $name -State $state -Today $today -Force:$Force -Daily:$daily -WhatIf:$WhatIfPreference
        }
    }
    $busy = New-SurfaceResult -Surface All -Outcome Skipped -Message 'Another run is in progress; nothing done.'
    $results = Invoke-WithMutex -Name $Script:Config.MutexName -ScriptBlock $run -OnBusy $busy
    if ([object]::ReferenceEquals($results, $busy)) { Write-SpotlightLog $busy.Message 'WARN' }
    $results
}

function Get-SpotlightStatus {
    <#
    .SYNOPSIS
        Shows the mode, the scheduled task and, for each screen, the last photo and why it may be paused.
    .EXAMPLE
        (Get-SpotlightStatus).Surfaces | Format-Table
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $state = Read-SpotlightState
    $task  = Get-ScheduledTask -TaskName $Script:Config.TaskName -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Version  = $Script:Config.Version
        Mode     = Get-SpotlightMode
        Update   = [pscustomobject]@{ Mode = Get-SpotlightUpdateMode; LastCheck = $state.Update.LastCheck }
        Task     = Get-TaskStatus $task
        OnPath   = Test-PathEntry (Get-UserPathValue) $Script:Config.BinDir
        Surfaces = @('Lock', 'Desktop' | ForEach-Object { Get-SurfaceStatus -Surface $_ -SurfaceState $state[$_] })
    }
}

function Get-TaskStatus {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()] $Task)
    if (-not $Task) { return [pscustomobject]@{ Installed = $false; State = ''; NextRun = '' } }
    $next = (Get-ScheduledTaskInfo -TaskName $Task.TaskName -TaskPath $Task.TaskPath).NextRunTime
    [pscustomobject]@{ Installed = $true; State = [string] $Task.State; NextRun = if ($next) { $next.ToString('yyyy-MM-dd HH:mm') } else { '' } }
}

function Get-SurfaceStatus {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('Lock', 'Desktop')][string] $Surface, [Parameter(Mandatory)] $SurfaceState)
    $paused = Get-BlockReason -Surface $Surface
    if (-not $paused) {
        $paused = Get-UserOverrideReason -Surface $Surface -SurfaceState $SurfaceState
        if ($paused -and (Get-SpotlightMode) -eq 'Daily') { $paused = "$paused, until the next daily photo" }
    }
    [pscustomobject]@{
        Surface = $Surface
        Label   = (Get-SurfaceDefinition $Surface).Label
        Photo   = if ($SurfaceState.LastFile) { Split-Path $SurfaceState.LastFile -Leaf } else { '(none yet)' }
        Applied = $SurfaceState.LastAppliedDate
        Paused  = [string] $paused
        Seen    = @($SurfaceState.History).Count
        Folder  = Get-SurfaceFolder $Surface
    }
}

function Initialize-SpotlightSetting {
    # Only settings never chosen get a default, so an upgrade keeps the user's choices.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    $saved = @((Read-SpotlightSetting).Saved)
    if ($saved -notcontains 'RespectUserChoice' -and $PSCmdlet.ShouldProcess($Script:Config.SettingsFile, 'Set mode to Daily')) {
        Set-SpotlightMode -Mode Daily -Confirm:$false
        "Mode set to daily (change it with 'spotlight mode respect')"
    }
    if ($saved -notcontains 'AutoUpdate' -and $PSCmdlet.ShouldProcess($Script:Config.SettingsFile, 'Turn on automatic updates')) {
        Set-SpotlightUpdateMode -Mode Auto -Confirm:$false
        "Automatic updates on (turn off with 'spotlight update manual')"
    }
}

function Install-Spotlight {
    <#
    .SYNOPSIS
        Installs or upgrades SpotlightSync for the current user. No administrator rights needed.
    .DESCRIPTION
        Copies the package to %LOCALAPPDATA%\SpotlightSync, adds the 'spotlight' command to the user PATH,
        registers the scheduled task and saves the guide next to the photos. A first install sets the mode
        to Daily and turns on automatic updates; an upgrade keeps the choices already made.
    .EXAMPLE
        Install-Spotlight -WhatIf
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()
    Initialize-Folder $Script:Config.AppDir
    Copy-SpotlightPackage -Source $Script:ModuleRoot -Destination $Script:Config.AppDir
    Initialize-SpotlightSetting
    Initialize-Folder @('Lock', 'Desktop' | ForEach-Object { Get-SurfaceFolder $_ })
    Add-SpotlightToPath
    Register-SpotlightTask
    Publish-SpotlightGuide
    if (-not $WhatIfPreference) { Write-SpotlightLog "SpotlightSync $($Script:Config.Version) installed." }
}

function Uninstall-Spotlight {
    <#
    .SYNOPSIS
        Removes the scheduled task and the PATH entry. Photos are kept.
    .PARAMETER Purge
        Also delete %LOCALAPPDATA%\SpotlightSync (settings, state and log).
    .EXAMPLE
        Uninstall-Spotlight -Purge
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([switch] $Purge)
    Remove-ScheduledTaskIfPresent -TaskName $Script:Config.TaskName
    Remove-SpotlightFromPath
    if ($Purge -and (Test-Path -LiteralPath $Script:Config.AppDir) -and $PSCmdlet.ShouldProcess($Script:Config.AppDir, 'Delete the app folder')) {
        Remove-FolderDeferred -Path $Script:Config.AppDir -Confirm:$false
        "App folder deleted in a few seconds ($($Script:Config.AppDir))"
    }
    "Photos kept in $($Script:Config.PictureRoot)"
}

function Get-SpotlightMode {
    <#
    .SYNOPSIS
        Returns Daily or Respect. Without a saved setting, Respect.
    .EXAMPLE
        Get-SpotlightMode
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ((Read-SpotlightSetting).RespectUserChoice) { return 'Respect' }
    'Daily'
}

function Set-SpotlightMode {
    <#
    .SYNOPSIS
        Sets what happens when another wallpaper is picked in Settings.
    .PARAMETER Mode
        Daily: that picture stays until the next day's photo replaces it.
        Respect: SpotlightSync pauses on that screen until 'spotlight next'.
    .EXAMPLE
        Set-SpotlightMode -Mode Respect
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][ValidateSet('Daily', 'Respect')][string] $Mode)
    if (-not $PSCmdlet.ShouldProcess($Script:Config.SettingsFile, "Set mode to $Mode")) { return }
    Save-SettingValue -Name RespectUserChoice -Value ($Mode -eq 'Respect')
    Write-SpotlightLog "Mode set to $Mode."
}

function Get-SpotlightUpdateMode {
    <#
    .SYNOPSIS
        Returns Auto or Manual. Without a saved setting, Manual.
    .EXAMPLE
        Get-SpotlightUpdateMode
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ((Read-SpotlightSetting).AutoUpdate) { return 'Auto' }
    'Manual'
}

function Set-SpotlightUpdateMode {
    <#
    .SYNOPSIS
        Turns automatic updates on or off.
    .PARAMETER Mode
        Auto: once a week, SpotlightSync checks GitHub and installs a newer release in the background.
        Manual: nothing is checked until 'spotlight update' or Update-Spotlight.
    .EXAMPLE
        Set-SpotlightUpdateMode -Mode Manual
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][ValidateSet('Auto', 'Manual')][string] $Mode)
    if (-not $PSCmdlet.ShouldProcess($Script:Config.SettingsFile, "Set updates to $Mode")) { return }
    Save-SettingValue -Name AutoUpdate -Value ($Mode -eq 'Auto')
    Write-SpotlightLog "Updates set to $Mode."
}

function Update-Spotlight {
    <#
    .SYNOPSIS
        Installs the latest SpotlightSync release from GitHub when it is newer than this one.
    .OUTPUTS
        Current and Latest versions, and Updated ($true once the new version is installed).
    .EXAMPLE
        Update-Spotlight -WhatIf
    .LINK
        https://github.com/nebu0/SpotlightSync/releases
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param()
    $current = [version] $Script:Config.Version
    $latest  = Get-LatestVersion
    $result  = [pscustomobject]@{ Current = $current; Latest = $latest; Updated = $false }
    if ($latest -le $current -or -not $PSCmdlet.ShouldProcess($Script:Config.AppDir, "Update to $latest")) { return $result }
    Write-SpotlightLog "Updating to $latest."
    $null = Install-SpotlightUpdate -Version $latest
    $result.Updated = $true
    $result
}

function Invoke-SpotlightCli {
    <#
    .SYNOPSIS
        Command-line front end behind the 'spotlight' command. Returns the exit code.
    .EXAMPLE
        Invoke-SpotlightCli -Arguments 'status', '--json'
    .LINK
        https://github.com/nebu0/SpotlightSync
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowEmptyCollection()][string[]] $Arguments = @())
    $request = ConvertFrom-CliArgument $Arguments
    $Script:Ui = Get-UiTheme -NoColor:$request.NoColor -Quiet:$request.Quiet -Environment (Get-TerminalEnvironment) -Redirected ([Console]::IsOutputRedirected)
    if ($request.Error) {
        Write-UiError $request.Error -Hint "Run 'spotlight help' for usage."
        return 2
    }
    $handler = @{
        run = 'Invoke-CliRun'; next = 'Invoke-CliRun'; status = 'Invoke-CliStatus'; mode = 'Invoke-CliMode'
        update = 'Invoke-CliUpdate'; install = 'Invoke-CliInstall'; uninstall = 'Invoke-CliUninstall'
        log = 'Invoke-CliLog'; guide = 'Invoke-CliGuide'; version = 'Invoke-CliVersion'; help = 'Invoke-CliHelp'
    }[$request.Command]
    try { $code = [int] (& $handler -Request $request -Verbose:$request.Verbose) }
    catch {
        Write-SpotlightLog "Command '$($request.Command)' failed: $($_.Exception.Message)" 'ERROR'
        # Like the footer of a finished command, the error sits below a blank line.
        if ($Script:Ui.Started) { Write-UiLine }
        Write-UiError $_.Exception.Message -Hint "Run 'spotlight log' for details."
        $code = 1
    }
    Write-UiUpdateNotice -Request $request
    $code
}

#endregion

# The module object reports version 0.0 while loading, so read it from the manifest.
$Script:ModuleRoot = $PSScriptRoot
$Script:Config  = Get-SpotlightConfig -Version (Get-ManifestVersion (Join-Path $PSScriptRoot 'SpotlightSync.psd1'))
$Script:Runtime = @{ DisplaySize = $null; AsTaskOp = $null; AsTaskAction = $null }
$Script:Ui      = Get-UiTheme -NoColor

Export-ModuleMember -Function 'Invoke-SpotlightCli', 'Invoke-Spotlight', 'Get-SpotlightStatus', 'Install-Spotlight',
    'Uninstall-Spotlight', 'Get-SpotlightMode', 'Set-SpotlightMode', 'Update-Spotlight', 'Get-SpotlightUpdateMode',
    'Set-SpotlightUpdateMode'
