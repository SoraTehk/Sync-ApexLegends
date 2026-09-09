<#
.SYNOPSIS
    Deploys this repo's Apex Legends configuration to the right places on this machine.

.DESCRIPTION
    The script never changes anything on its own. It first reports everything it
    found - the source files, the Saved Games folder, every Apex Legends install
    it can locate, and the current Steam launch options - and then offers a menu:

        [1] Override settings      local\ + profile\ -> Saved Games
        [2] Install autoexec.cfg   -> <game root>\cfg\
        [3] Launch options         clipboard + written into Steam
        [4] Apply all

    Anything it replaces is copied first into backups\<timestamp>\ inside this
    folder, together with a MANIFEST.txt recording where each file came from.

.PARAMETER Action
    Run one menu entry without prompting (settings | autoexec | launch | all).
    Needed when stdin is redirected, since the menu cannot be shown there.

.PARAMETER Force
    Write the Steam launch options even while Steam is running. Steam rewrites
    localconfig.vdf from memory when it exits, so the change is normally lost.

.PARAMETER DryRun
    Report and offer the menu, but describe the writes instead of performing them.

.EXAMPLE
    .\install.ps1
.EXAMPLE
    .\install.ps1 -Action all
#>
[CmdletBinding()]
param(
    [ValidateSet('settings', 'autoexec', 'launch', 'all')]
    [string]$Action,

    [switch]$Force,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$AppId      = '1172470'
$RepoRoot   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$SavedGames = Join-Path $env:USERPROFILE 'Saved Games\Respawn\Apex'
$Stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
$BackupRoot = Join-Path $RepoRoot "backups\$Stamp"

$Script:Selected = $null

#region output helpers ---------------------------------------------------------
function Write-Step { param([string]$m) Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok   { param([string]$m) Write-Host "    [ok]   $m" -ForegroundColor Green }
function Write-Info { param([string]$m) Write-Host "    [info] $m" -ForegroundColor Gray }
function Write-Warn { param([string]$m) Write-Host "    [warn] $m" -ForegroundColor Yellow }
function Write-Fail { param([string]$m) Write-Host "    [fail] $m" -ForegroundColor Red }

# Reads a line from the console, or from redirected stdin. Returns 'q' at EOF so
# a non-interactive run quits cleanly instead of looping or throwing.
function Read-Choice {
    param([string]$Prompt)
    Write-Host $Prompt -NoNewline -ForegroundColor White
    try { $line = [Console]::In.ReadLine() } catch { $line = $null }
    if ($null -eq $line) { Write-Host ''; return 'q' }
    Write-Host ''
    return $line.Trim().ToLowerInvariant()
}

function Get-FileCount {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue).Count
}
#endregion

#region backups ----------------------------------------------------------------
# The backup folder is created lazily, so a run that replaces nothing (or a dry
# run) leaves no empty directory behind.
function Get-BackupRoot {
    if (-not (Test-Path -LiteralPath $BackupRoot)) {
        New-Item -ItemType Directory -Path $BackupRoot -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $BackupRoot 'MANIFEST.txt') -Encoding UTF8 -Value @(
            "Apex Legends config installer - backup taken $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
            'Restore by copying each entry back to the location on the right.',
            '',
            'in this folder  <-  original location',
            '----------------------------------------------------------------------'
        )
    }
    return $BackupRoot
}

# $Slot is the path the item gets inside backups\<timestamp>\.
function Backup-Item {
    param([string]$Path, [string]$Slot)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if ($DryRun) { Write-Info "would back up -> backups\$Stamp\$Slot"; return }

    $dest   = Join-Path (Get-BackupRoot) $Slot
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

    Copy-Item -LiteralPath $Path -Destination $dest -Recurse -Force
    Add-Content -LiteralPath (Join-Path $BackupRoot 'MANIFEST.txt') -Encoding UTF8 -Value "$Slot  <-  $Path"
    Write-Info "backed up -> backups\$Stamp\$Slot"
}
#endregion

#region Steam ------------------------------------------------------------------
function Get-SteamPath {
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        if (-not (Test-Path $key)) { continue }
        $props = Get-ItemProperty -Path $key
        foreach ($name in 'SteamPath', 'InstallPath') {
            $prop = $props.PSObject.Properties[$name]
            if ($prop -and $prop.Value) {
                # HKCU stores the path with forward slashes.
                $path = ([string]$prop.Value -replace '/', '\').TrimEnd('\')
                if (Test-Path -LiteralPath $path) { return $path }
            }
        }
    }
    return $null
}

function Get-SteamLibraries {
    param([string]$SteamPath)
    # libraryfolders.vdf first: it spells the paths the way they are on disk,
    # while the registry value is lower-cased.
    $libs = @()
    $vdf  = Join-Path $SteamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
            $libs += ($m.Groups[1].Value -replace '\\\\', '\')
        }
    }
    $libs += $SteamPath

    $seen = @{}
    $out  = @()
    foreach ($lib in $libs) {
        if (-not $lib) { continue }
        $trimmed = $lib.TrimEnd('\')
        $key     = $trimmed.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        if (-not (Test-Path -LiteralPath $trimmed)) { continue }
        $seen[$key] = $true
        $out += $trimmed
    }
    return @($out)
}
#endregion

#region EA App -----------------------------------------------------------------
function Get-EAPaths {
    $found = @()

    # The EA/Origin installer records the game root here.
    foreach ($key in 'HKLM:\SOFTWARE\Respawn\Apex', 'HKLM:\SOFTWARE\WOW6432Node\Respawn\Apex') {
        if (-not (Test-Path $key)) { continue }
        $props = Get-ItemProperty -Path $key
        foreach ($name in 'Install Dir', 'InstallDir', 'InstallLocation') {
            $prop = $props.PSObject.Properties[$name]
            if ($prop -and $prop.Value -and (Test-Path -LiteralPath $prop.Value)) {
                $found += ([string]$prop.Value).TrimEnd('\')
            }
        }
    }

    # Uninstall entries (EA Desktop registers the game there).
    $uninstall = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($entry in (Get-ItemProperty -Path $uninstall -ErrorAction SilentlyContinue)) {
        $name = $entry.PSObject.Properties['DisplayName']
        if (-not $name -or [string]$name.Value -notlike '*Apex Legends*') { continue }
        $loc = $entry.PSObject.Properties['InstallLocation']
        if ($loc -and $loc.Value -and (Test-Path -LiteralPath $loc.Value)) {
            $found += ([string]$loc.Value).TrimEnd('\')
        }
    }

    # Default install locations, on every fixed drive.
    $suffixes = @(
        'Program Files\EA Games\Apex Legends',
        'Program Files (x86)\EA Games\Apex Legends',
        'Program Files (x86)\Origin Games\Apex',
        'EA Games\Apex Legends',
        'Origin Games\Apex'
    )
    foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        foreach ($suffix in $suffixes) {
            $candidate = Join-Path $drive.Root $suffix
            if (Test-Path -LiteralPath $candidate) { $found += $candidate.TrimEnd('\') }
        }
    }
    return @($found)
}
#endregion

#region discovery --------------------------------------------------------------
function New-Install {
    param([string]$Source, [string]$Path)
    [pscustomobject]@{
        Source  = $Source
        Path    = $Path
        HasExe  = @(Get-ChildItem -LiteralPath $Path -Filter 'r5apex*.exe' -ErrorAction SilentlyContinue).Count -gt 0
        CfgFile = Join-Path $Path 'cfg\autoexec.cfg'
    }
}

function Get-ApexInstalls {
    param([string]$SteamPath)
    $found = @()

    if ($SteamPath) {
        foreach ($lib in (Get-SteamLibraries -SteamPath $SteamPath)) {
            $dir      = $null
            $manifest = Join-Path $lib "steamapps\appmanifest_$AppId.acf"
            if (Test-Path -LiteralPath $manifest) {
                $m = [regex]::Match((Get-Content -LiteralPath $manifest -Raw), '"installdir"\s+"([^"]+)"')
                if ($m.Success) { $dir = Join-Path $lib ('steamapps\common\' + $m.Groups[1].Value) }
            }
            if (-not $dir -or -not (Test-Path -LiteralPath $dir)) {
                $dir = Join-Path $lib 'steamapps\common\Apex Legends'
            }
            if (Test-Path -LiteralPath $dir) { $found += New-Install -Source 'Steam' -Path $dir.TrimEnd('\') }
        }
    }

    foreach ($dir in (Get-EAPaths)) { $found += New-Install -Source 'EA App' -Path $dir }

    $seen = @{}
    $out  = @()
    foreach ($install in $found) {
        $key = $install.Path.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $out += $install
    }
    # Best candidate first: a real executable beats an empty folder, Steam beats EA.
    return @($out | Sort-Object @{ Expression = { -[int][bool]$_.HasExe } }, @{ Expression = { if ($_.Source -eq 'Steam') { 0 } else { 1 } } })
}
#endregion

#region VDF --------------------------------------------------------------------
# Returns an object with Start/End (the indexes of the matching braces) for
# every occurrence of "<Key>" that is followed by a block.
function Get-VdfBlocks {
    param([string]$Text, [string]$Key)
    $result = @()
    foreach ($m in [regex]::Matches($Text, '"' + [regex]::Escape($Key) + '"\s*\{')) {
        $start = $Text.IndexOf('{', $m.Index)
        if ($start -lt 0) { continue }
        $depth = 0
        $i = $start
        for (; $i -lt $Text.Length; $i++) {
            if     ($Text[$i] -eq '{') { $depth++ }
            elseif ($Text[$i] -eq '}') { $depth--; if ($depth -eq 0) { break } }
        }
        if ($depth -eq 0) {
            $result += [pscustomobject]@{ Start = $start; End = $i }
        }
    }
    return @($result)
}

function ConvertTo-VdfString {
    param([string]$Value)
    ($Value -replace '\\', '\\') -replace '"', '\"'
}

# Current is $null when the account has no entry for Apex at all, '' when it has
# one without launch options, otherwise the options currently set.
function Get-SteamAccounts {
    param([string]$SteamPath)
    $userdata = Join-Path $SteamPath 'userdata'
    if (-not (Test-Path -LiteralPath $userdata)) { return @() }

    $out = @()
    $dirs = @(Get-ChildItem -LiteralPath $userdata -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^\d+$' -and $_.Name -ne '0' })
    foreach ($user in $dirs) {
        $config = Join-Path $user.FullName 'config\localconfig.vdf'
        if (-not (Test-Path -LiteralPath $config)) { continue }

        $text    = [IO.File]::ReadAllText($config)
        $current = $null
        foreach ($range in (Get-VdfBlocks -Text $text -Key $AppId)) {
            $body = $text.Substring($range.Start, $range.End - $range.Start + 1)
            if ($body -match '"(LaunchOptions|LastPlayed|Playtime)"') {
                if ($body -match '"LaunchOptions"\s*"([^"]*)"') { $current = $Matches[1] } else { $current = '' }
                break
            }
        }
        $out += [pscustomobject]@{ Id = $user.Name; Config = $config; Current = $current }
    }
    return @($out)
}

function Set-SteamLaunchOptions {
    param([string]$SteamPath, [string]$Options)

    $accounts = @(Get-SteamAccounts -SteamPath $SteamPath)
    if ($accounts.Count -eq 0) {
        Write-Warn 'no Steam account configuration found; set the launch options by hand.'
        return
    }

    $patched = 0
    foreach ($account in $accounts) {
        $text  = [IO.File]::ReadAllText($account.Config)
        $value = '"LaunchOptions"' + "`t`t" + '"' + (ConvertTo-VdfString $Options) + '"'

        # Prefer the app block that already carries per-app state.
        $target = $null
        foreach ($range in (Get-VdfBlocks -Text $text -Key $AppId)) {
            $body = $text.Substring($range.Start, $range.End - $range.Start + 1)
            if ($body -match '"(LaunchOptions|LastPlayed|Playtime)"') { $target = $range; break }
        }

        if ($target) {
            $body   = $text.Substring($target.Start, $target.End - $target.Start + 1)
            $indent = if ($body -match '\r?\n([ \t]+)"') { $Matches[1] } else { "`t`t`t`t`t`t" }

            if ($body -match '"LaunchOptions"\s*"([^"]*)"') {
                if ($Matches[1] -eq $Options) {
                    Write-Ok "$($account.Id): already up to date"
                    $patched++
                    continue
                }
                Write-Info "$($account.Id): replacing [$($Matches[1])]"
                $newBody = [regex]::Replace($body, '"LaunchOptions"\s*"[^"]*"', { $value }, 1)
            }
            else {
                $newBody = $body.Insert(1, "`r`n$indent$value")
            }
            $text = $text.Remove($target.Start, $target.End - $target.Start + 1).Insert($target.Start, $newBody)
        }
        else {
            # Apex has never been launched on this account: add an entry to the
            # apps block that holds the rest of the per-app state.
            $best      = $null
            $bestScore = -1
            foreach ($range in (Get-VdfBlocks -Text $text -Key 'apps')) {
                $body  = $text.Substring($range.Start, $range.End - $range.Start + 1)
                $score = ([regex]::Matches($body, '"LastPlayed"')).Count
                if ($score -gt $bestScore) { $bestScore = $score; $best = $range }
            }
            if (-not $best -or $bestScore -lt 1) {
                Write-Warn "$($account.Id): could not locate the apps block; set the launch options by hand."
                continue
            }
            $body   = $text.Substring($best.Start, $best.End - $best.Start + 1)
            $indent = if ($body -match '\r?\n([ \t]+)"') { $Matches[1] } else { "`t`t`t`t`t" }
            $entry  = "`r`n$indent`"$AppId`"`r`n$indent{`r`n$indent`t$value`r`n$indent}"
            $text   = $text.Remove($best.Start, $best.End - $best.Start + 1).Insert($best.Start, $body.Insert(1, $entry))
            Write-Info "$($account.Id): adding a new entry for app $AppId"
        }

        if ($DryRun) {
            Write-Info "would write launch options to $($account.Config)"
        }
        else {
            Backup-Item -Path $account.Config -Slot "steam\localconfig-$($account.Id).vdf"
            [IO.File]::WriteAllText($account.Config, $text, (New-Object System.Text.UTF8Encoding($false)))
            Write-Ok "$($account.Id): launch options written"
        }
        $patched++
    }

    if ($patched -eq 0) { Write-Warn 'no Steam account was updated; set the launch options by hand.' }
}
#endregion

#region actions ----------------------------------------------------------------
function Invoke-Settings {
    Write-Step 'Override settings'
    Write-Info "target: $SavedGames"
    foreach ($folder in 'local', 'profile') {
        $source = Join-Path $RepoRoot $folder
        if (-not (Test-Path -LiteralPath $source)) { Write-Warn "$folder\ is missing from this repo; skipped"; continue }

        $dest = Join-Path $SavedGames $folder
        Backup-Item -Path $dest -Slot "saved-games\$folder"
        if ($DryRun) {
            Write-Info "would copy $(Get-FileCount $source) file(s) -> $dest"
        }
        else {
            if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
            Copy-Item -Path (Join-Path $source '*') -Destination $dest -Recurse -Force
        }
        Write-Ok "$folder\ -> $dest"
    }
}

function Invoke-Autoexec {
    Write-Step 'Install autoexec.cfg'
    if (-not $Script:Selected) {
        Write-Fail 'no Apex Legends install was found, so there is nowhere to put it.'
        return
    }

    $cfgDir = Join-Path $Script:Selected.Path 'cfg'
    $target = Join-Path $cfgDir 'autoexec.cfg'
    Backup-Item -Path $target -Slot 'game-cfg\autoexec.cfg'

    if ($DryRun) {
        Write-Info "would copy autoexec.cfg -> $target"
    }
    else {
        if (-not (Test-Path -LiteralPath $cfgDir)) {
            New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
            Write-Info "created $cfgDir"
        }
        Copy-Item -LiteralPath $AutoexecFile -Destination $target -Force
    }
    Write-Ok "autoexec.cfg -> $target"
}

function Invoke-LaunchOptions {
    Write-Step 'Launch options'
    if (-not $LaunchOptions) {
        Write-Warn "autoexec.cfg has no '// Launch options:' line; nothing to apply."
        return
    }

    Write-Host "    $LaunchOptions" -ForegroundColor White
    try { Set-Clipboard -Value $LaunchOptions } catch { $LaunchOptions | clip.exe }
    Write-Ok 'copied to the clipboard'

    $useSteam = $SteamPath -and (-not $Script:Selected -or $Script:Selected.Source -eq 'Steam')
    if ($useSteam) {
        if ((Get-Process -Name 'steam' -ErrorAction SilentlyContinue) -and -not $Force) {
            Write-Warn 'Steam is running - it rewrites localconfig.vdf on exit, so the change would be lost.'
            Write-Info 'Close Steam and run this again, or paste the line into:'
            Write-Info '  Steam > Library > Apex Legends > Properties > General > Launch Options'
        }
        else {
            Set-SteamLaunchOptions -SteamPath $SteamPath -Options $LaunchOptions
        }
    }
    else {
        Write-Info 'The EA App keeps per-game arguments in an encrypted local database, so this cannot be scripted.'
        Write-Info 'Paste the line (already on your clipboard) into:'
        Write-Info '  EA App > Library > Apex Legends > "..." > View Properties > Advanced Launch Options'
    }
}
#endregion

# --- discovery ----------------------------------------------------------------
$AutoexecFile = Join-Path $RepoRoot 'autoexec.cfg'
if (-not (Test-Path -LiteralPath $AutoexecFile)) { throw "autoexec.cfg not found in $RepoRoot" }

$LaunchPattern = '^\s*//\s*Launch options:\s*(.+?)\s*$'
$LaunchOptions = $null
$launchLine = Get-Content -LiteralPath $AutoexecFile -TotalCount 5 |
              Where-Object { $_ -match $LaunchPattern } | Select-Object -First 1
if ($launchLine) {
    $null = $launchLine -match $LaunchPattern
    $LaunchOptions = $Matches[1]
}

$SteamPath      = Get-SteamPath
$Installs       = @(Get-ApexInstalls -SteamPath $SteamPath)
$SteamAccounts  = @()
if ($SteamPath) { $SteamAccounts = @(Get-SteamAccounts -SteamPath $SteamPath) }
$SteamIsRunning = [bool](Get-Process -Name 'steam' -ErrorAction SilentlyContinue)
if ($Installs.Count -gt 0) { $Script:Selected = $Installs[0] }

# --- report -------------------------------------------------------------------
function Show-Report {
    Write-Host ''
    Write-Host '  Apex Legends config installer' -ForegroundColor White
    Write-Host "  repo: $RepoRoot" -ForegroundColor Gray
    if ($DryRun) { Write-Host '  DRY RUN - the menu will describe writes instead of performing them.' -ForegroundColor Magenta }

    Write-Step 'Source files (this repo)'
    foreach ($folder in 'local', 'profile') {
        $source = Join-Path $RepoRoot $folder
        if (Test-Path -LiteralPath $source) { Write-Ok  ("{0,-14} {1} file(s)" -f "$folder\", (Get-FileCount $source)) }
        else                                { Write-Warn ("{0,-14} missing"     -f "$folder\") }
    }
    Write-Ok ("{0,-14} {1:N1} KB" -f 'autoexec.cfg', ((Get-Item -LiteralPath $AutoexecFile).Length / 1KB))

    Write-Step 'Settings target (menu option 1)'
    Write-Host "    $SavedGames"
    foreach ($folder in 'local', 'profile') {
        $dest = Join-Path $SavedGames $folder
        if (Test-Path -LiteralPath $dest) {
            Write-Host ("      {0,-10} present, {1} file(s)  -> replaced (backed up first)" -f "$folder\", (Get-FileCount $dest)) -ForegroundColor Yellow
        }
        else {
            Write-Host ("      {0,-10} not there            -> created" -f "$folder\") -ForegroundColor Gray
        }
    }

    Write-Step 'Apex Legends install(s) (menu option 2)'
    if ($Installs.Count -eq 0) {
        Write-Fail 'none found via Steam or the EA App.'
        Write-Info 'Install the game, or copy autoexec.cfg into its cfg\ folder by hand.'
    }
    else {
        for ($i = 0; $i -lt $Installs.Count; $i++) {
            $install = $Installs[$i]
            $marker  = if ($install.Path -eq $Script:Selected.Path) { '  >' } else { '   ' }
            $color   = if ($install.Path -eq $Script:Selected.Path) { 'White' } else { 'Gray' }
            Write-Host ("{0} [{1}] {2,-7} {3}" -f $marker, ($i + 1), $install.Source, $install.Path) -ForegroundColor $color
            $exe = if ($install.HasExe) { 'r5apex.exe found' } else { 'r5apex.exe NOT found - not downloaded?' }
            $cfg = if (Test-Path -LiteralPath $install.CfgFile) { 'cfg\autoexec.cfg present -> replaced (backed up first)' }
                   else { 'cfg\autoexec.cfg not there -> created' }
            Write-Host "         $exe  |  $cfg" -ForegroundColor Gray
        }
    }

    Write-Step 'Launch options (menu option 3)'
    if (-not $LaunchOptions) {
        Write-Warn "autoexec.cfg has no '// Launch options:' line."
    }
    else {
        Write-Host "    $LaunchOptions" -ForegroundColor White
        if ($SteamAccounts.Count -eq 0) {
            Write-Info 'no Steam accounts found; the line can still be copied to the clipboard.'
        }
        foreach ($account in $SteamAccounts) {
            if ($null -eq $account.Current) {
                Write-Host ("      Steam {0}  no entry for Apex yet -> one will be added" -f $account.Id) -ForegroundColor Gray
            }
            elseif ($account.Current -eq $LaunchOptions) {
                Write-Host ("      Steam {0}  already set" -f $account.Id) -ForegroundColor Green
            }
            else {
                $now = if ($account.Current) { $account.Current } else { '(empty)' }
                Write-Host ("      Steam {0}  now: {1}  -> replaced (backed up first)" -f $account.Id, $now) -ForegroundColor Yellow
            }
        }
        if ($SteamIsRunning -and -not $Force) {
            Write-Warn 'Steam is running - close it first, or Steam overwrites the change when it exits.'
        }
    }

    Write-Step 'Backups'
    Write-Host "    $BackupRoot"
    Write-Info 'created only if something is actually replaced.'
}

Show-Report

# --- menu ---------------------------------------------------------------------
function Show-Menu {
    param([hashtable]$Done)
    $tag = { param($k) if ($Done.ContainsKey($k)) { ' (done)' } else { '' } }
    Write-Host ''
    Write-Host '  What would you like to do?' -ForegroundColor White
    Write-Host ("    [1] Override settings      local\ + profile\ -> Saved Games{0}" -f (& $tag '1'))
    Write-Host ("    [2] Install autoexec.cfg   -> the game's cfg\ folder{0}"        -f (& $tag '2'))
    Write-Host ("    [3] Launch options         clipboard + written into Steam{0}"   -f (& $tag '3'))
    Write-Host  '    [4] Apply all              1 + 2 + 3'
    if ($Installs.Count -gt 1) {
        Write-Host '    [C] Choose a different install'
    }
    Write-Host  '    [Q] Quit                   change nothing'
}

if ($Action) {
    switch ($Action) {
        'settings' { Invoke-Settings }
        'autoexec' { Invoke-Autoexec }
        'launch'   { Invoke-LaunchOptions }
        'all'      { Invoke-Settings; Invoke-Autoexec; Invoke-LaunchOptions }
    }
}
else {
    $done = @{}
    :menu while ($true) {
        Show-Menu -Done $done
        $choice = Read-Choice '  Choice: '
        switch ($choice) {
            '1' { Invoke-Settings;       $done['1'] = $true }
            '2' { Invoke-Autoexec;       $done['2'] = $true }
            '3' { Invoke-LaunchOptions;  $done['3'] = $true }
            '4' {
                Invoke-Settings; Invoke-Autoexec; Invoke-LaunchOptions
                $done['1'] = $true; $done['2'] = $true; $done['3'] = $true
            }
            'c' {
                if ($Installs.Count -le 1) { Write-Warn 'there is only one install to choose from.'; continue }
                for ($i = 0; $i -lt $Installs.Count; $i++) {
                    Write-Host ("    [{0}] {1,-7} {2}" -f ($i + 1), $Installs[$i].Source, $Installs[$i].Path)
                }
                $pick = Read-Choice '  Install: '
                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $Installs.Count) {
                    $Script:Selected = $Installs[[int]$pick - 1]
                    Write-Ok "using $($Script:Selected.Path)"
                }
                else { Write-Warn 'not a valid install number.' }
            }
            { $_ -eq 'q' -or $_ -eq '0' -or $_ -eq '' } {
                Write-Host ''
                if ($done.Count -eq 0) { Write-Host '  Nothing was changed.' -ForegroundColor Gray }
                break menu
            }
            default { Write-Warn "'$choice' is not one of the choices." }
        }
    }
}

Write-Host ''
if ((Test-Path -LiteralPath $BackupRoot) -and -not $DryRun) {
    Write-Host "Backups of everything replaced: $BackupRoot" -ForegroundColor Gray
}
Write-Host 'Done.' -ForegroundColor Green
