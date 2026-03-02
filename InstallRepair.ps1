# ============================================
# SCRIPT 2 — Repair + Install KB (Summary + Interactive)
# Windows 11 23H2+ / Silent-capable / Ninja RMM
# Logs: C:\Temp\NinjaKBLogs\Install.log
#
# Exit Codes:
#   0  = Installed OK
#   10 = Already installed
#   20 = Download failed
#   30 = Install failed
#   31 = Reboot pending
#   40 = Unrecoverable CBS corruption
#   99 = Missing parameters / Unknown error / DISM needs elevation
# ============================================

param(
    [string]$KB  = "",
    [string]$URL = ""
)

# Try to ensure we can run even on restricted systems (current process only)
try {
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue
} catch {
    # ignore – if policy is locked by GPO, this just fails silently
}

$ErrorActionPreference = "SilentlyContinue"

# --- Setup log folder ---
$LogDir = "C:\Temp\NinjaKBLogs"
if (!(Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$Log = Join-Path $LogDir "Install.log"

function Write-Log {
    param([string]$msg)
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$timestamp`t$msg" | Out-File -FilePath $Log -Append -Encoding UTF8
}

Write-Log "=== Install/Repair Script Started ==="

# --- Parameter handling: named, positional, then interactive ---

# Fallback to positional args if script is called like:
#   .\InstallRepair.ps1 KB5034765 https://...
if (-not $KB -and $args.Count -ge 1) {
    $KB = $args[0]
}
if (-not $URL -and $args.Count -ge 2) {
    $URL = $args[1]
}

# Interactive prompts only if still missing (for manual use / double-click)
if (-not $KB) {
    $KB = Read-Host "Enter the KB number (example: KB5034765)"
}
if ($KB -and $KB -notmatch "^KB") {
    $KB = "KB$KB"
}

if (-not $URL) {
    $URL = Read-Host "Enter the direct .msu download URL for ${KB}"
}

Write-Log "DEBUG: Effective parameters -> KB='${KB}' URL='${URL}'"

# --- Summary variables ---
$Summary_OS     = "Unknown"
$Summary_Action = "None"
$Summary_Result = "Unknown"
$Summary_Reboot = "No"

# --- OS Info ---
$os = Get-CimInstance Win32_OperatingSystem
$Summary_OS = "$($os.Caption) Build $($os.BuildNumber)"
Write-Log "OS: $Summary_OS"

# --- Pending reboot check ---
if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
    $Summary_Reboot = "Yes"
    $Summary_Result = "Blocked by pending reboot"
    Write-Log "Pending Reboot: Yes - aborting."
    Write-Log "Summary: OS: $Summary_OS | Action: None | Result: Blocked by pending reboot | Reboot: Yes"
    exit 31
}

# --- Validate parameters one last time ---
if ([string]::IsNullOrWhiteSpace($KB) -or [string]::IsNullOrWhiteSpace($URL)) {
    $Summary_Result = "Missing KB or URL parameter"
    Write-Log "ERROR: KB and URL parameters are required."
    Write-Log "Summary: OS: $Summary_OS | Action: None | Result: Missing KB/URL | Reboot: No"
    exit 99
}

$Summary_Action = "Repair + Install ${KB}"
Write-Log "Target KB: ${KB}"
Write-Log "Download URL: ${URL}"

# --- Repair Phase ---
Write-Log "Repair Phase: Resetting Windows Update services..."

Stop-Service wuauserv -Force -ErrorAction SilentlyContinue
Stop-Service bits     -Force -ErrorAction SilentlyContinue
Stop-Service cryptsvc -Force -ErrorAction SilentlyContinue

Remove-Item "C:\Windows\SoftwareDistribution" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "C:\Windows\System32\catroot2"   -Recurse -Force -ErrorAction SilentlyContinue

Start-Service wuauserv -ErrorAction SilentlyContinue
Start-Service bits     -ErrorAction SilentlyContinue
Start-Service cryptsvc -ErrorAction SilentlyContinue

Write-Log "Repair Phase: Services reset."

# --- DISM Repair ---
Write-Log "Repair Phase: Running DISM /restorehealth..."
dism /online /cleanup-image /restorehealth | Out-Null
$exit = $LASTEXITCODE

if ($exit -ne 0) {

    # 740 = ERROR_ELEVATION_REQUIRED (not running as admin)
    if ($exit -eq 740) {
        $Summary_Result = "DISM failed (elevation required)"
        Write-Log "DISM exit code 740: ERROR_ELEVATION_REQUIRED – run this script as Administrator."
        Write-Log "Summary: OS: $Summary_OS | Action: Repair | Result: DISM needs elevation | Reboot: No"
        exit 99
    }

    # Other non-zero = real servicing failure
    $Summary_Result = "Unrecoverable CBS corruption (DISM failed)"
    Write-Log "DISM failed with exit code ${exit}"
    Write-Log "Summary: OS: $Summary_OS | Action: Repair | Result: CBS Corruption | Reboot: No"
    exit 40
}

Write-Log "Repair Phase: DISM completed successfully."

# --- Check if KB is already installed AFTER repair ---
$existing = Get-HotFix -Id $KB -ErrorAction SilentlyContinue
if ($existing) {
    $Summary_Result = "Already installed"
    Write-Log "KB ${KB} already installed. No action needed."
    Write-Log "Summary: OS: $Summary_OS | Action: None | Result: Already installed | Reboot: No"
    exit 10
}

# --- Download KB ---
Write-Log "Download Phase: Downloading ${KB}..."

$tempDir  = "C:\Temp"
$tempPath = Join-Path $tempDir "${KB}.msu"
if (!(Test-Path $tempDir)) {
    New-Item -Path $tempDir -ItemType Directory -Force | Out-Null
}

try {
    Invoke-WebRequest -UseBasicParsing -Uri $URL -OutFile $tempPath
}
catch {
    $Summary_Result = "Download failed"
    Write-Log "Download failed for ${KB}: $($_.Exception.Message)"
    Write-Log "Summary: OS: $Summary_OS | Action: Install ${KB} | Result: Download failed | Reboot: No"
    exit 20
}

Write-Log "Download Phase: Completed. File: $tempPath"

# --- Install KB silently ---
Write-Log "Install Phase: Installing ${KB} via WUSA..."

$proc = Start-Process wusa.exe -ArgumentList "`"$tempPath`" /quiet /norestart" -WindowStyle Hidden -Wait -PassThru

Write-Log "WUSA Exit Code: $($proc.ExitCode)"

switch ($proc.ExitCode) {
    0 {
        $Summary_Result = "Installed OK"
        Write-Log "Install Phase: KB ${KB} installed successfully."
        Write-Log "Summary: OS: $Summary_OS | Action: Install ${KB} | Result: Installed OK | Reboot: No"
        exit 0
    }
    3010 {
        $Summary_Result = "Installed OK (Reboot required)"
        $Summary_Reboot = "Yes"
        Write-Log "Install Phase: KB ${KB} installed, reboot required."
        Write-Log "Summary: OS: $Summary_OS | Action: Install ${KB} | Result: Installed OK (Pending reboot) | Reboot: Yes"
        exit 0
    }
    default {
        $Summary_Result = "Install failed"
        Write-Log "Install Phase: KB ${KB} installation failed with code $($proc.ExitCode)."
        Write-Log "Summary: OS: $Summary_OS | Action: Install ${KB} | Result: Failed | Reboot: No"
        exit 30
    }
}