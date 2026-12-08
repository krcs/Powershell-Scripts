<#
.SYNOPSIS
Makes the YubiKey OpenPGP card available to gpg again. Fix for Yubikey/GPG/OpenVPN.

.DESCRIPTION
Works in steps and stops at the first one that helps:
  1. Test: if gpg --card-status already works, do nothing.
  2. Restart scdaemon (gpgconf --kill scdaemon) and test again.
  3. Warn about Remote Desktop sessions that may hold the card.
  4. Full reset: remove stale smart card devices, restart the YubiKey reader,
     restart gpg-agent and test again. Needs admin; the script asks for elevation itself.

.PARAMETER Full
Skip steps 1-2 and go straight to the full reset.

.PARAMETER RestartSCardSvr
In the full reset, also restart the Windows Smart Card service.

.LINK
https://github.com/krcs/Powershell-Scripts
#>
param(
    [switch]$Full,
    [switch]$RestartSCardSvr,
    [int]$TimeoutSec = 15,
    [switch]$PauseAtEnd   # used when the script relaunches itself elevated in a new window
)

function Test-Card {
    $out = gpg --card-status 2>&1
    if ($LASTEXITCODE -eq 0) {
        $out | Select-Object -First 4 | Write-Host
        return $true
    }
    Write-Host "  gpg --card-status: $($out | Select-Object -First 1)" -ForegroundColor Yellow
    return $false
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $Full) {
    # 1. Maybe there is nothing to fix.
    Write-Host "[1] Testing the card..."
    if (Test-Card) { Write-Host "Card OK." -ForegroundColor Green; exit 0 }

    # 2. Most common fix: scdaemon holds a stale reader handle (after sleep or replugging the key).
    Write-Host "[2] Restarting scdaemon..."
    gpgconf --kill scdaemon
    Start-Sleep -Seconds 1
    if (Test-Card) { Write-Host "Fixed by restarting scdaemon." -ForegroundColor Green; exit 0 }
}

# 3. Remote Desktop with smart card redirection shares the YubiKey with the remote server.
$rdp = @(Get-Process mstsc -ErrorAction SilentlyContinue)
if ($rdp) {
    Write-Host "[3] Warning: $($rdp.Count) Remote Desktop session(s) open. If they redirect smart cards," -ForegroundColor Yellow
    Write-Host "    they hold the YubiKey and gpg cannot use it. Close them if the reset below does not help." -ForegroundColor Yellow
}

# 4. Full reset needs admin: relaunch elevated if necessary.
if (-not (Test-Admin)) {
    Write-Host "[4] Full reset needs admin rights, asking for elevation..."
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Full', '-TimeoutSec', $TimeoutSec)
    if ($RestartSCardSvr) { $argList += '-RestartSCardSvr' }
    $argList += '-PauseAtEnd'
    $p = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -Verb RunAs -Wait -PassThru
    exit $p.ExitCode
}

Write-Host "[4] Full reset..."
$ErrorActionPreference = 'Stop'
try {
    # pnputil is 64-bit only; a 32-bit PowerShell must reach it through Sysnative.
    $pnputilExe = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        "$env:SystemRoot\Sysnative\pnputil.exe" } else { "$env:SystemRoot\System32\pnputil.exe" }
    function pnputil { & $pnputilExe @args; if ($LASTEXITCODE) { throw "pnputil $args failed ($LASTEXITCODE)" } }

    # Stop scdaemon and gpg-agent so nothing holds the card while the devices are reset.
    gpgconf --kill scdaemon
    gpgconf --kill gpg-agent
    Get-Process scdaemon -ErrorAction SilentlyContinue | Stop-Process -Force

    # Remove leftover (non-present) smart card devices. Present devices are left alone.
    Get-PnpDevice -Class SmartCardFilter, SmartCard -ErrorAction SilentlyContinue |
        Where-Object { -not $_.Present } |
        ForEach-Object {
            Write-Host "  Removing stale device: $($_.InstanceId)"
            pnputil /remove-device "$($_.InstanceId)" | Out-Null
        }

    if ($RestartSCardSvr) {
        Write-Host "  Restarting Smart Card service"
        Restart-Service SCardSvr -Force
    }

    # Restart only the YubiKey CCID reader (Yubico VID 1050).
    $readers = Get-PnpDevice -Class SmartCardReader -PresentOnly |
        Where-Object { $_.InstanceId -like 'USB\VID_1050*' }
    if (-not $readers) { throw "No YubiKey CCID reader found. Is the key plugged in and is CCID enabled?" }
    foreach ($r in $readers) {
        Write-Host "  Restarting reader: $($r.FriendlyName)"
        pnputil /restart-device "$($r.InstanceId)" | Out-Null
    }
    pnputil /scan-devices | Out-Null

    # Wait until Windows lists the reader with a card in it again.
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        Start-Sleep -Milliseconds 500
        $ready = $null -ne (certutil -scinfo -silent 2>$null | Select-String 'SCARD_STATE_PRESENT')
    } until ($ready -or (Get-Date) -gt $deadline)
    if (-not $ready) { throw "Reader did not come back within $TimeoutSec s." }

    # Let Windows finish reading the new card, then start the agent and test, retrying scdaemon.
    Start-Sleep -Seconds 3
    $ErrorActionPreference = 'Continue'
    gpg-connect-agent /bye 2>$null | Out-Null
    for ($try = 1; $try -le 3; $try++) {
        if (Test-Card) { Write-Host "Fixed by full reset." -ForegroundColor Green; $code = 0; return }
        gpgconf --kill scdaemon
        Start-Sleep -Seconds 2
    }
    throw "OpenPGP card still not available. Close Remote Desktop sessions and other smart card apps, then run again."
}
catch {
    Write-Host "ERROR: $_" -ForegroundColor Red
    $code = 1
}
finally {
    if ($PauseAtEnd) { Read-Host "Press Enter to close" | Out-Null }
    exit $code
}
