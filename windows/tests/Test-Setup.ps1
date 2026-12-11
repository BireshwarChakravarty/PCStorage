<#
    Automated test of PCStorage-Setup.ps1 on a real (throw-away) Windows machine,
    e.g. a GitHub Actions runner. Needs administrator rights. DO NOT run it on your
    own PC: it creates and deletes an account, a share and firewall rules.

    It loads the setup functions, answers every question with "yes", and checks:
    account creation, share + permissions, firewall rules, signing in over SMB with
    the new account and writing a file, the Bonjour task, status/info output, and
    that Uninstall removes everything again.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\PCStorage-Setup.ps1')

# Non-interactive answers.
function Read-YesNo([string]$Question, [bool]$Default = $true) { Write-Host "   (test) $Question -> yes"; return $true }

$user = 'pcsci'
$plain = 'CiTest-Passw0rd!42'
$folder = 'C:\pcs-ci-share'

function Assert-True($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAILED: $Message" }
    Write-Host "PASS: $Message" -ForegroundColor Green
}

Write-Host '--- share name helpers'
Assert-True ((ConvertTo-ShareName 'Media: 4TB/Disk' 'E') -eq 'Media- 4TB-Disk') 'invalid characters replaced'
Assert-True ((ConvertTo-ShareName '' 'D') -eq 'Drive D') 'empty label becomes Drive D'
Assert-True ((ConvertTo-ShareName 'Backup$' 'F') -eq 'Backup') 'trailing $ removed'
$vols = @(Get-CandidateVolumes)
Assert-True ($vols.Count -ge 1) "found $($vols.Count) volume(s)"
Assert-True (@($vols | Where-Object IsSystem).Count -eq 1) 'system drive identified'

Write-Host '--- account (through the same code path as the interactive setup)'
function Read-Host { param([string]$Prompt, [switch]$AsSecureString) Write-Host "   (test) $Prompt"; return $user }
function Read-NewPassword { return (ConvertTo-SecureString $plain -AsPlainText -Force) }
$state = Get-State
$created = Initialize-MacAccount $state
Remove-Item Function:\Read-Host
Assert-True ($created -eq $user) 'Initialize-MacAccount returned the account name'
Assert-True ([bool](Get-LocalUser -Name $user)) 'local account exists'
Assert-True ((Get-State).CreatedUser -eq $true) 'state records that the account was created'
$hidden = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList' -Name $user -ErrorAction SilentlyContinue
Assert-True ($null -ne $hidden) 'account hidden from the sign-in screen'
$state = Get-State

Write-Host '--- share'
New-Item -ItemType Directory -Path $folder -Force | Out-Null
$name = Get-UniqueShareName (ConvertTo-ShareName 'PCS CI' 'Z') $folder
New-StorageShare $folder $name $user 'NTFS' $state
Assert-True ([bool](Get-SmbShare -Name $name)) "share '$name' exists"
Assert-True (Test-WriteAccessForUser $folder $user) 'account can write to the folder'
$access = @(Get-SmbShareAccess -Name $name | Where-Object { $_.AccountName -like "*\$user" -and $_.AccessRight -eq 'Full' })
Assert-True ($access.Count -eq 1) 'share grants the account full access'
Assert-True (@((Get-State).Shares).Count -eq 1) 'share recorded in state.json'

Write-Host '--- network + firewall'
Initialize-Network
Assert-True ([bool](Get-NetFirewallRule -Name $Script:FirewallRule -ErrorAction SilentlyContinue)) 'SMB firewall rule created'

Write-Host '--- sign in over SMB with the new account and write a file'
$unc = "\\127.0.0.1\$name"
$out = & net.exe use $unc "/user:$env:COMPUTERNAME\$user" $plain 2>&1
Write-Host ($out -join ' ')
Assert-True ($LASTEXITCODE -eq 0) 'net use with the Mac account succeeded'
Set-Content -Path "$unc\hello-from-ci.txt" -Value 'hello'
Assert-True (Test-Path "$folder\hello-from-ci.txt") 'file written over SMB landed in the shared folder'
& net.exe use $unc /delete /y | Out-Null

Write-Host '--- Bonjour task'
Install-Advertiser
$logPath = Join-Path $Script:AppDir 'advertise.log'
$log = ''
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    if (Test-Path $logPath) { $log = Get-Content $logPath -Raw }
    if ($log -match 'registration 1 completed') { break }
}
$task = Get-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath
Assert-True ($task.State -eq 'Running') "advertiser task is running (state: $($task.State))"
Write-Host $log
Assert-True ($log -match 'registration 1 completed with status 0') 'SMB service registered over mDNS'
if ($log -match 'registration [23] completed with status 0') { Write-Host 'INFO: device-info (server icon) registered' } else { Write-Host 'INFO: device-info (server icon) not registered; optional' }

Write-Host '--- info + status'
Show-ConnectionInfo (Get-State)
Show-Status (Get-State)
Assert-True (Test-Path (Join-Path $Script:AppDir 'connection-info.txt')) 'connection-info.txt written'

Write-Host '--- uninstall'
Invoke-Uninstall (Get-State)
Assert-True (-not (Get-SmbShare -Name $name -ErrorAction SilentlyContinue)) 'share removed'
Assert-True (-not (Get-NetFirewallRule -Name $Script:FirewallRule -ErrorAction SilentlyContinue)) 'firewall rule removed'
Assert-True (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue)) 'account removed'
Assert-True (-not (Get-ScheduledTask -TaskName $Script:TaskName -TaskPath $Script:TaskPath -ErrorAction SilentlyContinue)) 'task removed'
Assert-True (Test-Path "$folder\hello-from-ci.txt") 'user files were NOT deleted'

Write-Host 'All Windows setup tests passed.' -ForegroundColor Green
