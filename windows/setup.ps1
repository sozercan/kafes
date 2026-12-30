#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Prepares this PC for Kafes: turns on Remote Desktop and lets it start single programs.

.DESCRIPTION
    Run once in an administrator PowerShell:

        powershell -ExecutionPolicy Bypass -File setup.ps1

    It changes three registry values and enables the built-in Remote Desktop firewall
    rules. Nothing is installed. Run it with -Undo to remove the two RemoteApp values;
    Remote Desktop itself is left as it is.

    Windows Home cannot accept Remote Desktop connections. Microsoft supports RemoteApp
    only on Windows Server and Azure Virtual Desktop; on Windows 11 Pro and Enterprise it
    works but is unsupported, and a Windows update can break it.
#>
param([switch]$Undo)

$ErrorActionPreference = 'Stop'

$allowList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList'
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$terminalServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'

if ($Undo) {
    Remove-ItemProperty -Path $allowList -Name fDisabledAllowList -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $policy -Name fAllowUnlistedRemotePrograms -ErrorAction SilentlyContinue
    Write-Host 'Removed the RemoteApp settings. Remote Desktop was left as it is.'
    return
}

$edition = (Get-CimInstance Win32_OperatingSystem).Caption
# Windows translates the caption, but not this. It starts with Core in every Home edition.
$editionID = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
if ($editionID -like 'Core*') {
    throw "$edition cannot accept Remote Desktop connections. Kafes needs Windows Pro, Enterprise or Education."
}

# New-Item -Force would empty a key that already exists, so create only missing keys.
foreach ($key in $allowList, $policy) {
    if (-not (Test-Path $key)) {
        New-Item -Path $key -Force | Out-Null
    }
}

# Let Remote Desktop clients start any program, not only published ones.
Set-ItemProperty -Path $allowList -Name fDisabledAllowList -Value 1 -Type DWord
Set-ItemProperty -Path $policy -Name fAllowUnlistedRemotePrograms -Value 1 -Type DWord

# Turn Remote Desktop on and open its firewall rules. The group is named by resource ID
# so this works on every display language.
Set-ItemProperty -Path $terminalServer -Name fDenyTSConnections -Value 0 -Type DWord
Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752'

Write-Host "Ready: $edition on $env:COMPUTERNAME accepts Kafes connections."
Write-Host 'Sign out of this PC (or restart it) before connecting, and connect as a user with a password.'
