# Disable-AutoWindowsUpdateButAllowMSU.ps1
# Run as Administrator

$ErrorActionPreference = "Stop"

# Require admin
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent()
)

if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this script from an elevated PowerShell session."
}

$WUKey = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
$AUKey = "$WUKey\AU"

New-Item -Path $AUKey -Force | Out-Null

# Strong mode: disable Automatic Updates.
# This stops Windows from automatically checking/downloading/installing updates.
New-ItemProperty `
    -Path $AUKey `
    -Name "NoAutoUpdate" `
    -PropertyType DWord `
    -Value 1 `
    -Force | Out-Null

# Also set notify-before-download as a fallback policy behavior.
New-ItemProperty `
    -Path $AUKey `
    -Name "AUOptions" `
    -PropertyType DWord `
    -Value 2 `
    -Force | Out-Null

# Prevent unexpected auto-reboot if something was already pending.
New-ItemProperty `
    -Path $AUKey `
    -Name "NoAutoRebootWithLoggedOnUsers" `
    -PropertyType DWord `
    -Value 1 `
    -Force | Out-Null

# Do NOT disable these services. Manual .msu installation may need them.
foreach ($svc in @("wuauserv", "bits", "TrustedInstaller")) {
    try {
        Set-Service -Name $svc -StartupType Manual -ErrorAction SilentlyContinue
    } catch {}
}

gpupdate /target:computer /force | Out-Null

Write-Host "Automatic Windows Updates are disabled by policy."
Write-Host "Manual .msu installation remains possible."
Write-Host "Reboot recommended for policy to fully apply."
