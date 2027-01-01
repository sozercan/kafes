# Usage: test-setup.ps1 PROGRAM
# Sets up Kafes Helper on this PC, reaches Remote Desktop through its tunnel, and removes it again.
# Only for a PC that goes away afterwards, as this turns on Remote Desktop.
param([Parameter(Mandatory)] [string] $Program)
$ErrorActionPreference = 'Stop'

$hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
$folder = "$env:ProgramFiles\Kafes Helper"
$helper = "$folder\Kafes Helper.exe"
$tailcat = "$folder\tailcat.exe"
$work = New-Item -ItemType Directory (Join-Path ([IO.Path]::GetTempPath()) "kafes-setup-$PID")

function Assert([bool] $Condition, [string] $Problem) { if (-not $Condition) { throw $Problem } }
function Invoke-Program([string] $Path) {
    # Without a pipe, PowerShell does not wait for a program with a window.
    $output = & $Path @args | Out-String
    Assert ($LASTEXITCODE -eq 0) "$Path $args ended with ${LASTEXITCODE}: $output"
    $output.Trim()
}
function Wait-Until([string] $What, [scriptblock] $Condition) {
    foreach ($attempt in 1..60) {
        if (& $Condition) { return }
        Start-Sleep 1
    }
    throw "Timed out waiting for $What"
}
# Asks for a Remote Desktop connection, and returns whether something that speaks it answers.
function Test-RemoteDesktop([int] $Port) {
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $client.Connect('127.0.0.1', $Port)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 15000
        [byte[]] $request = 3, 0, 0, 19, 14, 0xE0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0
        $stream.Write($request, 0, $request.Length)
        $stream.ReadByte() -eq 3
    } catch {
        Write-Host "No answer yet: $_"
        $false
    } finally {
        $client.Dispose()
    }
}

$before = [IO.File]::ReadAllText($hosts)
Assert ($before -notmatch '(?m)^[^#\r\n]*\slocalhost\b') 'The hosts file names localhost already'

# People open the download in a folder where anything can be. Windows could not load this one.
Copy-Item $Program "$work\KafesHelperSetup.exe"
$Program = "$work\KafesHelperSetup.exe"
Set-Content "$work\wtsapi32.dll" 'Not a DLL'
Invoke-Program $Program install --quiet
Assert ([IO.File]::ReadAllText($hosts).Contains('127.0.0.1 localhost')) 'The hosts file does not name localhost'

# What Kafes asks for in the session of its user. It answers in a file.
$session = "$folder\KafesHelper.exe"
Invoke-Program $session apps "$work\apps.json" large | Out-Null
$apps = Get-Content "$work\apps.json" -Raw | ConvertFrom-Json
Assert ($apps.AppID -contains 'Microsoft.Windows.Explorer') "File Explorer is missing: $($apps.AppID)"
$icons = @($apps | Where-Object Icon)
Assert ($icons.Count -ge $apps.Count / 2) "Only $($icons.Count) of $($apps.Count) apps have an icon"
foreach ($id in 'Microsoft.Windows.Explorer', 'Microsoft.Windows.ControlPanel') {
    Assert ($icons.AppID -contains $id) "$id has no icon"
}
Add-Type -AssemblyName System.Drawing
foreach ($app in $icons) {
    $image = [Drawing.Image]::FromStream([IO.MemoryStream]::new([Convert]::FromBase64String($app.Icon)))
    Assert ([Math]::Max($image.Width, $image.Height) -le 96) "The icon of $($app.Name) has $($image.Width) pixels"
}
Invoke-Program $session sessions "$work\sessions.txt" | Out-Null
$answer = Get-Content "$work\sessions.txt" -Raw
Assert ($answer -match '^OK( quiet)?( \d+)*$') "The answer about sessions is $answer"
Invoke-Program $session sign-out "$work\sessions.txt" 99999 | Out-Null
Assert ((Get-Content "$work\sessions.txt" -Raw) -eq $answer) 'It signed somebody out'
Set-Content "$work\files.txt" $hosts, $helper
Invoke-Program $session clipboard "$work\files.txt" | Out-Null
Assert ((Get-Content "$work\files.txt" -Raw) -eq 'OK') "The clipboard answers $(Get-Content "$work\files.txt" -Raw)"
Add-Type -AssemblyName System.Windows.Forms
$dropped = @([Windows.Forms.Clipboard]::GetFileDropList())
Assert (($dropped -join '|') -eq "$hosts|$helper") "The clipboard has $($dropped -join ', ')"
# There is no Kafes at the other end.
Invoke-Program $session notifications "$work\notifications.txt" 7 | Out-Null
Assert ((Get-Content "$work\notifications.txt" -Raw) -ne 'OK') 'Something takes notifications'

$env:APPDATA = $env:LOCALAPPDATA = "$work"
& $tailcat genkey --client --key=client-default
Assert ($LASTEXITCODE -eq 0) 'There is no key'
$key = Invoke-Program $tailcat printpub
Invoke-Program $helper allow $key
$address = (Invoke-Program $helper pairing-code).Split('#')[0]
$forward = Start-Process $tailcat 'forward', $address, '13389:3389' -PassThru -NoNewWindow
try {
    Wait-Until 'Remote Desktop through the tunnel' { Test-RemoteDesktop 13389 }
} finally {
    Stop-Process $forward
}

# Tailcat would ask the DNS server for localhost, so there must be no tunnel.
[IO.File]::WriteAllText($hosts, $before)
Restart-Service KafesTunnel
Wait-Until 'the tunnel to notice the hosts file' {
    (Get-Content "$folder\Tunnel\problem.txt" -Raw -ErrorAction SilentlyContinue) -match 'localhost'
}
Assert (-not (Get-Process tailcat -ErrorAction SilentlyContinue)) 'Tailcat runs without a safe localhost'

Invoke-Program $Program install --quiet
Wait-Until 'the tunnel after an update' { Get-Process tailcat -ErrorAction SilentlyContinue }
Invoke-Program $Program uninstall --quiet
Assert ([IO.File]::ReadAllText($hosts).TrimEnd() -eq $before.TrimEnd()) 'The hosts file is not as before'
Assert (-not (Get-Service KafesTunnel -ErrorAction SilentlyContinue)) 'The service is still there'
Assert (-not (Test-Path $folder)) "Something is left in ${folder}: $(Get-ChildItem $folder -Recurse -ErrorAction SilentlyContinue)"
Write-Host 'Kafes Helper works, and is gone again.'
