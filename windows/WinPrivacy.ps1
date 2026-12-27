<#
.SYNOPSIS
    WinPrivacyCleanup.ps1 v1.5.0 — Edge / OneDrive / bloatware removal + deep telemetry shutdown.
.DESCRIPTION
    Hybrid build: stability of v1.3.0 + aggression of v1.4.0.
    Run as Administrator under the account whose HKCU you want to tweak.

    Switches:
      -SkipRestorePoint     skip restore point creation
      -BlockHosts           block telemetry domains via hosts (Defender may flag)
      -KeepWebView2Updater  preserve edgeupdate/edgeupdatem for WebView2
      -RemoveAsusUtils      also remove ASUS PC Assistant & Intelligo AI
      -UseTrustedInstaller  download NtObjectManager & force-remove stubborn Edge
      -Yes                  unattended mode

.EXAMPLE
    .\WinPrivacyCleanup.ps1 -UseTrustedInstaller -BlockHosts -Yes
.EXAMPLE
    .\WinPrivacyCleanup.ps1 -KeepWebView2Updater -Yes

.NOTES
    Save as UTF-8 with BOM for Windows PowerShell 5.1.
    Idempotent — safe to re-run after major Windows updates.
    WARNING: By default Edge update services/tasks are permanently deleted.
             Use -KeepWebView2Updater to keep WebView2 auto-updates alive.
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$SkipRestorePoint,
    [switch]$BlockHosts,
    [switch]$KeepWebView2Updater,
    [switch]$RemoveAsusUtils,
    [switch]$UseTrustedInstaller,
    [switch]$Yes
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$ScriptVersion         = '1.5.0-hybrid'
$StartTime             = Get-Date
$script:StatOK   = 0
$script:StatWarn = 0
$script:StatFail = 0
$script:Step     = 0
$script:StepTotal = 10

#region ── Admin check & logging ──────────────────────────────────────────────
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'Please run PowerShell as Administrator.' -ForegroundColor Red
    exit 1
}

$LogDir  = if ($PSScriptRoot) { $PSScriptRoot } else { [Environment]::GetFolderPath('Desktop') }
$LogFile = Join-Path $LogDir ('WinPrivacyCleanup_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $LogFile | Out-Null

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','OK','WARN','FAIL')][string]$Level = 'INFO')
    $tag   = switch ($Level) { 'OK' {' OK '} 'WARN' {'WARN'} 'FAIL' {'FAIL'} default {'INFO'} }
    $color = switch ($Level) { 'OK' {'Green'} 'WARN' {'Yellow'} 'FAIL' {'Red'} default {'DarkGray'} }
    Write-Host (Get-Date -Format 'HH:mm:ss') -ForegroundColor DarkGray -NoNewline
    Write-Host " [$tag] " -ForegroundColor $color -NoNewline
    Write-Host $Message
    switch ($Level) {
        'OK'   { $script:StatOK++ }
        'WARN' { $script:StatWarn++ }
        'FAIL' { $script:StatFail++ }
    }
}

function Section {
    param([string]$Title)
    $script:Step++
    $label = ' [{0}/{1}] {2} ' -f $script:Step, $script:StepTotal, $Title
    $pad   = [Math]::Max(2, 68 - $label.Length)
    Write-Host ''
    Write-Host ('──' + $label + ('─' * $pad)) -ForegroundColor Cyan
}
#endregion

#region ── Helpers ────────────────────────────────────────────────────────────
function Set-RegValue {
    param(
        [string]$Path,
        [string]$Name,
        $Value,
        [ValidateSet('DWord','String','ExpandString','QWord')][string]$Type = 'DWord'
    )
    try {
        if (-not (Test-Path $Path)) {
            New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
    } catch {
        try {
            Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $Type -ErrorAction Stop
        } catch {
            Write-Log "Access denied: $Path\$Name — check branch ACL: $($_.Exception.Message)" 'WARN'
            return
        }
    }
    try {
        $v = Get-ItemPropertyValue -Path $Path -Name $Name -ErrorAction Stop
        if ("$v" -eq "$Value") {
            Write-Log "$Path -> $Name = $Value" 'OK'
        } else {
            Write-Log "$Path\$Name is '$v', expected '$Value' (branch protected?)" 'WARN'
        }
    } catch {
        Write-Log "Could not verify $Path\$Name" 'WARN'
    }
}

function Remove-AppxPackageSafe {
    param([string]$Name)
    $pkgs = Get-AppxPackage -Name $Name -AllUsers -ErrorAction SilentlyContinue |
            Where-Object { -not $_.NonRemovable -and $_.InstallLocation -notlike "$env:SystemRoot\SystemApps*" }
    foreach ($p in $pkgs) {
        try {
            Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop
            Write-Log "Package removed: $($p.Name)" 'OK'
        } catch {
            Write-Log "Failed to remove $($p.Name): $($_.Exception.Message)" 'WARN'
        }
    }
    if (-not $pkgs) { Write-Log "Package not found / protected (skip): $Name" }

    if ($null -eq $script:ProvCache) {
        $script:ProvCache = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
    }
    $script:ProvCache | Where-Object { $_.DisplayName -like $Name } | ForEach-Object {
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction Stop | Out-Null
            Write-Log "Provisioned removed: $($_.DisplayName)" 'OK'
        } catch {
            Write-Log "Provisioned $($_.DisplayName): $($_.Exception.Message)" 'WARN'
        }
    }
}

function Invoke-AsTrustedInstaller {
    param([string]$ScriptBlockText)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
            Write-Log 'Installing NuGet package provider...'
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser -ErrorAction Stop | Out-Null
        }
        if (-not (Get-Module -ListAvailable -Name NtObjectManager)) {
            Write-Log 'Downloading NtObjectManager from PSGallery...'
            Install-Module -Name NtObjectManager -Force -Scope CurrentUser -AllowClobber -ErrorAction Stop
        }
        Import-Module NtObjectManager -ErrorAction Stop
        Start-Service TrustedInstaller -ErrorAction Stop
        $tiProc = Get-NtProcess -Name TrustedInstaller.exe -ErrorAction Stop
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ScriptBlockText))
        $child = New-Win32Process "powershell.exe -NoProfile -WindowStyle Hidden -EncodedCommand $enc" `
                    -ParentProcess $tiProc -ErrorAction Stop
        $child.Process.Wait(30000) | Out-Null
        $child.Dispose()
        Write-Log 'TrustedInstaller cleanup block completed' 'OK'
    } catch {
        Write-Log "TrustedInstaller escalation failed: $($_.Exception.Message)" 'WARN'
    }
}

function Disable-ServiceSafe {
    param([string]$Name)
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { Write-Log "Service not present (skip): $Name"; return }
    try {
        if ($s.Status -ne 'Stopped') { Stop-Service -Name $Name -Force -ErrorAction Stop }
        Set-Service -Name $Name -StartupType Disabled -ErrorAction Stop
        Write-Log "Service disabled: $Name" 'OK'
    } catch {
        try {
            New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" `
                -Name 'Start' -Value 4 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
            Write-Log "Service $Name disabled via registry (Start=4), applies after reboot" 'OK'
        } catch {
            Write-Log "Service ${Name}: $($_.Exception.Message)" 'WARN'
        }
    }
}

function Remove-ServiceSafe {
    param([string]$Name)
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { Write-Log "Service not present (skip): $Name"; return }
    if ($s.Status -ne 'Stopped') { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
    $out = (& sc.exe delete $Name 2>&1) -join ' '
    switch ($LASTEXITCODE) {
        0       { Write-Log "Service deleted: $Name" 'OK' }
        1060    { Write-Log "Service not installed (skip): $Name" }
        1072    { Write-Log "Service $Name marked for deletion — finishes after reboot" 'WARN' }
        default { Write-Log "sc.exe delete ${Name} failed (code $LASTEXITCODE): $out" 'WARN' }
    }
}

function Disable-TaskSafe {
    param([string]$FullPath)
    $i = $FullPath.LastIndexOf('\')
    $taskPath = $FullPath.Substring(0, $i + 1)
    $taskName = $FullPath.Substring($i + 1)
    $t = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t) {
        try {
            $t | Disable-ScheduledTask -ErrorAction Stop | Out-Null
            Write-Log "Task disabled: $FullPath" 'OK'
        } catch {
            Write-Log "Task ${FullPath}: $($_.Exception.Message)" 'WARN'
        }
    } else {
        Write-Log "Task not found (skip): $FullPath"
    }
}

function Remove-TaskSafe {
    param([string]$NamePattern)
    $tasks = Get-ScheduledTask -TaskName $NamePattern -ErrorAction SilentlyContinue
    if (-not $tasks) { Write-Log "No tasks matching '$NamePattern' (skip)"; return }
    foreach ($t in $tasks) {
        try {
            $t | Unregister-ScheduledTask -Confirm:$false -ErrorAction Stop
            Write-Log "Task deleted: $($t.TaskPath)$($t.TaskName)" 'OK'
        } catch {
            Write-Log "Task $($t.TaskName): $($_.Exception.Message)" 'WARN'
        }
    }
}

function Remove-PathSafe {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            Write-Log "Removed: $Path" 'OK'
        } catch {
            Write-Log "Failed: $Path — $($_.Exception.Message)" 'WARN'
        }
    }
}
#endregion

#region ── Banner & confirmation ──────────────────────────────────────────────
Write-Host ''
Write-Host '  WinPrivacyCleanup ' -ForegroundColor Cyan -NoNewline
Write-Host "v$ScriptVersion · hybrid debloat & privacy hardening" -ForegroundColor DarkGray
Write-Host ('  ' + '─' * 62) -ForegroundColor DarkGray
Write-Host @'

  This will:
    * remove Microsoft Edge (ALL profiles / bookmarks / passwords — irreversibly)
    * delete Edge update services and scheduled tasks (unless -KeepWebView2Updater)
    * remove preinstalled bloatware and the OneDrive client
    * disable telemetry (registry, services, scheduled tasks, ETW), ads and background apps

  Untouched: WebView2, Store, Winget, drivers, personal OneDrive files.

'@ -ForegroundColor Yellow

if (-not $Yes -and (Read-Host 'Continue? (y/N)') -ne 'y') {
    Stop-Transcript
    exit 0
}
#endregion

#region ── 1. Restore point ───────────────────────────────────────────────────
Section 'Restore point'
if (-not $SkipRestorePoint) {
    try {
        Set-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' `
            'SystemRestorePointCreationFrequency' 0
        $enableParams = @{
            Namespace   = 'root/default'
            ClassName   = 'SystemRestore'
            MethodName  = 'Enable'
            Arguments   = @{ Drive = "$env:SystemDrive\" }
            ErrorAction = 'Stop'
        }
        Invoke-CimMethod @enableParams | Out-Null

        $rpParams = @{
            Namespace   = 'root/default'
            ClassName   = 'SystemRestore'
            MethodName  = 'CreateRestorePoint'
            Arguments   = @{ Description = 'Before WinPrivacyCleanup'; RestorePointType = 12; EventType = 100 }
            ErrorAction = 'Stop'
        }
        $r = Invoke-CimMethod @rpParams
        if ($r.ReturnValue -ne 0) { throw "SystemRestore returned code $($r.ReturnValue)" }
        Write-Log 'Restore point created' 'OK'
    } catch {
        Write-Log "Restore point not created: $($_.Exception.Message)" 'WARN'
        if ((Read-Host 'Continue WITHOUT a restore point? (y/N)') -ne 'y') {
            Stop-Transcript
            exit 1
        }
    }
} else {
    Write-Log 'Restore point skipped (-SkipRestorePoint)'
}
#endregion

#region ── 2. Microsoft Edge ──────────────────────────────────────────────────
Section 'Microsoft Edge removal'
Stop-Process -Name 'msedge','MicrosoftEdgeUpdate' -Force -ErrorAction SilentlyContinue

# 2.1 Classic uninstaller
foreach ($root in @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application",
                     "$env:ProgramFiles\Microsoft\Edge\Application")) {
    if (Test-Path $root) {
        Get-ChildItem $root -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $setup = Join-Path $_.FullName 'Installer\setup.exe'
            if (Test-Path $setup) {
                Write-Log "Classic uninstaller: $setup"
                Start-Process -FilePath $setup -ArgumentList '--uninstall','--system-level','--verbose-logging','--force-uninstall' -Wait
            }
        }
    }
}

# 2.2 MSIX/UWP + Deprovisioned/Staged cleanup
$edgeFamily = 'Microsoft.MicrosoftEdge.Stable_8wekyb3d8bbwe'
Set-RegValue "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Deprovisioned\$edgeFamily" '(Default)' '' 'String'

# Standard staged cleanup (works when ACL allows)
$stagedRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Staged'
if (Test-Path $stagedRoot) {
    Get-ChildItem $stagedRoot -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like 'Microsoft.MicrosoftEdge.Stable*' } |
        ForEach-Object {
            try {
                Remove-Item $_.PSPath -Recurse -Force -ErrorAction Stop
                Write-Log "Cleared staged Edge key: $($_.PSChildName)" 'OK'
            } catch {
                Write-Log "Could not clear staged key (needs -UseTrustedInstaller): $($_.PSChildName)" 'WARN'
            }
        }
}

# Aggressive TI-based purge for stubborn installs
if ($UseTrustedInstaller) {
    Write-Log 'Running TrustedInstaller Edge purge (-UseTrustedInstaller)...'
    $tiScript = @'
Stop-Process -Name 'msedge','MicrosoftEdgeUpdate' -Force -ErrorAction SilentlyContinue
$s = Get-ChildItem "${env:ProgramFiles(x86)}\Microsoft\Edge\Application*\Installer\setup.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($s) { Start-Process $s.FullName -ArgumentList '--uninstall --system-level --verbose-logging --force-uninstall' -Wait }
$stagedRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Staged'
$eolRoot    = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\EndOfLife\S-1-5-18'
Get-AppxPackage -AllUsers 'Microsoft.MicrosoftEdge.Stable' | ForEach-Object {
    New-Item "$eolRoot\$($_.PackageFullName)" -Force | Out-Null
    Remove-Item "$stagedRoot\$($_.PackageFullName)" -Recurse -Force -ErrorAction SilentlyContinue
}
Stop-Service AppXSvc -Force -ErrorAction SilentlyContinue
Get-AppxPackage -AllUsers 'Microsoft.MicrosoftEdge.Stable' | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
Remove-Item "${env:ProgramFiles(x86)}\Microsoft\Edge","${env:ProgramFiles(x86)}\Microsoft\EdgeUpdate","${env:ProgramFiles(x86)}\Microsoft\EdgeCore" -Recurse -Force -ErrorAction SilentlyContinue
'@
    Invoke-AsTrustedInstaller -ScriptBlockText $tiScript
}

Remove-AppxPackageSafe 'Microsoft.MicrosoftEdge.Stable'
Remove-AppxPackageSafe 'Microsoft.MicrosoftEdge'

$left = Get-AppxPackage -Name '*MicrosoftEdge*' -AllUsers -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*GameAssist*' -and $_.Name -notlike '*DevToolsClient*' }
if ($left) {
    Write-Log "Edge packages still present: $($left.Name -join ', ') (try -UseTrustedInstaller)" 'WARN'
} else {
    Write-Log 'Edge packages removed' 'OK'
}

# 2.3 Update services & tasks
if ($KeepWebView2Updater) {
    Write-Log 'edgeupdate/edgeupdatem kept (-KeepWebView2Updater): WebView2 stays updated' 'WARN'
} else {
    Write-Log 'Disabling and DELETING edgeupdate/edgeupdatem — WebView2 stops auto-updating!' 'WARN'
    Disable-ServiceSafe 'edgeupdate'
    Disable-ServiceSafe 'edgeupdatem'
    Remove-ServiceSafe  'edgeupdate'
    Remove-ServiceSafe  'edgeupdatem'
    Remove-TaskSafe '*MicrosoftEdgeUpdate*'
}

# 2.4 Block reinstall via registry + IFEO
Set-RegValue 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate' 'DoNotUpdateToEdgeWithChromium' 1
Set-RegValue 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate' 'InstallDefault' 0
Set-RegValue 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate' 'Install{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' 0
if (-not $KeepWebView2Updater) {
    Set-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\MicrosoftEdgeUpdate.exe' `
        'Debugger' 'systray.exe' 'String'
}

# 2.5 Shortcuts
$lnkRoots = @(
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
    "$env:PUBLIC\Desktop",
    [Environment]::GetFolderPath('Desktop')
)
Get-ChildItem -Path $lnkRoots -Filter '*Edge*.lnk' -Recurse -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-PathSafe $_.FullName }

# 2.6 Edge data across all profiles
$profiles = Get-ChildItem "$env:SystemDrive\Users" -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }
foreach ($u in $profiles) {
    Remove-PathSafe (Join-Path $u.FullName 'AppData\Local\Microsoft\Edge')
    Remove-PathSafe (Join-Path $u.FullName 'AppData\Roaming\Microsoft\Edge')
    Remove-PathSafe (Join-Path $u.FullName 'AppData\Local\Microsoft\EdgeUpdate')
    Get-ChildItem (Join-Path $u.FullName 'AppData\Local\Packages') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'Microsoft.MicrosoftEdge.Stable*' -or $_.Name -eq 'Microsoft.MicrosoftEdge_8wekyb3d8bbwe' } |
        ForEach-Object { Remove-PathSafe $_.FullName }
}
foreach ($p in @(
    "${env:ProgramFiles(x86)}\Microsoft\Edge",
    "${env:ProgramFiles(x86)}\Microsoft\EdgeUpdate",
    "${env:ProgramFiles(x86)}\Microsoft\EdgeCore",
    "${env:ProgramFiles(x86)}\Microsoft\Temp\EdgeUpdate",
    "$env:ProgramData\Microsoft\EdgeUpdate"
)) {
    Remove-PathSafe $p
}

# Folder-blocker placeholder (prevents WU from recreating Edge directory)
$edgePlaceholder = "${env:ProgramFiles(x86)}\Microsoft\Edge"
if (-not (Test-Path -LiteralPath $edgePlaceholder)) {
    try {
        New-Item -Path $edgePlaceholder -ItemType File -Force -ErrorAction Stop | Out-Null
        & attrib.exe +r +s +h "$edgePlaceholder"
        Write-Log "Created folder-blocker file: $edgePlaceholder" 'OK'
    } catch {
        Write-Log "Failed to create placeholder ${edgePlaceholder}: $($_.Exception.Message)" 'WARN'
    }
}

# 2.7 Edge autostart
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Test-Path $runKey) {
    (Get-Item $runKey).Property | Where-Object { $_ -like 'MicrosoftEdgeAutoLaunch*' } | ForEach-Object {
        Remove-ItemProperty -Path $runKey -Name $_ -Force -ErrorAction SilentlyContinue
        Write-Log "Autostart: removed value $_" 'OK'
    }
}
#endregion

#region ── 3. Bloatware ───────────────────────────────────────────────────────
Section 'Preinstalled bloatware removal'
$Bloatware = @(
    'Microsoft.BingNews','Microsoft.BingWeather','Microsoft.GetHelp','Microsoft.Getstarted',
    'Microsoft.MicrosoftOfficeHub','Microsoft.MicrosoftSolitaireCollection','Microsoft.People',
    'Microsoft.SkypeApp','Microsoft.WindowsFeedbackHub','Microsoft.XboxApp','Microsoft.XboxGameOverlay',
    'Microsoft.XboxGamingOverlay','Microsoft.XboxIdentityProvider','Microsoft.XboxSpeechToTextOverlay',
    'Microsoft.YourPhone','Microsoft.ZuneMusic','Microsoft.ZuneVideo',
    '*Clipchamp*','*Copilot*',
    'Microsoft.Edge.GameAssist','MicrosoftWindows.CrossDevice','Microsoft.Windows.DevHome','Microsoft.OneDrive.Photos'
)
if ($RemoveAsusUtils) {
    $Bloatware += @('B9ECED6F.ASUSPCAssistant','IntelligoTechnologyInc.541271065CCE8')
}
foreach ($app in $Bloatware) {
    Remove-AppxPackageSafe $app
}
#endregion

#region ── 4. OneDrive ────────────────────────────────────────────────────────
Section 'OneDrive full removal'
Write-Log "Personal files in $env:USERPROFILE\OneDrive are NOT deleted — check manually!" 'WARN'
Stop-Process -Name 'OneDrive','OneDriveStandaloneUpdater','FileCoAuth' -Force -ErrorAction SilentlyContinue

$odSetups = @(
    "$env:SystemRoot\System32\OneDriveSetup.exe",
    "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"
)
$odSetups += (Get-Item "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDriveSetup.exe",
              "$env:LOCALAPPDATA\Microsoft\OneDrive\*\OneDriveSetup.exe",
              "$env:ProgramFiles\Microsoft OneDrive\*\OneDriveSetup.exe",
              "${env:ProgramFiles(x86)}\Microsoft OneDrive\*\OneDriveSetup.exe" -ErrorAction SilentlyContinue).FullName

foreach ($s in ($odSetups | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)) {
    Write-Log "OneDrive uninstaller: $s (may take 10-30s)"
    Start-Process -FilePath $s -ArgumentList '/uninstall' -Wait
}

foreach ($p in @(
    "$env:LOCALAPPDATA\Microsoft\OneDrive",
    "$env:ProgramData\Microsoft OneDrive",
    'C:\OneDriveTemp',
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\OneDrive.lnk",
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\OneDrive.lnk"
)) {
    Remove-PathSafe $p
}

Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'OneDrive*' } |
    ForEach-Object { Disable-TaskSafe ($_.TaskPath + $_.TaskName) }

# Sweep ALL loaded hives for OneDrive autostart
$runRoots = @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue |
    ForEach-Object { "$($_.PSPath)\Software\Microsoft\Windows\CurrentVersion" }) +
    'HKLM:\Software\Microsoft\Windows\CurrentVersion'

foreach ($root in $runRoots) {
    foreach ($sub in 'Run','RunOnce') {
        $p = "$root\$sub"
        $key = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
        if ($key) {
            $key.Property | Where-Object { $_ -like '*OneDrive*' } | ForEach-Object {
                try {
                    Remove-ItemProperty -Path $p -Name $_ -Force -ErrorAction Stop
                    Write-Log "Autostart: removed '$_' from $p" 'OK'
                } catch {
                    Write-Log "Failed: $p\$_ — $($_.Exception.Message)" 'WARN'
                }
            }
        }
    }
}

Set-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC' 1

if (-not (Get-PSDrive HKCR -ErrorAction SilentlyContinue)) {
    New-PSDrive -Name HKCR -PSProvider Registry -Root HKEY_CLASSES_ROOT | Out-Null
}
foreach ($clsid in 'HKCR:\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}',
                   'HKCR:\Wow6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}') {
    if (Test-Path $clsid) { Set-RegValue $clsid 'System.IsPinnedToNameSpaceTree' 0 }
}

# RunOnce fallback for locked OneDrive folder
$odLeftover = "$env:LOCALAPPDATA\Microsoft\OneDrive"
if (Test-Path $odLeftover) {
    $cmd = 'cmd.exe /c if exist "%LOCALAPPDATA%\Microsoft\OneDrive" rd /s /q "%LOCALAPPDATA%\Microsoft\OneDrive" 2>nul'
    Set-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' 'CleanOneDrive' $cmd 'String'
    Write-Log 'OneDrive folder still present — CleanOneDrive at next logon' 'WARN'
} else {
    Write-Log 'OneDrive app folder already clean' 'OK'
}
#endregion

#region ── 5. Deep telemetry ─────────────────────────────────────────────────
Section 'Telemetry: registry, services, tasks, ETW'
foreach ($p in 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection',
               'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection',
               'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Policies\DataCollection') {
    Set-RegValue $p 'AllowTelemetry' 0
    Set-RegValue $p 'MaxTelemetryAllowed' 0
    Set-RegValue $p 'DoNotShowFeedbackNotifications' 1
}
Set-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1
Set-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0

foreach ($svc in 'DiagTrack','dmwappushservice','diagnosticshub.standardcollector.service','WerSvc') {
    Disable-ServiceSafe $svc
}

foreach ($t in '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser',
               '\Microsoft\Windows\Application Experience\ProgramDataUpdater',
               '\Microsoft\Windows\Autochk\Proxy',
               '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator',
               '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip',
               '\Microsoft\Windows\DiskDiagnostic\Microsoft-Windows-DiskDiagnosticDataCollector',
               '\Microsoft\Windows\Windows Error Reporting\QueueReporting') {
    Disable-TaskSafe $t
}

foreach ($logger in 'AutoLogger-Diagtrack-Listener','Diagtrack-Listener','DiagLog','SQMLogger') {
    $lp = "HKLM:\SYSTEM\CurrentControlSet\Control\WMI\Autologger\$logger"
    if (Test-Path $lp) { Set-RegValue $lp 'Start' 0 } else { Write-Log "AutoLogger not present: $logger" }
}
#endregion

#region ── 6. Privacy ────────────────────────────────────────────────────────
Section 'Privacy: ads, search, input, Copilot/Recall'
Set-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0

$sysPol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
Set-RegValue $sysPol 'EnableActivityFeed' 0
Set-RegValue $sysPol 'PublishUserActivities' 0
Set-RegValue $sysPol 'UploadUserActivities' 0

Set-RegValue 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
Set-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'AllowCortana' 0

$inp = 'HKCU:\Software\Microsoft\InputPersonalization'
Set-RegValue $inp 'RestrictImplicitInkCollection' 1
Set-RegValue $inp 'RestrictImplicitTextCollection' 1
Set-RegValue "$inp\TrainedDataStore" 'HarvestContacts' 0

Set-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackProgs' 0

$cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
foreach ($k in 'ContentDeliveryAllowed','FeatureManagementEnabled','OemPreInstalledAppsEnabled',
               'PreInstalledAppsEnabled','PreInstalledAppsEverEnabled','SilentInstalledAppsEnabled',
               'SubscribedContent-338388Enabled','SubscribedContent-338389Enabled',
               'SubscribedContent-338393Enabled','SubscribedContent-353694Enabled',
               'SubscribedContent-353696Enabled','SystemPaneSuggestionsEnabled') {
    Set-RegValue $cdm $k 0
}

Set-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
Set-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\appDiagnostics' 'Value' 'Deny' 'String'

foreach ($hive in 'HKCU:','HKLM:') {
    Set-RegValue "$hive\Software\Policies\Microsoft\Windows\WindowsCopilot" 'TurnOffWindowsCopilot' 1
    Set-RegValue "$hive\Software\Policies\Microsoft\Windows\WindowsAI" 'DisableAIDataAnalysis' 1
}

Set-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
Set-RegValue 'HKCU:\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0
#endregion

#region ── 7. Firewall ───────────────────────────────────────────────────────
Section 'Firewall: block telemetry executables'
foreach ($exe in "$env:SystemRoot\System32\CompatTelRunner.exe",
                 "$env:SystemRoot\System32\DeviceCensus.exe",
                 "$env:SystemRoot\System32\wermgr.exe") {
    if (Test-Path $exe) {
        $name = 'Block Telemetry - ' + (Split-Path $exe -Leaf)
        if (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue) {
            Write-Log "Rule already exists: $name"
        } else {
            try {
                $rule = @{
                    DisplayName = $name
                    Direction   = 'Outbound'
                    Program     = $exe
                    Action      = 'Block'
                    Profile     = 'Any'
                    ErrorAction = 'Stop'
                }
                New-NetFirewallRule @rule | Out-Null
                Write-Log "Firewall: blocked $exe" 'OK'
            } catch {
                Write-Log "Firewall ${name}: $($_.Exception.Message)" 'WARN'
            }
        }
    }
}
#endregion

#region ── 8. Hosts blocklist (optional) ─────────────────────────────────────
Section 'Hosts blocklist (optional)'
if ($BlockHosts) {
    Write-Log 'Defender may flag hosts edits (HostsFileHijack) and revert them — expected' 'WARN'
    $HostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
    $domains = @(
        'vortex.data.microsoft.com','vortex-win.data.microsoft.com','telecommand.telemetry.microsoft.com',
        'oca.telemetry.microsoft.com','sqm.telemetry.microsoft.com','watson.telemetry.microsoft.com',
        'telemetry.microsoft.com','df.telemetry.microsoft.com','reports.wes.df.telemetry.microsoft.com',
        'wes.df.telemetry.microsoft.com','services.wes.df.telemetry.microsoft.com','sqm.df.telemetry.microsoft.com',
        'watson.microsoft.com','watson.live.com','survey.watson.microsoft.com',
        'settings-sandbox.data.microsoft.com','vortex-sandbox.data.microsoft.com',
        'compatexchange.cloudapp.net','feedback.windows.com','feedback.microsoft-hohm.com',
        'feedback.search.microsoft.com','choice.microsoft.com','redir.metaservices.microsoft.com',
        'telemetry.appex.bing.net','telemetry.urs.microsoft.com','statsfe1.ws.microsoft.com',
        'statsfe2.ws.microsoft.com','diagnostics.support.microsoft.com','i1.services.social.microsoft.com',
        'pre.footprintpredict.com'
    )
    try {
        Copy-Item $HostsPath "$HostsPath.bak_$(Get-Date -Format yyyyMMdd_HHmmss)" -Force
        $raw = Get-Content $HostsPath -Raw -ErrorAction SilentlyContinue
        if (-not $raw) { $raw = '' }
        $raw = $raw -replace '(?s)# BEGIN WinPrivacyCleanup.*?# END WinPrivacyCleanup\r?\n?', ''
        $blockLines = $domains | ForEach-Object { "0.0.0.0 $_" }
        $block = "# BEGIN WinPrivacyCleanup`r`n" + ($blockLines -join "`r`n") + "`r`n# END WinPrivacyCleanup`r`n"
        Set-Content -Path $HostsPath -Value ($raw.TrimEnd() + "`r`n" + $block) -Encoding Ascii -Force -ErrorAction Stop
        ipconfig /flushdns | Out-Null
        Write-Log 'hosts updated (marked block, backup saved alongside)' 'OK'
    } catch {
        Write-Log "hosts: $($_.Exception.Message)" 'WARN'
    }
} else {
    Write-Log 'Skipped (enable with -BlockHosts)'
}
#endregion

#region ── 9. Background services ────────────────────────────────────────────
Section 'Geolocation, maps, retail, Insider'
foreach ($svc in 'lfsvc','MapsBroker','RetailDemo','WMPNetworkSvc','wisvc') {
    Disable-ServiceSafe $svc
}
#endregion

#region ── 10. Shell restart & summary ───────────────────────────────────────
Section 'Shell restart & summary'
Stop-Process -Name 'StartMenuExperienceHost','SearchHost','explorer' -Force -ErrorAction SilentlyContinue
ipconfig /flushdns | Out-Null

$elapsed = (Get-Date) - $StartTime
Write-Host ''
$summary = 'Summary: {0} ok · {1} warnings · {2} failures · elapsed {3:mm}m {3:ss}s' -f `
    $script:StatOK, $script:StatWarn, $script:StatFail, $elapsed
Write-Log $summary
Write-Log "Log saved to: $LogFile"
Write-Log 'Reboot recommended. Re-run after major Windows updates.' 'WARN'
Stop-Transcript
#endregion
