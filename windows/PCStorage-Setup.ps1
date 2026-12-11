<#
.SYNOPSIS
    PC Storage for Mac - turns this Windows PC into a storage server for a Mac.

.DESCRIPTION
    Run this once on the Windows PC (it asks for administrator rights).
    It walks you through:
      1. A dedicated local account the Mac signs in with (avoids Microsoft-account
         and Windows Hello PIN sign-in problems with SMB).
      2. Sharing the drives you pick over SMB (the Mac's native file-sharing protocol).
      3. Network profile + firewall so only your home network can reach the shares.
      4. Power settings: stay awake while the Mac is using files, and Wake-on-LAN so
         the Mac app can wake the PC.
      5. Bonjour advertising so the Mac finds this PC automatically.

    Everything it changes is recorded in C:\ProgramData\PCStorage\state.json and can be
    undone with the "Uninstall" menu entry.

    Compatible with Windows PowerShell 5.1 (built into Windows 10 and 11).
    This file is intentionally pure ASCII so Windows PowerShell 5.1 reads it correctly.

.PARAMETER Action
    Setup | Drives | Info | Status | Uninstall | Menu (default).
#>
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Setup', 'Drives', 'Info', 'Status', 'Uninstall')]
    [string]$Action = 'Menu'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ----------------------------------------------------------------------------
# Constants
# ----------------------------------------------------------------------------
$Script:AppDir        = Join-Path $env:ProgramData 'PCStorage'
$Script:StatePath     = Join-Path $Script:AppDir 'state.json'
$Script:AdvertiseName = 'PCStorage-Advertise.ps1'
$Script:TaskName      = 'PCStorage Bonjour'
$Script:TaskPath      = '\PCStorage\'
$Script:FirewallRule  = 'PCStorage-SMB-In'
$Script:FirewallMdns  = 'PCStorage-mDNS-In'
$Script:DefaultUser   = 'macstorage'

# Well-known SIDs (language independent)
$Script:SidEveryone      = 'S-1-1-0'
$Script:SidAuthUsers     = 'S-1-5-11'
$Script:SidUsersGroup    = 'S-1-5-32-545'
$Script:SidAdministrators = 'S-1-5-32-544'

# Power setting: "Allow sleep with remote opens" (hidden). 0 = do NOT sleep while
# a remote client has files open, 1 = allow sleep.
$Script:SubSleep          = '238c9fa8-0aad-41ed-83f4-97be242c8f20'
$Script:AllowRemoteOpen   = 'd4c1d4c8-d5cc-43d3-b83e-fc51215cb04d'

# ----------------------------------------------------------------------------
# Console helpers
# ----------------------------------------------------------------------------
function Write-Title([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
}
function Write-Step([string]$Text) { Write-Host ''; Write-Host ">> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "   [OK] $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   $Text" -ForegroundColor Gray }
function Write-Warn([string]$Text) { Write-Host "   [!] $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text)  { Write-Host "   [X] $Text" -ForegroundColor Red }

function Read-YesNo([string]$Question, [bool]$Default = $true) {
    $suffix = '[y/N]'
    if ($Default) { $suffix = '[Y/n]' }
    while ($true) {
        $answer = Read-Host "   $Question $suffix"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        switch -Regex ($answer.Trim()) {
            '^(y|yes)$' { return $true }
            '^(n|no)$'  { return $false }
        }
        Write-Warn 'Please answer y or n.'
    }
}

function Read-Choice([string]$Question, [string[]]$Options, [int]$Default = 1) {
    for ($i = 0; $i -lt $Options.Count; $i++) {
        Write-Host ("     {0}) {1}" -f ($i + 1), $Options[$i])
    }
    while ($true) {
        $answer = Read-Host "   $Question [$Default]"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        $n = 0
        if ([int]::TryParse($answer.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $n }
        Write-Warn "Enter a number from 1 to $($Options.Count)."
    }
}

function Format-Bytes([double]$Bytes) {
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} bytes' -f $Bytes)
}

# Runs a native program without letting its stderr turn into a terminating error
# (Windows PowerShell 5.1 does that when ErrorActionPreference is Stop).
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
        return ,$out
    } finally {
        $ErrorActionPreference = $old
    }
}

function ConvertFrom-SecureToPlain([System.Security.SecureString]$Secure) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# ----------------------------------------------------------------------------
# Admin / state
# ----------------------------------------------------------------------------
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Admin {
    if (Test-IsAdmin) { return }
    Write-Host 'Administrator rights are needed. Asking Windows for permission...' -ForegroundColor Yellow
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Action $Action"
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList | Out-Null
    exit 0
}

function New-EmptyState {
    return [pscustomobject]@{
        Version     = 1
        UserName    = ''
        CreatedUser = $false
        Shares      = @()
        Previous    = [pscustomobject]@{
            RequireSecuritySignature = $null
            HiberbootEnabled         = $null
        }
    }
}

function Get-State {
    if (-not (Test-Path $Script:StatePath)) { return New-EmptyState }
    try {
        $raw = Get-Content -Path $Script:StatePath -Raw -Encoding UTF8
        $state = $raw | ConvertFrom-Json
        if ($null -eq $state.Shares) { $state.Shares = @() }
        # ConvertFrom-Json gives a single object (not an array) for one element.
        $state.Shares = @($state.Shares)
        return $state
    } catch {
        Write-Warn "Could not read $($Script:StatePath); starting fresh. ($($_.Exception.Message))"
        return New-EmptyState
    }
}

function Save-State($State) {
    if (-not (Test-Path $Script:AppDir)) { New-Item -ItemType Directory -Path $Script:AppDir -Force | Out-Null }
    $State | ConvertTo-Json -Depth 6 | Set-Content -Path $Script:StatePath -Encoding UTF8
}

# ----------------------------------------------------------------------------
# Step 1: Windows edition / sanity checks
# ----------------------------------------------------------------------------
function Show-SystemSummary {
    Write-Step 'Checking this PC'
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Note ("Windows: {0} (build {1})" -f $os.Caption, $os.BuildNumber)
    Write-Note ("PC name: {0}" -f [System.Net.Dns]::GetHostName())
    try {
        $smb = Get-SmbServerConfiguration
        Write-Note ("SMB2/3 enabled: {0}   SMB1 enabled: {1}" -f $smb.EnableSMB2Protocol, $smb.EnableSMB1Protocol)
    } catch {
        Write-Warn 'Could not read the SMB server configuration.'
    }
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
    foreach ($p in $profiles) {
        Write-Note ("Network '{0}' on {1}: {2}" -f $p.Name, $p.InterfaceAlias, $p.NetworkCategory)
    }
}

# ----------------------------------------------------------------------------
# Step 2: the account the Mac signs in with
# ----------------------------------------------------------------------------
function Read-NewPassword {
    while ($true) {
        $p1 = Read-Host '   Choose a password for this account (min 8 characters)' -AsSecureString
        $p2 = Read-Host '   Type it again' -AsSecureString
        $plain1 = ConvertFrom-SecureToPlain $p1
        $plain2 = ConvertFrom-SecureToPlain $p2
        if ($plain1 -ne $plain2) { Write-Warn 'The passwords did not match. Try again.'; continue }
        if ($plain1.Length -lt 8) { Write-Warn 'Use at least 8 characters.'; continue }
        return $p1
    }
}

function Set-HiddenFromSignInScreen([string]$UserName) {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty -Path $key -Name $UserName -Value 0 -PropertyType DWord -Force | Out-Null
}

function Initialize-MacAccount($State) {
    Write-Step 'Account the Mac will sign in with'
    Write-Note 'A separate local account is the most reliable choice. Signing in from a Mac with a'
    Write-Note 'Microsoft account often fails, especially when Windows Hello / PIN sign-in is on.'
    Write-Note 'This account cannot sign in at the PC itself (it is hidden from the sign-in screen).'

    $default = $Script:DefaultUser
    if ($State.UserName) { $default = $State.UserName }
    $name = Read-Host "   Account name [$default]"
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $default }
    $name = $name.Trim()
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,19}$') {
        throw "Account names may use letters, digits, dot, dash and underscore (max 20 characters)."
    }

    $existing = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Note "The account '$name' already exists."
        if (Read-YesNo 'Set a new password for it? (Choose n if you know its password)' $false) {
            $pw = Read-NewPassword
            Set-LocalUser -Name $name -Password $pw -PasswordNeverExpires $true
            Write-Ok 'Password updated.'
        }
        if (-not $existing.Enabled) { Enable-LocalUser -Name $name; Write-Ok 'Account enabled.' }
    } else {
        $pw = Read-NewPassword
        New-LocalUser -Name $name -Password $pw -FullName 'PC Storage (Mac)' `
            -Description 'Used by the Mac to reach shared drives (PC Storage for Mac)' `
            -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires | Out-Null
        $State.CreatedUser = $true
        Write-Ok "Created local account '$name'."
    }

    try {
        Add-LocalGroupMember -SID $Script:SidUsersGroup -Member $name -ErrorAction Stop
        Write-Ok "Added '$name' to the Users group."
    } catch {
        if ($_.Exception.GetType().Name -eq 'MemberExistsException' -or $_.Exception.Message -match 'already a member') { Write-Ok "'$name' is in the Users group." }
        else { Write-Warn "Could not add to Users group: $($_.Exception.Message)" }
    }

    Set-HiddenFromSignInScreen $name
    Write-Ok 'Hidden from the Windows sign-in screen.'

    $State.UserName = $name
    Save-State $State
    return $name
}

# ----------------------------------------------------------------------------
# Step 3: drives / shares
# ----------------------------------------------------------------------------
function Get-CandidateVolumes {
    $systemLetter = $env:SystemDrive.TrimEnd(':')
    $vols = @(Get-Volume | Where-Object {
        $_.DriveLetter -and
        ($_.DriveType -eq 'Fixed' -or $_.DriveType -eq 'Removable') -and
        $_.Size -gt 0
    } | Sort-Object DriveLetter)
    $result = @()
    foreach ($v in $vols) {
        $letter = [string]$v.DriveLetter
        $result += [pscustomobject]@{
            Letter     = $letter
            Label      = [string]$v.FileSystemLabel
            FileSystem = [string]$v.FileSystemType
            Size       = [double]$v.Size
            Free       = [double]$v.SizeRemaining
            DriveType  = [string]$v.DriveType
            IsSystem   = ($letter -eq $systemLetter)
        }
    }
    return $result
}

function ConvertTo-ShareName([string]$Label, [string]$Letter) {
    $name = $Label
    if ([string]::IsNullOrWhiteSpace($name) -or $name -match '^(Local Disk|New Volume)$') {
        $name = "Drive $Letter"
    }
    # Characters SMB share names may not contain: \ / [ ] : | < > + = ; , * ? "
    $name = ($name -replace '[\\/\[\]:|<>+=;,*?"]', '-').Trim()
    if ($name.EndsWith('$')) { $name = $name.TrimEnd('$') }   # trailing $ = hidden share
    if ($name.Length -gt 60) { $name = $name.Substring(0, 60).Trim() }
    if ([string]::IsNullOrWhiteSpace($name)) { $name = "Drive $Letter" }
    return $name
}

function Get-UniqueShareName([string]$Wanted, [string]$Path) {
    $name = $Wanted
    $n = 2
    while ($true) {
        $clash = Get-SmbShare -Name $name -ErrorAction SilentlyContinue
        if (-not $clash) { return $name }
        if ($clash.Path.TrimEnd('\') -ieq $Path.TrimEnd('\')) { return $name }   # same folder: reuse
        $name = "$Wanted $n"
        $n++
    }
}

function Test-WriteAccessForUser([string]$Path, [string]$UserName) {
    # Returns $true when an inheritable Allow ACE grants Modify (or more) to the
    # user or to a group every local user belongs to.
    try { $acl = Get-Acl -Path $Path } catch { return $false }
    $userSid = (New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\$UserName")).Translate([Security.Principal.SecurityIdentifier]).Value
    $wanted = @($userSid, $Script:SidEveryone, $Script:SidAuthUsers, $Script:SidUsersGroup)
    $modify = [int][System.Security.AccessControl.FileSystemRights]::Modify
    foreach ($ace in $acl.Access) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        try { $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { continue }
        if ($wanted -notcontains $sid) { continue }
        $rights = [int]$ace.FileSystemRights
        if (($rights -band $modify) -eq $modify) { return $true }
    }
    return $false
}

function Grant-NtfsModify([string]$Path, [string]$UserName) {
    Write-Note "Granting '$UserName' modify rights on $Path (large drives can take a few minutes)..."
    $target = $Path
    if ($target.Length -gt 3) { $target = $target.TrimEnd('\') }   # keep 'D:\' for drive roots
    $out = Invoke-Native 'icacls.exe' @($target, '/grant', "$($env:COMPUTERNAME)\$($UserName):(OI)(CI)M", '/C', '/Q')
    if ($LASTEXITCODE -ne 0) { Write-Warn ("icacls reported: " + ($out -join ' ')) } else { Write-Ok 'Permissions granted.' }
}

function New-StorageShare([string]$Path, [string]$ShareName, [string]$UserName, [string]$FileSystem, $State) {
    $account = "$env:COMPUTERNAME\$UserName"
    $existing = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
    if ($existing) {
        Grant-SmbShareAccess -Name $ShareName -AccountName $account -AccessRight Full -Force | Out-Null
        Write-Ok "Share '$ShareName' already existed; gave '$UserName' full access to it."
    } else {
        New-SmbShare -Name $ShareName -Path $Path -FullAccess $account `
            -Description 'PC Storage for Mac' -FolderEnumerationMode AccessBased `
            -CachingMode None | Out-Null
        Write-Ok "Shared $Path as '$ShareName'."
    }

    if ($FileSystem -match 'NTFS|ReFS') {
        if (Test-WriteAccessForUser $Path $UserName) {
            Write-Ok 'Folder permissions already allow the Mac account to read and write.'
        } else {
            Write-Warn "The Mac account cannot write to $Path yet."
            if (Read-YesNo 'Grant it read/write permission now?' $true) { Grant-NtfsModify $Path $UserName }
        }
    } else {
        Write-Warn "$Path is $FileSystem. It works, but it cannot store Mac file metadata natively,"
        Write-Warn 'so the Mac will create small hidden "._" files next to your files. NTFS is better.'
    }

    $already = @($State.Shares | Where-Object { $_.Name -eq $ShareName })
    if ($already.Count -eq 0) {
        $State.Shares = @($State.Shares) + @([pscustomobject]@{ Name = $ShareName; Path = $Path })
    }
    Save-State $State
}

function Select-Drives($State, [string]$UserName) {
    Write-Step 'Choose the drives your Mac should use'
    $vols = @(Get-CandidateVolumes)
    if ($vols.Count -eq 0) { Write-Bad 'No drives found.'; return }

    $sharedPaths = @{}
    foreach ($s in @(Get-SmbShare -Special $false -ErrorAction SilentlyContinue)) { $sharedPaths[$s.Path.TrimEnd('\').ToUpper()] = $s.Name }

    $i = 1
    foreach ($v in $vols) {
        $tag = ''
        if ($v.IsSystem) { $tag = ' (Windows drive)' }
        $key = ($v.Letter + ':').ToUpper()
        if ($sharedPaths.ContainsKey($key)) { $tag += " [shared as '$($sharedPaths[$key])']" }
        Write-Host ("     {0}) {1}:  {2,-22} {3,-6} {4,10} free of {5,10}{6}" -f $i, $v.Letter, $v.Label, $v.FileSystem, (Format-Bytes $v.Free), (Format-Bytes $v.Size), $tag)
        $i++
    }
    Write-Note ''
    Write-Note 'Enter the numbers to share, separated by commas (for example: 2,3).'
    Write-Note 'For the Windows drive, only a dedicated "PCStorage" folder is shared, never the whole drive.'
    $answer = Read-Host '   Drives to share'
    if ([string]::IsNullOrWhiteSpace($answer)) { Write-Warn 'Nothing selected.'; return }

    foreach ($part in ($answer -split '[,\s]+' | Where-Object { $_ })) {
        $n = 0
        if (-not [int]::TryParse($part, [ref]$n) -or $n -lt 1 -or $n -gt $vols.Count) { Write-Warn "Skipping '$part'."; continue }
        $v = $vols[$n - 1]
        if ($v.IsSystem) {
            $folder = "$($v.Letter):\PCStorage"
            if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
            $wanted = "$([System.Net.Dns]::GetHostName()) Storage"
            $shareName = Get-UniqueShareName (ConvertTo-ShareName $wanted $v.Letter) $folder
            Write-Note "Using folder $folder on the Windows drive."
            New-StorageShare $folder $shareName $UserName $v.FileSystem $State
        } else {
            $path = "$($v.Letter):\"
            $shareName = Get-UniqueShareName (ConvertTo-ShareName $v.Label $v.Letter) $path
            $custom = Read-Host "   Name for $($v.Letter): as seen on the Mac [$shareName]"
            if (-not [string]::IsNullOrWhiteSpace($custom)) {
                $shareName = Get-UniqueShareName (ConvertTo-ShareName $custom.Trim() $v.Letter) $path
            }
            New-StorageShare $path $shareName $UserName $v.FileSystem $State
        }
    }
}

function Remove-SelectedShares($State) {
    $shares = @($State.Shares)
    if ($shares.Count -eq 0) { Write-Note 'No drives are shared by PC Storage.'; return }
    Write-Step 'Stop sharing drives'
    $i = 1
    foreach ($s in $shares) { Write-Host ("     {0}) {1}  ({2})" -f $i, $s.Name, $s.Path); $i++ }
    $answer = Read-Host '   Numbers to stop sharing (comma separated, blank = none)'
    if ([string]::IsNullOrWhiteSpace($answer)) { return }
    $remove = @()
    foreach ($part in ($answer -split '[,\s]+' | Where-Object { $_ })) {
        $n = 0
        if ([int]::TryParse($part, [ref]$n) -and $n -ge 1 -and $n -le $shares.Count) { $remove += $shares[$n - 1].Name }
    }
    foreach ($name in $remove) {
        if (Get-SmbShare -Name $name -ErrorAction SilentlyContinue) { Remove-SmbShare -Name $name -Force }
        Write-Ok "Stopped sharing '$name' (your files were not touched)."
    }
    $State.Shares = @($shares | Where-Object { $remove -notcontains $_.Name })
    Save-State $State
}

# ----------------------------------------------------------------------------
# Step 4: network + firewall + SMB server
# ----------------------------------------------------------------------------
function Initialize-Network {
    Write-Step 'Network and firewall'

    $public = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })
    foreach ($p in $public) {
        Write-Warn "Network '$($p.Name)' ($($p.InterfaceAlias)) is set to Public. File sharing is blocked on Public networks."
        if (Read-YesNo 'Is this your home network? Mark it as Private?' $true) {
            Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private
            Write-Ok "'$($p.Name)' is now Private."
        }
    }

    # Server service must run.
    $svc = Get-Service -Name LanmanServer
    if ($svc.StartType -ne 'Automatic') { Set-Service -Name LanmanServer -StartupType Automatic }
    if ($svc.Status -ne 'Running') { Start-Service -Name LanmanServer }
    Write-Ok 'Windows file sharing service (Server) is running and starts automatically.'

    $cfg = Get-SmbServerConfiguration
    if (-not $cfg.EnableSMB2Protocol) {
        Set-SmbServerConfiguration -EnableSMB2Protocol $true -Force
        Write-Ok 'Enabled SMB 2/3.'
    }

    # Our own rules: SMB only from the local subnet, only on Private networks.
    foreach ($r in @($Script:FirewallRule, $Script:FirewallMdns)) {
        Get-NetFirewallRule -Name $r -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    }
    New-NetFirewallRule -Name $Script:FirewallRule -DisplayName 'PC Storage for Mac (SMB-In)' `
        -Direction Inbound -Protocol TCP -LocalPort 445 -Profile Private -RemoteAddress LocalSubnet `
        -Action Allow | Out-Null
    New-NetFirewallRule -Name $Script:FirewallMdns -DisplayName 'PC Storage for Mac (Bonjour/mDNS-In)' `
        -Direction Inbound -Protocol UDP -LocalPort 5353 -Profile Private -RemoteAddress LocalSubnet `
        -Action Allow | Out-Null
    Write-Ok 'Firewall allows file sharing from your local network only (Private networks).'

    # Also turn on the built-in "File and Printer Sharing" group for Private (helps discovery).
    try {
        $rules = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -ErrorAction Stop | Where-Object {
            $prof = [int]$_.Profile
            ($prof -eq 0) -or (($prof -band 2) -ne 0)
        })
        if ($rules.Count -gt 0) { $rules | Enable-NetFirewallRule; Write-Ok 'Enabled "File and Printer Sharing" for Private networks.' }
    } catch {
        Write-Note 'Built-in File and Printer Sharing rules not changed (not found). Our own rule is enough.'
    }
}

function Set-SigningPreference($State) {
    Write-Step 'Speed vs. extra security (SMB signing)'
    $cfg = Get-SmbServerConfiguration
    if (-not $cfg.RequireSecuritySignature) {
        Write-Ok 'SMB signing is not required (fastest setting). Nothing to change.'
        return
    }
    Write-Note 'This PC requires SMB signing (the default on Windows 11 24H2 Pro/Enterprise).'
    Write-Note 'Signing protects against tampering on untrusted networks, but it slows large copies,'
    Write-Note 'sometimes a lot on fast (2.5/10 Gb) networks. On a private home network that only you'
    Write-Note 'use, turning the requirement off is a common trade-off. If unsure, keep it on.'
    if (Read-YesNo 'Turn off the signing REQUIREMENT for faster transfers?' $false) {
        if ($null -eq $State.Previous.RequireSecuritySignature) { $State.Previous.RequireSecuritySignature = $true }
        Set-SmbServerConfiguration -RequireSecuritySignature $false -Force
        Save-State $State
        Write-Ok 'Signing is no longer required (the Mac can still use it). Undo with Uninstall.'
    } else {
        Write-Ok 'Keeping signing required.'
    }
}

# ----------------------------------------------------------------------------
# Step 5: power (stay awake, Wake-on-LAN)
# ----------------------------------------------------------------------------
function Get-WiredAdapters {
    return @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and $_.MediaType -eq '802.3' -and $_.InterfaceDescription -notmatch 'Wi-?Fi|Wireless|802\.11'
    })
}

function Get-PrimaryAdapter {
    $wired = @(Get-WiredAdapters)
    if ($wired.Count -gt 0) { return $wired[0] }
    $up = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    if ($up.Count -gt 0) { return $up[0] }
    return $null
}

function Initialize-Power($State) {
    Write-Step 'Power: keeping your files reachable'
    $choice = Read-Choice 'How should this PC behave?' @(
        'Never sleep while plugged in (simplest: the Mac can always reach the drives)',
        'Sleep as usual; the Mac app wakes it with Wake-on-LAN when needed',
        'Do not change my power settings'
    ) 1

    if ($choice -eq 1) {
        Invoke-Native 'powercfg.exe' @('/change', 'standby-timeout-ac', '0') | Out-Null
        Invoke-Native 'powercfg.exe' @('/change', 'hibernate-timeout-ac', '0') | Out-Null
        Write-Ok 'Sleep and hibernate are off while plugged in. (The screen can still turn off.)'
    }
    if ($choice -ne 3) {
        # Never fall asleep while the Mac has files open.
        Invoke-Native 'powercfg.exe' @('/setacvalueindex', 'SCHEME_CURRENT', $Script:SubSleep, $Script:AllowRemoteOpen, '0') | Out-Null
        Invoke-Native 'powercfg.exe' @('/setdcvalueindex', 'SCHEME_CURRENT', $Script:SubSleep, $Script:AllowRemoteOpen, '0') | Out-Null
        Invoke-Native 'powercfg.exe' @('/setactive', 'SCHEME_CURRENT') | Out-Null
        Write-Ok 'The PC will not go to sleep while the Mac has files open.'
    }

    Write-Step 'Wake-on-LAN (lets the Mac wake this PC)'
    $wired = @(Get-WiredAdapters)
    if ($wired.Count -eq 0) {
        Write-Warn 'No wired (Ethernet) connection found. Wake-on-LAN over Wi-Fi is unreliable;'
        Write-Warn 'connect the PC with an Ethernet cable for the best speed and wake support.'
    }
    foreach ($a in $wired) {
        try {
            Set-NetAdapterPowerManagement -Name $a.Name -WakeOnMagicPacket Enabled -ErrorAction Stop | Out-Null
            Write-Ok "Wake on magic packet enabled on '$($a.Name)'."
        } catch {
            Write-Warn "Could not enable wake on '$($a.Name)' from Windows: $($_.Exception.Message)"
        }
        $adv = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*WakeOnMagicPacket' -ErrorAction SilentlyContinue
        if ($adv -and $adv.RegistryValue -ne '1') {
            try { Set-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*WakeOnMagicPacket' -RegistryValue 1 -ErrorAction Stop; Write-Ok 'Driver setting "Wake on Magic Packet" enabled.' } catch { }
        }
        Invoke-Native 'powercfg.exe' @('/deviceenablewake', $a.InterfaceDescription) | Out-Null
    }

    $powerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
    $hb = (Get-ItemProperty -Path $powerKey -Name HiberbootEnabled -ErrorAction SilentlyContinue)
    if ($hb -and $hb.HiberbootEnabled -eq 1) {
        Write-Note 'Fast Startup is on. It often stops Wake-on-LAN from working after "Shut down".'
        if (Read-YesNo 'Turn off Fast Startup so the Mac can also wake the PC from shut down?' $true) {
            if ($null -eq $State.Previous.HiberbootEnabled) { $State.Previous.HiberbootEnabled = 1 }
            Set-ItemProperty -Path $powerKey -Name HiberbootEnabled -Value 0
            Save-State $State
            Write-Ok 'Fast Startup turned off.'
        }
    }
    Write-Note 'Waking from "Shut down" may also need "Wake on LAN" / "Power on by PCI-E" enabled in the BIOS/UEFI.'
}

# ----------------------------------------------------------------------------
# Step 6: Bonjour advertising (scheduled task)
# ----------------------------------------------------------------------------
function Install-Advertiser {
    Write-Step 'Bonjour: let the Mac find this PC automatically'
    $source = Join-Path $PSScriptRoot $Script:AdvertiseName
    if (-not (Test-Path $source)) {
        Write-Warn "$($Script:AdvertiseName) is missing next to this script; skipping. (The Mac can still connect by name or IP.)"
        return
    }
    if (-not (Test-Path $Script:AppDir)) { New-Item -ItemType Directory -Path $Script:AppDir -Force | Out-Null }
    $dest = Join-Path $Script:AppDir $Script:AdvertiseName
    Copy-Item -Path $source -Destination $dest -Force

    $build = [int](Get-CimInstance Win32_OperatingSystem).BuildNumber
    if ($build -lt 18362) {
        Write-Warn 'This Windows version is too old for built-in Bonjour advertising; skipping.'
        return
    }

    $existing = Get-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue
    if ($existing) {
        Stop-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -Confirm:$false
    }

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dest`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -Action $action `
        -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'Advertises file sharing over Bonjour so a Mac can find this PC (PC Storage for Mac).' | Out-Null
    Start-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath
    Write-Ok "Advertising as '$([System.Net.Dns]::GetHostName())' on the local network (starts with Windows)."
}

# ----------------------------------------------------------------------------
# Info / status
# ----------------------------------------------------------------------------
function Get-LocalIPv4 {
    return @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.AddressState -eq 'Preferred'
    } | Select-Object -ExpandProperty IPAddress)
}

function Show-ConnectionInfo($State) {
    Write-Title 'What to enter on your Mac'
    $hostName = [System.Net.Dns]::GetHostName()
    $ips = @(Get-LocalIPv4)
    $adapter = Get-PrimaryAdapter
    $mac = ''
    if ($adapter) { $mac = ($adapter.MacAddress -replace '-', ':') }

    Write-Host ''
    Write-Host ("   PC name      : {0}   (on the Mac: {0}.local)" -f $hostName)
    Write-Host ("   IP address   : {0}" -f ($ips -join ', '))
    Write-Host ("   Account      : {0}" -f $State.UserName)
    Write-Host  '   Password     : the one you chose during setup'
    Write-Host ("   Wake address : {0}" -f $mac)
    Write-Host  '   Shared drives:'
    foreach ($s in @($State.Shares)) { Write-Host ("       - {0}   ({1})" -f $s.Name, $s.Path) }
    Write-Host ''
    Write-Note 'In the PC Storage app on the Mac, pick this PC from the list (or type its name or IP),'
    Write-Note 'enter the account and password, then click "Find Drives". The app fills in the rest.'
    Write-Note 'Tip: give this PC a fixed IP address ("DHCP reservation") in your router settings.'

    $infoPath = Join-Path $Script:AppDir 'connection-info.txt'
    $lines = @(
        "PC name      : $hostName ($hostName.local)",
        "IP address   : $($ips -join ', ')",
        "Account      : $($State.UserName)",
        "Wake address : $mac",
        'Shared drives:'
    )
    foreach ($s in @($State.Shares)) { $lines += "  - $($s.Name) ($($s.Path))" }
    if (-not (Test-Path $Script:AppDir)) { New-Item -ItemType Directory -Path $Script:AppDir -Force | Out-Null }
    $lines | Set-Content -Path $infoPath -Encoding UTF8
    Write-Note "Saved to $infoPath"
}

function Show-Status($State) {
    Write-Title 'Status'
    Write-Step 'Shared drives'
    foreach ($s in @($State.Shares)) {
        $share = Get-SmbShare -Name $s.Name -ErrorAction SilentlyContinue
        if (-not $share) { Write-Bad "$($s.Name): missing (run 'Add or remove drives')"; continue }
        $free = ''
        try {
            $root = [System.IO.Path]::GetPathRoot($s.Path)
            $di = New-Object System.IO.DriveInfo($root)
            $free = "{0} free of {1}" -f (Format-Bytes $di.AvailableFreeSpace), (Format-Bytes $di.TotalSize)
        } catch { }
        Write-Ok ("{0,-24} {1,-20} {2}" -f $s.Name, $s.Path, $free)
    }

    Write-Step 'Connected Macs'
    $sessions = @(Get-SmbSession -ErrorAction SilentlyContinue)
    if ($sessions.Count -eq 0) { Write-Note 'Nobody is connected right now.' }
    foreach ($ses in $sessions) {
        Write-Note ("{0,-18} user {1,-28} open files: {2}" -f $ses.ClientComputerName, $ses.ClientUserName, $ses.NumOpens)
    }

    Write-Step 'Bonjour advertising'
    $task = Get-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue
    if ($task) { Write-Note "Task state: $($task.State)" } else { Write-Note 'Not installed.' }
    $log = Join-Path $Script:AppDir 'advertise.log'
    if (Test-Path $log) { Get-Content $log -Tail 3 | ForEach-Object { Write-Note $_ } }

    Write-Step 'Sleep blockers (powercfg /requests)'
    Invoke-Native 'powercfg.exe' @('/requests') | ForEach-Object { if ($_ -and $_.Trim()) { Write-Note $_ } }
}

# ----------------------------------------------------------------------------
# Uninstall
# ----------------------------------------------------------------------------
function Invoke-Uninstall($State) {
    Write-Title 'Uninstall PC Storage for Mac'
    Write-Note 'This stops sharing the drives and undoes the settings this tool changed.'
    Write-Note 'Your files are NOT deleted.'
    if (-not (Read-YesNo 'Continue?' $false)) { return }

    foreach ($s in @($State.Shares)) {
        if (Get-SmbShare -Name $s.Name -ErrorAction SilentlyContinue) {
            Remove-SmbShare -Name $s.Name -Force
            Write-Ok "Stopped sharing '$($s.Name)'."
        }
    }
    $State.Shares = @()

    foreach ($r in @($Script:FirewallRule, $Script:FirewallMdns)) {
        Get-NetFirewallRule -Name $r -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    }
    Write-Ok 'Removed firewall rules.'

    $task = Get-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue
    if ($task) {
        Stop-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -Confirm:$false
        Write-Ok 'Removed Bonjour task.'
    }

    if ($State.Previous.RequireSecuritySignature -eq $true) {
        Set-SmbServerConfiguration -RequireSecuritySignature $true -Force
        Write-Ok 'SMB signing requirement restored.'
    }
    if ($State.Previous.HiberbootEnabled -eq 1) {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -Value 1
        Write-Ok 'Fast Startup restored.'
    }

    if ($State.UserName -and (Get-LocalUser -Name $State.UserName -ErrorAction SilentlyContinue)) {
        if (Read-YesNo "Delete the account '$($State.UserName)' as well?" $State.CreatedUser) {
            Remove-LocalUser -Name $State.UserName
            $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
            Remove-ItemProperty -Path $key -Name $State.UserName -ErrorAction SilentlyContinue
            Write-Ok 'Account deleted.'
        }
    }

    Write-Note 'Power settings (sleep timeouts) were left as they are; change them in Settings > System > Power.'
    if (Test-Path $Script:AppDir) { Remove-Item -Path $Script:AppDir -Recurse -Force }
    Write-Ok 'Done.'
}

# ----------------------------------------------------------------------------
# Flows
# ----------------------------------------------------------------------------
function Invoke-FullSetup {
    Write-Title 'PC Storage for Mac - setup'
    Show-SystemSummary
    $state = Get-State
    $user = Initialize-MacAccount $state
    Select-Drives $state $user
    Initialize-Network
    Set-SigningPreference $state
    Initialize-Power $state
    Install-Advertiser
    Show-ConnectionInfo $state
    Write-Host ''
    Write-Ok 'Setup complete. Now open PC Storage on your Mac.'
}

function Invoke-Drives {
    $state = Get-State
    if (-not $state.UserName) { Write-Warn 'Run the full setup first.'; return }
    $choice = Read-Choice 'What do you want to do?' @('Share more drives', 'Stop sharing drives') 1
    if ($choice -eq 1) { Select-Drives $state $state.UserName } else { Remove-SelectedShares $state }
}

function Show-Menu {
    while ($true) {
        Write-Title 'PC Storage for Mac'
        $choice = Read-Choice 'Choose an option' @(
            'Full setup (recommended the first time)',
            'Add or remove shared drives',
            'Show what to enter on the Mac',
            'Status (connected Macs, free space)',
            'Uninstall',
            'Quit'
        ) 1
        try {
            switch ($choice) {
                1 { Invoke-FullSetup }
                2 { Invoke-Drives }
                3 { Show-ConnectionInfo (Get-State) }
                4 { Show-Status (Get-State) }
                5 { Invoke-Uninstall (Get-State) }
                6 { return }
            }
        } catch {
            Write-Bad $_.Exception.Message
        }
        Write-Host ''
        Read-Host '   Press Enter to continue' | Out-Null
    }
}

# ----------------------------------------------------------------------------
# Entry point
# ----------------------------------------------------------------------------
# Dot-sourcing (". .\PCStorage-Setup.ps1") only loads the functions (used by tests).
if ($MyInvocation.InvocationName -eq '.') { return }

Assert-Admin
switch ($Action) {
    'Menu'      { Show-Menu }
    'Setup'     { Invoke-FullSetup }
    'Drives'    { Invoke-Drives }
    'Info'      { Show-ConnectionInfo (Get-State) }
    'Status'    { Show-Status (Get-State) }
    'Uninstall' { Invoke-Uninstall (Get-State) }
}
