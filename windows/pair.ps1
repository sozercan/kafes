<#
.SYNOPSIS
    Produce a single secret Kafes pairing for this Entra joined Tailcat PC.
.DESCRIPTION
    Optional issuer pinning. Kafes also accepts the ordinary Tailcat address.
    Run on the trusted PC. Supply the path to Tailcat's protected address file
    or paste the address at the masked prompt. Transfer the output privately.
    Never use the server's private key file or publish the pairing in logs.
#>
param([string]$AddressFile = $env:TAILCAT_ADDR_FILE)

$ErrorActionPreference = 'Stop'
$identity = & (Join-Path $PSScriptRoot 'entra.ps1')
if ($AddressFile) {
    $address = "$(Get-Content -LiteralPath $AddressFile -Raw)".Trim()
} else {
    $secret = Read-Host 'Tailcat address (tc...)' -AsSecureString
    $address = [PSCredential]::new('Tailcat', $secret).GetNetworkCredential().Password.Trim()
}
if ($address -cnotmatch '^tc[A-Za-z0-9_-]{1,4094}$' -or !$identity) {
    throw 'Expected a Tailcat address and this PC''s Entra identity.'
}
"$address#$identity"
