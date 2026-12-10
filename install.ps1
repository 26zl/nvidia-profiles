#Requires -Version 5.1
<#
.SYNOPSIS
    Applies the NVIDIA driver profiles from this repository, or undoes that.

.DESCRIPTION
    Imports profiles/all-profiles.nip with NVIDIA Profile Inspector in merge mode: the
    settings in the file are written and every other driver setting stays as it is.

    Before the import the script:
      - downloads NVIDIA Profile Inspector 3.0.2.3 from its GitHub release and checks the
        SHA-256 hash of the download (not with -InspectorPath)
      - sets the global frame rate cap to 97% of the highest refresh rate in use, which is
        165 FPS at 170 Hz (or to -FrameRateCap)
      - skips the profiles that already have these settings
      - saves your current settings in %LOCALAPPDATA%\nvidia-profiles

    Windows asks for administrator rights once, for the import. Afterwards the script reads
    the settings back and lists anything the driver did not take. -WhatIf lists the
    profiles that would change and changes nothing.

    Run it from GitHub with:
        irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1 | iex

.PARAMETER Undo
    Puts every profile this script has changed back the way it was before the first run.

.PARAMETER FrameRateCap
    Global frame rate cap in FPS, instead of the automatic one. 0 turns the cap off, which
    suits a screen without G-SYNC or another variable refresh rate.

.PARAMETER InspectorPath
    An nvidiaProfileInspector.exe, version 3.0.2.3 or newer, to use instead of the download.

.EXAMPLE
    .\install.ps1 -WhatIf

.EXAMPLE
    .\install.ps1 -Undo

.EXAMPLE
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -Undo

    Runs it from GitHub with a parameter.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Used in the script block below.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Undo,

    [Nullable[int]] $FrameRateCap,

    [string] $InspectorPath
)

# A child scope, so "irm ... | iex" leaves no variables, functions or preferences behind.
# Never call exit in here: under iex it would close the caller's window.
& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    # -WhatIf and -Confirm apply to the driver change only, not to the temporary files.
    $DryRun = [bool]$WhatIfPreference
    $AskFirst = $ConfirmPreference -eq 'Low'
    $WhatIfPreference = $false
    $ConfirmPreference = 'High'

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'This only works on Windows.'
    }
    # Checked here because a validation attribute on the parameter breaks "irm | iex".
    if ($null -ne $FrameRateCap -and ($FrameRateCap -lt 0 -or $FrameRateCap -gt 1000)) {
        throw '-FrameRateCap must be between 0 (no cap) and 1000.'
    }
    # Older Windows PowerShell setups do not offer TLS 1.2, which GitHub requires.
    $protocols = [Net.ServicePointManager]::SecurityProtocol
    if ([int]$protocols -ne 0 -and -not ($protocols -band [Net.SecurityProtocolType]::Tls12)) {
        [Net.ServicePointManager]::SecurityProtocol = $protocols -bor [Net.SecurityProtocolType]::Tls12
    }

    $RawUrl = 'https://raw.githubusercontent.com/26zl/nvidia-profiles/main'
    $InspectorVersion = [version]'3.0.2.3'
    $InspectorZipUrl = "https://github.com/Orbmu2k/nvidiaProfileInspector/releases/download/v$InspectorVersion/nvidiaProfileInspector.zip"
    $InspectorZipSha256 = 'E2D12F0956377EFD0021BF5B1F63E5B05ECD6732A311274DB679DBE598AD4E61'
    $DataDir = Join-Path $env:LOCALAPPDATA 'nvidia-profiles'
    $UndoPath = Join-Path $DataDir 'undo.nip'
    $ResetListPath = Join-Path $DataDir 'undo-reset.txt'
    # Frame Rate Limiter V3 (0x10835002) and the copy the NVIDIA Control Panel shows (0x1083500A).
    $FrameRateKeys = @('277041154', '277041162')
    # The NVIDIA App's DLSS model preset choice (0x00634291), which Profile Inspector cannot write.
    $ReadOnlyKeys = @('6505105')
    $Utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $Log = New-Object System.Collections.Generic.List[string]

    if ($PSCommandPath) {
        $UndoCommand = "& '$($PSCommandPath.Replace("'", "''"))' -Undo"
    }
    else {
        $UndoCommand = "& ([scriptblock]::Create((irm $RawUrl/install.ps1))) -Undo"
    }

    function Write-Status {
        param([Parameter(Mandatory)] [string] $Message)
        $Log.Add($Message)
        Write-Information -MessageData $Message -InformationAction Continue
    }

    function Write-Problem {
        param([Parameter(Mandatory)] [string] $Message)
        $Log.Add("WARNING: $Message")
        Write-Warning -Message $Message
    }

    function Confirm-Change {
        # Under "irm | iex" the script has no $PSCmdlet, so the check needs a function of its own.
        [CmdletBinding(SupportsShouldProcess)]
        param([Parameter(Mandatory)] [string] $Action)
        return $PSCmdlet.ShouldProcess('NVIDIA driver settings', $Action)
    }

    function Get-NodeText {
        param(
            [Parameter(Mandatory)] [System.Xml.XmlNode] $Node,
            [Parameter(Mandatory)] [string] $XPath
        )
        $child = $Node.SelectSingleNode($XPath)
        if ($child) {
            return $child.InnerText
        }
        return ''
    }

    function ConvertTo-SettingKey {
        param([Parameter(Mandatory)] [System.Xml.XmlNode] $Setting)
        return ([uint32](Get-NodeText -Node $Setting -XPath 'SettingID').Trim()).ToString([cultureinfo]::InvariantCulture)
    }

    function Get-SettingLabel {
        param([Parameter(Mandatory)] [System.Xml.XmlNode] $Setting)
        $id = '0x{0:X8}' -f [uint32](Get-NodeText -Node $Setting -XPath 'SettingID')
        $name = (Get-NodeText -Node $Setting -XPath 'SettingNameInfo').Trim()
        if ($name) {
            return "$name ($id)"
        }
        return $id
    }

    function Read-Nip {
        param([Parameter(Mandatory)] [string] $Path)
        # Read as text, like Profile Inspector: its exports are UTF-8 but declare utf-16.
        $document = New-Object System.Xml.XmlDocument
        $document.PreserveWhitespace = $true
        $document.LoadXml([System.IO.File]::ReadAllText($Path))
        if (-not $document.DocumentElement -or $document.DocumentElement.Name -ne 'ArrayOfProfile') {
            throw "'$Path' is not a Profile Inspector file."
        }
        return $document
    }

    function ConvertTo-NipDocument {
        param([System.Xml.XmlNode[]] $ProfileNode = @())
        $document = New-Object System.Xml.XmlDocument
        [void]$document.AppendChild($document.CreateXmlDeclaration('1.0', 'utf-8', $null))
        $root = $document.AppendChild($document.CreateElement('ArrayOfProfile'))
        foreach ($node in $ProfileNode) {
            [void]$root.AppendChild($document.ImportNode($node, $true))
        }
        return $document
    }

    function Save-Nip {
        param(
            [Parameter(Mandatory)] [System.Xml.XmlDocument] $Document,
            [Parameter(Mandatory)] [string] $Path
        )
        $settings = New-Object System.Xml.XmlWriterSettings
        $settings.Indent = $true
        $settings.Encoding = $Utf8NoBom
        $writer = [System.Xml.XmlWriter]::Create($Path, $settings)
        try {
            $Document.Save($writer)
        }
        finally {
            $writer.Dispose()
        }
    }

    function Get-ProfileNode {
        param([Parameter(Mandatory)] [System.Xml.XmlDocument] $Document)
        return @($Document.DocumentElement.SelectNodes('Profile'))
    }

    function Get-ProfileTable {
        param([Parameter(Mandatory)] [System.Xml.XmlDocument] $Document)
        # Case-insensitive, like profile names in the driver.
        $table = @{}
        foreach ($node in Get-ProfileNode -Document $Document) {
            $table[(Get-NodeText -Node $node -XPath 'ProfileName')] = $node
        }
        return $table
    }

    function Get-ProfileDifference {
        # Lists what $Wanted has and $Actual lacks: programs, and settings with their value.
        param(
            [Parameter(Mandatory)] [System.Xml.XmlNode] $Wanted,
            [System.Xml.XmlNode] $Actual
        )
        $apps = @{}
        $values = @{}
        if ($Actual) {
            foreach ($app in $Actual.SelectNodes('Executeables/string')) {
                $apps[$app.InnerText] = $true
            }
            foreach ($setting in $Actual.SelectNodes('Settings/ProfileSetting')) {
                $values[(ConvertTo-SettingKey -Setting $setting)] = (Get-NodeText -Node $setting -XPath 'ValueType') + '|' + (Get-NodeText -Node $setting -XPath 'SettingValue')
            }
        }
        $missing = New-Object System.Collections.Generic.List[string]
        foreach ($app in $Wanted.SelectNodes('Executeables/string')) {
            if (-not $apps.ContainsKey($app.InnerText)) {
                $missing.Add("program $($app.InnerText)")
            }
        }
        foreach ($setting in $Wanted.SelectNodes('Settings/ProfileSetting')) {
            $key = ConvertTo-SettingKey -Setting $setting
            if ($ReadOnlyKeys -contains $key) {
                continue
            }
            $value = (Get-NodeText -Node $setting -XPath 'ValueType') + '|' + (Get-NodeText -Node $setting -XPath 'SettingValue')
            if (-not $values.ContainsKey($key) -or $values[$key] -cne $value) {
                $missing.Add((Get-SettingLabel -Setting $setting))
            }
        }
        return $missing.ToArray()
    }

    function Get-FileSha256 {
        param([Parameter(Mandatory)] [string] $Path)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            return ([System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '')
        }
        finally {
            $stream.Dispose()
            $sha.Dispose()
        }
    }

    function Get-FileVersion {
        param([Parameter(Mandatory)] [string] $Path)
        $parsed = $null
        $text = (Get-Item -LiteralPath $Path).VersionInfo.FileVersion
        if ($text -and [version]::TryParse(($text -split '\s')[0], [ref]$parsed)) {
            return $parsed
        }
        return $null
    }

    function Assert-NvidiaGpu {
        $gpus =@(Get-CimInstance -ClassName Win32_VideoController | Where-Object { "$($_.PNPDeviceID)" -like 'PCI\VEN_10DE*' })
        if ($gpus.Count -eq 0) {
            throw 'No NVIDIA graphics card was found. These profiles are for NVIDIA drivers only.'
        }
        if (-not ($gpus | Where-Object { $_.ConfigManagerErrorCode -eq 0 })) {
            throw ('The NVIDIA graphics card is turned off or its driver is not working. Install or repair ' +
                'the NVIDIA driver (on a laptop, leave any mode that turns the NVIDIA GPU off), then run this again.')
        }
    }

    function Get-HighestRefreshRate {
        $rates = @(Get-CimInstance -ClassName Win32_VideoController |
                ForEach-Object { $_.CurrentRefreshRate } |
                Where-Object { $_ -ge 24 -and $_ -le 1000 })
        if ($rates.Count -eq 0) {
            return $null
        }
        return [int]($rates | Measure-Object -Maximum).Maximum
    }

    function Resolve-Inspector {
        param([string] $Path)

        if ($Path) {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                throw "NVIDIA Profile Inspector was not found at '$Path'."
            }
            $exe = (Resolve-Path -LiteralPath $Path).ProviderPath
            $version = Get-FileVersion -Path $exe
            if (-not $version -or $version -lt $InspectorVersion) {
                throw ("'$exe' is not NVIDIA Profile Inspector $InspectorVersion or newer, which this script needs because " +
                    'older versions handle the import switches differently. Leave out -InspectorPath to use a downloaded copy.')
            }
            return $exe
        }

        $toolDir = Join-Path $DataDir "tools\nvidiaProfileInspector-$InspectorVersion"
        $exe = Join-Path $toolDir 'nvidiaProfileInspector.exe'
        if ((Test-Path -LiteralPath $exe -PathType Leaf) -and (Get-FileVersion -Path $exe) -eq $InspectorVersion) {
            return $exe
        }

        Write-Status "Downloading NVIDIA Profile Inspector $InspectorVersion from its GitHub release..."
        $zip = Join-Path $WorkDir 'nvidiaProfileInspector.zip'
        Invoke-WebRequest -Uri $InspectorZipUrl -OutFile $zip -UseBasicParsing -TimeoutSec 120
        $hash = Get-FileSha256 -Path $zip
        if ($hash -ne $InspectorZipSha256) {
            throw "The download does not have the expected SHA-256 hash ($InspectorZipSha256, got $hash), so it was not used."
        }
        $extracted = Join-Path $WorkDir 'inspector'
        # Not Expand-Archive: in Windows PowerShell 5.1 it follows -WhatIf from outside this script.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $extracted)
        $found = Get-ChildItem -LiteralPath $extracted -Recurse -File -Filter 'nvidiaProfileInspector.exe' | Select-Object -First 1
        if (-not $found) {
            throw 'The NVIDIA Profile Inspector download has no nvidiaProfileInspector.exe.'
        }
        if (Test-Path -LiteralPath $toolDir) {
            Remove-Item -LiteralPath $toolDir -Recurse -Force
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $toolDir) -Force | Out-Null
        Copy-Item -LiteralPath $found.DirectoryName -Destination $toolDir -Recurse
        return $exe
    }

    function Invoke-Inspector {
        param(
            [Parameter(Mandatory)] [string] $ExePath,
            [Parameter(Mandatory)] [string] $Arguments,
            [switch] $AsAdministrator
        )
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $ExePath
        $startInfo.Arguments = $Arguments
        $startInfo.WorkingDirectory = Split-Path -Parent $ExePath
        $startInfo.UseShellExecute = $true

        $previousLayer = $env:__COMPAT_LAYER
        if (-not $AsAdministrator) {
            # Its manifest asks for administrator rights, which reading the driver does not need.
            $env:__COMPAT_LAYER = 'RunAsInvoker'
        }
        try {
            $process = [System.Diagnostics.Process]::Start($startInfo)
        }
        catch {
            $inner = $_.Exception
            while ($inner -and $inner -isnot [System.ComponentModel.Win32Exception]) {
                $inner = $inner.InnerException
            }
            if ($inner -and $inner.NativeErrorCode -eq 1223) {
                throw 'The administrator prompt was declined, so nothing was imported.'
            }
            throw
        }
        finally {
            $env:__COMPAT_LAYER = $previousLayer
        }
        if (-not $process.WaitForExit(300000)) {
            try { $process.Kill() } catch { Write-Verbose "Could not stop Profile Inspector: $_" }
            throw "NVIDIA Profile Inspector did not finish '$Arguments' within five minutes. If it shows a message, read it and run this again."
        }
    }

    function Export-DriverProfile {
        param(
            [Parameter(Mandatory)] [string] $ExePath,
            [Parameter(Mandatory)] [string] $Destination
        )
        # -exportCustomized only reads the driver and writes CustomProfiles_<time>.nip next to the exe.
        $exeDir = Split-Path -Parent $ExePath
        $started = (Get-Date).AddSeconds(-5)
        Invoke-Inspector -ExePath $ExePath -Arguments '-exportCustomized'
        $export = Get-ChildItem -LiteralPath $exeDir -Filter 'CustomProfiles_*.nip' -File |
            Where-Object { $_.LastWriteTime -ge $started } |
            Sort-Object -Property LastWriteTime -Descending |
            Select-Object -First 1
        if (-not $export) {
            throw ("NVIDIA Profile Inspector did not write its export into '$exeDir'. That folder must be writable " +
                'without administrator rights; leave out -InspectorPath to use a downloaded copy.')
        }
        Move-Item -LiteralPath $export.FullName -Destination $Destination -Force
        return (Read-Nip -Path $Destination)
    }

    function Read-UndoJournal {
        if (Test-Path -LiteralPath $UndoPath -PathType Leaf) {
            $restore = Read-Nip -Path $UndoPath
        }
        else {
            $restore = ConvertTo-NipDocument
        }
        $reset = New-Object System.Collections.Generic.List[string]
        if (Test-Path -LiteralPath $ResetListPath -PathType Leaf) {
            foreach ($line in [System.IO.File]::ReadAllLines($ResetListPath)) {
                if ($line.Trim()) {
                    $reset.Add($line.Trim())
                }
            }
        }
        return [pscustomobject]@{ Restore = $restore; Reset = $reset }
    }

    function Save-UndoJournal {
        param([Parameter(Mandatory)] [pscustomobject] $Journal)
        Save-Nip -Document $Journal.Restore -Path $UndoPath
        [System.IO.File]::WriteAllLines($ResetListPath, [string[]]$Journal.Reset.ToArray(), $Utf8NoBom)
    }

    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('nvidia-profiles-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $WorkDir | Out-Null
    $changed = $false
    try {
        Assert-NvidiaGpu
        $exe = Resolve-Inspector -Path $InspectorPath
        if (Get-Process -Name 'nvidiaProfileInspector' -ErrorAction SilentlyContinue) {
            throw 'NVIDIA Profile Inspector is open. Close it and run this again, because an open window takes over the import.'
        }
        Write-Status "NVIDIA Profile Inspector $(Get-FileVersion -Path $exe): $exe"

        $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
        $currentPath = Join-Path $WorkDir 'current.nip'
        $current = Export-DriverProfile -ExePath $exe -Destination $currentPath
        $currentTable = Get-ProfileTable -Document $current
        $journal = Read-UndoJournal

        if ($Undo) {
            $restoreNodes = @(Get-ProfileNode -Document $journal.Restore)
            $resetNodes = @(foreach ($name in $journal.Reset) {
                    $node = $currentTable[$name]
                    if (-not $node -or $node.SelectNodes('Settings/ProfileSetting').Count -eq 0) {
                        continue
                    }
                    # The current programs are kept; replace mode would remove any that are not listed.
                    $copy = $node.Clone()
                    $copy.SelectSingleNode('Settings').RemoveAll()
                    $copy
                })
            if ($restoreNodes.Count + $resetNodes.Count -eq 0) {
                Write-Status 'Nothing to undo: this script has not changed any profile on this PC.'
                return
            }
            $names = @($restoreNodes + $resetNodes | ForEach-Object { Get-NodeText -Node $_ -XPath 'ProfileName' })
            Write-Status "Back to how they were before the first install: $($names -join ', ')"
            if (-not (Confirm-Change -Action "Restore $($names.Count) profiles" -WhatIf:$DryRun -Confirm:$AskFirst)) {
                return
            }

            New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
            Copy-Item -LiteralPath $currentPath -Destination (Join-Path $DataDir "backup-$timestamp.nip")
            $importPath = Join-Path $WorkDir 'undo.nip'
            Save-Nip -Document (ConvertTo-NipDocument -ProfileNode ($restoreNodes + $resetNodes)) -Path $importPath
            Write-Status 'Restoring. Windows asks for administrator rights for this step.'
            $changed = $true
            Invoke-Inspector -ExePath $exe -Arguments "-replaceImport -silent `"$importPath`"" -AsAdministrator

            # A restored value that equals NVIDIA's default is not stored as a change, so it does not
            # show up in the export. Only values that should not be there are reported.
            $after = Get-ProfileTable -Document (Export-DriverProfile -ExePath $exe -Destination (Join-Path $WorkDir 'after.nip'))
            $problems = 0
            foreach ($node in $restoreNodes + $resetNodes) {
                $name = Get-NodeText -Node $node -XPath 'ProfileName'
                if (-not $after.ContainsKey($name)) {
                    continue
                }
                $leftover = @(Get-ProfileDifference -Wanted $after[$name] -Actual $node)
                if ($leftover.Count -gt 0) {
                    $problems++
                    Write-Problem "$name still has: $($leftover -join ', ')"
                }
            }
            $readOnly = @($restoreNodes | ForEach-Object { $_.SelectNodes('Settings/ProfileSetting') } |
                    Where-Object { $ReadOnlyKeys -contains (ConvertTo-SettingKey -Setting $_) })
            if ($readOnly.Count -gt 0) {
                Write-Problem 'Profile Inspector cannot restore the NVIDIA App DLSS model preset choice. Pick it again in the NVIDIA App.'
            }
            if ($problems -gt 0) {
                Write-Problem 'The undo record is kept, so you can run -Undo again.'
                return
            }
            Move-Item -LiteralPath $UndoPath -Destination (Join-Path $DataDir "undo-done-$timestamp.nip") -Force
            Move-Item -LiteralPath $ResetListPath -Destination (Join-Path $DataDir "undo-reset-done-$timestamp.txt") -Force
            Write-Status "Done. $($names.Count) profiles are back to how they were."
            return
        }

        $source = $null
        if ($PSScriptRoot) {
            $local = Join-Path $PSScriptRoot 'profiles\all-profiles.nip'
            if (Test-Path -LiteralPath $local -PathType Leaf) {
                $source = $local
            }
        }
        if (-not $source) {
            $source = Join-Path $WorkDir 'all-profiles.nip'
            Write-Status 'Downloading the profiles from GitHub...'
            Invoke-WebRequest -Uri "$RawUrl/profiles/all-profiles.nip" -OutFile $source -UseBasicParsing -TimeoutSec 60
        }
        $wanted = Read-Nip -Path $source

        if ($null -ne $FrameRateCap) {
            $cap = [int]$FrameRateCap
            $capReason = 'from -FrameRateCap'
        }
        else {
            $hz = Get-HighestRefreshRate
            $cap = $null
            if ($hz) {
                $cap = [int][math]::Round($hz * 0.97)
                $capReason = "97% of $hz Hz, the highest refresh rate in use"
            }
        }
        foreach ($setting in @($wanted.SelectNodes('/ArrayOfProfile/Profile/Settings/ProfileSetting'))) {
            $key = ConvertTo-SettingKey -Setting $setting
            $isGlobal = (Get-NodeText -Node $setting.ParentNode.ParentNode -XPath 'ProfileName') -eq 'Base Profile'
            if ($ReadOnlyKeys -contains $key -or ($isGlobal -and $FrameRateKeys -contains $key -and $null -eq $cap)) {
                [void]$setting.ParentNode.RemoveChild($setting)
            }
            elseif ($isGlobal -and $FrameRateKeys -contains $key) {
                $setting.SelectSingleNode('SettingValue').InnerText = [string]$cap
            }
        }
        if ($null -eq $cap) {
            Write-Problem 'Could not read the refresh rate, so your frame rate cap stays as it is. Set one with -FrameRateCap.'
        }
        elseif ($cap -eq 0) {
            Write-Status 'Frame rate cap: off.'
        }
        else {
            Write-Status "Frame rate cap: $cap FPS ($capReason)."
        }

        $wantedNodes = Get-ProfileNode -Document $wanted
        $toImport = @($wantedNodes | Where-Object {
                @(Get-ProfileDifference -Wanted $_ -Actual $currentTable[(Get-NodeText -Node $_ -XPath 'ProfileName')]).Count -gt 0
            })
        if ($toImport.Count -eq 0) {
            Write-Status "The driver already has every setting in these $($wantedNodes.Count) profiles. Nothing to do."
            return
        }
        $names = @($toImport | ForEach-Object { Get-NodeText -Node $_ -XPath 'ProfileName' })
        Write-Status "$($names.Count) of $($wantedNodes.Count) profiles change: $($names -join ', ')"
        if (-not (Confirm-Change -Action "Import $($names.Count) profiles" -WhatIf:$DryRun -Confirm:$AskFirst)) {
            return
        }

        New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
        $backupPath = Join-Path $DataDir "backup-$timestamp.nip"
        Copy-Item -LiteralPath $currentPath -Destination $backupPath
        Write-Status "Your current settings are saved in $backupPath"

        # Record each profile as it was before this script first changed it.
        $recorded = Get-ProfileTable -Document $journal.Restore
        foreach ($name in $names) {
            if ($recorded.ContainsKey($name) -or $journal.Reset -contains $name) {
                continue
            }
            if ($currentTable.ContainsKey($name)) {
                [void]$journal.Restore.DocumentElement.AppendChild($journal.Restore.ImportNode($currentTable[$name], $true))
            }
            else {
                $journal.Reset.Add($name)
            }
        }
        Save-UndoJournal -Journal $journal

        $importPath = Join-Path $WorkDir 'import.nip'
        Save-Nip -Document (ConvertTo-NipDocument -ProfileNode $toImport) -Path $importPath
        Write-Status 'Importing. Windows asks for administrator rights for this step.'
        $changed = $true
        Invoke-Inspector -ExePath $exe -Arguments "-mergeImport -silent `"$importPath`"" -AsAdministrator

        $after = Get-ProfileTable -Document (Export-DriverProfile -ExePath $exe -Destination (Join-Path $WorkDir 'after.nip'))
        $problems = 0
        foreach ($node in $toImport) {
            $name = Get-NodeText -Node $node -XPath 'ProfileName'
            if (-not $after.ContainsKey($name)) {
                $problems++
                Write-Problem "$name was not imported. One of its programs probably belongs to another profile in your driver."
                continue
            }
            $missing = @(Get-ProfileDifference -Wanted $node -Actual $after[$name])
            if ($missing.Count -gt 0) {
                $problems++
                Write-Problem "$name did not take: $($missing -join ', '). Your driver may not support these settings."
            }
        }
        if ($problems -eq 0) {
            Write-Status "Done. $($names.Count) profiles updated. A game that is running picks them up when it starts again."
        }
        else {
            Write-Status "Done, with $problems profiles not fully applied (see the warnings above)."
        }
        Write-Status "To undo: $UndoCommand"
    }
    catch {
        $Log.Add("ERROR: $_")
        throw
    }
    finally {
        if ($changed) {
            try {
                $action = 'install'
                if ($Undo) {
                    $action = 'undo'
                }
                $lines = @("=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $action ===") + $Log.ToArray()
                [System.IO.File]::AppendAllText((Join-Path $DataDir 'install.log'),
                    ($lines -join [Environment]::NewLine) + [Environment]::NewLine, $Utf8NoBom)
            }
            catch {
                Write-Warning "Could not write the log: $_"
            }
        }
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
