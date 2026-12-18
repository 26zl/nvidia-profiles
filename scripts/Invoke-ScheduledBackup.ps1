#Requires -Version 5.1

<#
.SYNOPSIS
    Runs the backup for the scheduled task, with a log and a notification on failure.

.DESCRIPTION
    Register-BackupTask.ps1 sets up a scheduled task that runs this script once a week.

    The script runs Export-NvidiaProfiles.ps1 -Commit in a separate PowerShell process,
    so the export, commit and push work exactly as from a terminal, and appends all of
    its output to a log file. A scheduled task has no window, so when the backup fails
    the script shows a Windows notification with the reason and the log's path, and
    exits with 1.

    The notification needs Windows PowerShell 5.1, which the scheduled task uses. In
    PowerShell 7 the script still logs the failure but shows no notification.

.PARAMETER LogPath
    The log file. By default %LOCALAPPDATA%\nvidia-profiles\backup.log, outside the
    repository. Once it grows past 1 MB, only its last 2000 lines are kept.

.EXAMPLE
    .\scripts\Invoke-ScheduledBackup.ps1

    Runs the same backup as the scheduled task.
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string] $LogPath = (Join-Path $env:LOCALAPPDATA 'nvidia-profiles\backup.log')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Show-FailureNotification {
    param([Parameter(Mandatory)] [string] $Message)

    # Only Windows PowerShell 5.1 can load these Windows Runtime types. The app ID is
    # Windows PowerShell's own, so nothing has to be registered.
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $title = [System.Security.SecurityElement]::Escape('NVIDIA profile backup failed')
        $body = [System.Security.SecurityElement]::Escape($Message)
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast><visual><binding template=""ToastGeneric""><text>$title</text><text>$body</text></binding></visual></toast>")
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
    }
    catch {
        Write-Warning "Could not show a notification: $_"
    }
}

$exportScript = Join-Path $PSScriptRoot 'Export-NvidiaProfiles.ps1'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

$logDir = Split-Path -Parent $LogPath
if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
if ((Test-Path -LiteralPath $LogPath -PathType Leaf) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
    $tail = @(Get-Content -LiteralPath $LogPath -Tail 2000 -Encoding UTF8)
    [System.IO.File]::WriteAllLines($LogPath, [string[]]$tail, $utf8NoBom)
}

# The export runs in its own process, which exits with 0 or 1. On failure it writes the
# message on one line after $failureMarker, because PowerShell wraps its error output.
$failureMarker = 'BACKUP FAILED: '
$command = "try { & '$($exportScript.Replace("'", "''"))' -Commit; exit 0 } " +
    "catch { [Console]::Error.WriteLine('$failureMarker' + `$_.Exception.Message); exit 1 }"
$powershellExe = (Get-Process -Id $PID).Path
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $output = @(& $powershellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>&1)
    $exitCode = $LASTEXITCODE
}
finally {
    $ErrorActionPreference = $previousPreference
}

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===")
foreach ($item in $output) {
    $text = "$item".TrimEnd()
    if ($text) {
        $lines.Add($text)
    }
}
if ($exitCode -eq 0) {
    $lines.Add('Result: OK')
}
else {
    $lines.Add("Result: FAILED (exit code $exitCode)")
}
[System.IO.File]::AppendAllText($LogPath, (($lines -join [Environment]::NewLine) + [Environment]::NewLine), $utf8NoBom)

if ($exitCode -ne 0) {
    $reason = $output |
        ForEach-Object { "$_" } |
        Where-Object { $_.StartsWith($failureMarker) } |
        Select-Object -Last 1
    if ($reason) {
        $reason = $reason.Substring($failureMarker.Length).Trim()
    }
    else {
        $reason = "The export exited with code $exitCode."
    }
    Write-Warning "The backup failed: $reason"
    if ($reason.Length -gt 250) {
        $reason = $reason.Substring(0, 247) + '...'
    }
    Show-FailureNotification -Message "$reason Log: $LogPath"
    exit 1
}
exit 0
