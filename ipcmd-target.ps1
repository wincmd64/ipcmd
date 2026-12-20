# IP Commander - prepares THIS computer to be managed from another one
# https://github.com/wincmd64/ipcmd

# Restart elevated if needed
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

# 1. Network profile -> Private (a domain network is left as it is)
Get-NetConnectionProfile | Where-Object NetworkCategory -ne 'DomainAuthenticated' |
    Set-NetConnectionProfile -NetworkCategory Private
Write-Host 'Network profile: Private' -ForegroundColor Green

# 2. Firewall: "File and Printer Sharing" (SMB 445, ping, NetBIOS name) for the Private
#    profile only. The group is given by its resource name - the same in every language.
Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' |
    Where-Object { $_.Profile -match 'Private' } | Enable-NetFirewallRule
Write-Host 'Firewall: File and Printer Sharing enabled (Private)' -ForegroundColor Green

# 3. Full admin rights over the network for local accounts (else C$ / PsExec: access denied)
New-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
    -Name LocalAccountTokenFilterPolicy -PropertyType DWord -Value 1 -Force | Out-Null
Write-Host 'LocalAccountTokenFilterPolicy = 1' -ForegroundColor Green

# 4. Optional: a separate local administrator for IP Commander
$name = 'IPadmin'
if ((Read-Host "`nCreate local administrator '$name'? (y/N)") -match '^y') {
    $pass = Read-Host "Password for $name" -AsSecureString
    if (Get-LocalUser $name -ErrorAction SilentlyContinue) {
        Set-LocalUser $name -Password $pass -PasswordNeverExpires $true
    } else {
        New-LocalUser $name -Password $pass -PasswordNeverExpires -AccountNeverExpires `
            -Description 'IP Commander remote administration' | Out-Null
    }
    # S-1-5-32-544 = Administrators in any language
    Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $name -ErrorAction SilentlyContinue
    # hide it from the logon screen
    $ul = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
    New-Item $ul -Force | Out-Null
    New-ItemProperty $ul -Name $name -PropertyType DWord -Value 0 -Force | Out-Null
    Write-Host "$name created (administrator, password never expires, hidden from the logon screen)" -ForegroundColor Green
}

Write-Host "`nDone. In IP Commander: Account > Other user, login '$name' (or another local admin)."
Read-Host 'Press Enter to exit'
