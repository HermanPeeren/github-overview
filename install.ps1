<#
    Installs GitHub Overview for the current user:
      - a "GitHub Overview" shortcut on the desktop (refresh now and open the page),
      - the same shortcut in the Startup folder (opens the page when you log in),
      - a scheduled task that regenerates the page every 15 minutes in the background.

    Run again after moving the folder. Use -Uninstall to remove all three.
#>
param(
    [switch]$Uninstall,
    [int]$IntervalMinutes = 15
)

$ErrorActionPreference = 'Stop'

$script    = Join-Path $PSScriptRoot 'GitHubOverview.ps1'
$name      = 'GitHub Overview'
$taskName  = 'GitHub Overview refresh'
$shortcuts = @(
    (Join-Path ([Environment]::GetFolderPath('Desktop')) "$name.lnk"),
    (Join-Path ([Environment]::GetFolderPath('Startup')) "$name.lnk")
)
$powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

if ($Uninstall) {
    foreach ($s in $shortcuts) {
        if (Test-Path $s) { Remove-Item $s; "Removed $s" }
    }
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        "Removed scheduled task '$taskName'"
    }
    return
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    throw 'GitHub CLI (gh) not found. Install it from https://cli.github.com and run: gh auth login'
}

$ws = New-Object -ComObject WScript.Shell
foreach ($s in $shortcuts) {
    $lnk = $ws.CreateShortcut($s)
    $lnk.TargetPath       = $powershell
    $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
    $lnk.WorkingDirectory = $PSScriptRoot
    $lnk.IconLocation     = "$env:SystemRoot\System32\shell32.dll,14"
    $lnk.WindowStyle      = 7   # minimized
    $lnk.Description      = 'Open issues and pull requests on GitHub'
    $lnk.Save()
    "Created $s"
}

# conhost --headless runs PowerShell without any window flashing up.
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
    -Argument "--headless `"$powershell`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -NoOpen" `
    -WorkingDirectory $PSScriptRoot
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$null = Register-ScheduledTask -TaskName $taskName -Force `
    -Description "Regenerates $(Join-Path $PSScriptRoot 'overview.html') every $IntervalMinutes minutes" `
    -Action $action -Trigger $trigger -Settings $settings -Principal $principal
"Registered scheduled task '$taskName' (every $IntervalMinutes minutes)"
