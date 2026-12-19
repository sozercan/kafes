<#
.SYNOPSIS
    Print the public Kafes enrollment for this Entra joined Windows PC.
.DESCRIPTION
    Run on the PC through a trusted administrator channel. Supply the public
    client ID of the Kafes registration approved for RDP by your organization.
    Reads only public certificate data. No client secrets or user certificates.
#>
param([Parameter(Mandatory = $true)][Guid]$ClientId)

$ErrorActionPreference = 'Stop'
if ($ClientId -eq [Guid]::Empty) { throw 'Supply the approved Kafes client ID.' }

$now = Get-Date
$leaf = Get-ChildItem -Path Cert:\LocalMachine\My |
    Where-Object {
        $_.Issuer -like 'CN=MS-Organization-P2P-Access*' -and
        $_.NotBefore -le $now -and $_.NotAfter -gt $now -and
        $_.EnhancedKeyUsageList.ObjectId -contains '1.3.6.1.5.5.7.3.1'
    } | Sort-Object NotBefore -Descending | Select-Object -First 1
if (-not $leaf) { throw 'No current Entra P2P server certificate on this PC.' }

$subject = $leaf.Subject
if ($subject -notmatch '(?:^|,\s*)CN=([0-9a-f-]{36})(?:,|$)') { throw 'No Entra device ID.' }
$device = [Guid]$Matches[1]
if ($subject -notmatch '(?:^|,\s*)DC=([0-9a-f-]{36})(?:,|$)') { throw 'No Entra tenant ID.' }
$tenant = [Guid]$Matches[1]

$issuers = @(Get-ChildItem -Path 'Cert:\LocalMachine\AAD Token Issuer' |
    Where-Object { $_.Subject -eq $leaf.Issuer -and $_.NotBefore -le $now -and $_.NotAfter -gt $now })
if ($issuers.Count -ne 1) { throw 'Expected one current Entra P2P issuer for this PC.' }

$public = @{
    pc = $env:COMPUTERNAME
    client = $ClientId.ToString()
    tenant = $tenant.ToString()
    device = $device.ToString()
    issuer = [Convert]::ToBase64String($issuers[0].RawData)
} | ConvertTo-Json -Compress
[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($public))
