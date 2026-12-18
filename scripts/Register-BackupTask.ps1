#Requires -Version 5.1

<#
.SYNOPSIS
    Sets up a weekly scheduled task that backs up the NVIDIA profiles, or removes it.

.DESCRIPTION
    The task runs scripts\Invoke-ScheduledBackup.ps1 once a week as you, without a window
    and without administrator rights. That script runs Export-NvidiaProfiles.ps1 -Commit,
    so the backup is committed and pushed, writes a log to
    %LOCALAPPDATA%\nvidia-profiles\backup.log and shows a Windows notification when the
    backup fails.

    The task only runs while you are signed in, because git needs your saved GitHub
    sign-in. If the PC is off or you are signed out at the planned time, the task runs as
    soon as possible afterwards, once a network connection is up. It waits up to five
    minutes for the repository folder, in case it is on a drive that is attached after
    sign-in.

    Running the script again replaces the task with the new settings. Run it again after
    moving the repository.

.PARAMETER DayOfWeek
    The day the task runs. Default: Sunday.

.PARAMETER At
    The time of day, as HH:mm. Default: 20:00.

.PARAMETER TaskName
    The task's name in Task Scheduler. Default: NVIDIA profile backup.

.PARAMETER Unregister
    Remove the task instead of setting it up.

.EXAMPLE
    .\scripts\Register-BackupTask.ps1

    Backs up every Sunday at 20:00.

.EXAMPLE
    .\scripts\Register-BackupTask.ps1 -DayOfWeek Wednesday -At 18:30

.EXAMPLE
    .\scripts\Register-BackupTask.ps1 -Unregister
#>
[CmdletBinding()]
param(
    [System.DayOfWeek] $DayOfWeek = [System.DayOfWeek]::Sunday,

    [ValidatePattern('^([01]?\d|2[0-3]):[0-5]\d$')]
    [string] $At = '20:00',

    [ValidateNotNullOrEmpty()]
    [string] $TaskName = 'NVIDIA profile backup',

    [switch] $Unregister
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Status {
    param([Parameter(Mandatory)] [string] $Message)
    Write-Information -MessageData $Message -InformationAction Continue
}

if ($Unregister) {
    if (Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false
        Write-Status "Removed the scheduled task '$TaskName'."
    }
    else {
        Write-Status "There is no scheduled task named '$TaskName'."
    }
    return
}

$runner = Join-Path $PSScriptRoot 'Invoke-ScheduledBackup.ps1'
if (-not (Test-Path -LiteralPath $runner -PathType Leaf)) {
    throw "'$runner' is missing."
}

$systemDir = [Environment]::GetFolderPath('System')
$conhost = Join-Path $systemDir 'conhost.exe'
$powershell = Join-Path $systemDir 'WindowsPowerShell\v1.0\powershell.exe'

# conhost --headless runs without a window, so nothing takes the focus from a game. The
# command waits for the script in case its drive is attached after sign-in.
$quotedRunner = $runner.Replace("'", "''")
$command = "`$s = '$quotedRunner'; for (`$i = 0; `$i -lt 30 -and -not (Test-Path -LiteralPath `$s); `$i++) { Start-Sleep -Seconds 10 }; & `$s; exit `$LASTEXITCODE"
$arguments = "--headless `"$powershell`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$command`""

$action = New-ScheduledTaskAction -Execute $conhost -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DayOfWeek -At ([datetime]$At)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
    -LogonType Interactive -RunLevel Limited
$description = "Backs up the NVIDIA driver profiles into $(Split-Path -Parent $PSScriptRoot) and pushes them with git. " +
    'Set up by scripts\Register-BackupTask.ps1, which also removes it (-Unregister).'

$task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description $description
Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -InputObject $task -Force | Out-Null

$info = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName | Get-ScheduledTaskInfo
Write-Status "Scheduled '$TaskName': every $DayOfWeek at $At. Next run: $($info.NextRunTime)."
Write-Status "Log: $(Join-Path $env:LOCALAPPDATA 'nvidia-profiles\backup.log')"
Write-Status "Start it now with: Start-ScheduledTask -TaskName '$TaskName'"
