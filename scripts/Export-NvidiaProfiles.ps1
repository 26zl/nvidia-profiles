#Requires -Version 5.1

<#
.SYNOPSIS
    Backs up every customized NVIDIA driver profile into this repository.

.DESCRIPTION
    Runs NVIDIA Profile Inspector with -exportCustomized. That only reads the driver's
    profile database and writes a .nip file; it changes no driver setting.

    The export is then written into the repository:

      profiles/all-profiles.nip   every customized profile in one file
      profiles/global/            the global profile (Base Profile) and display profiles
      profiles/games/             one .nip file per game
      profiles/apps/              one .nip file per program that is not a game
      SETTINGS.md                 every setting as a readable table

    The .nip files are stored as UTF-8 without a BOM, with LF line endings and an XML
    declaration that says utf-8. Profile Inspector's own exports declare utf-16 although
    the bytes are UTF-8, which trips other XML tools. Profile Inspector reads .nip files
    as plain text and ignores the declaration, so it imports both forms the same way.

    Every written file is read back and compared with Profile Inspector's own export
    before the script finishes. Files of profiles that no longer exist are removed.

    Profile Inspector asks for administrator rights when it starts. The export only reads
    the driver, so the script starts it without them and no UAC prompt appears.

.PARAMETER InspectorPath
    Full path to nvidiaProfileInspector.exe. By default the script uses the winget
    install (Orbmu2k.nvidiaProfileInspector), then nvidiaProfileInspector.exe or nvpi.exe
    from PATH, then the copy that install.ps1 downloads. It passes over a copy in a folder
    it may not write to, because Profile Inspector writes its export next to itself.

.PARAMETER Commit
    Commit profiles/ and SETTINGS.md with git. Then push, when the branch has an upstream
    and is ahead of it, which also sends a commit whose push failed on an earlier run.

.PARAMETER AllowRemoval
    Accept an export that has fewer profiles than the backup, or more than 20% fewer
    settings. Without it the script stops before writing anything, because that is what
    a clean driver install looks like, and the backup would be overwritten with it.

.EXAMPLE
    .\scripts\Export-NvidiaProfiles.ps1

    Exports the profiles and updates the files. Review with git diff, then commit.

.EXAMPLE
    .\scripts\Export-NvidiaProfiles.ps1 -Commit

    Exports, commits and pushes in one go.
#>
[CmdletBinding()]
param(
    [string] $InspectorPath,
    [switch] $Commit,
    [switch] $AllowRemoval
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Profiles of programs that are not games. Every other profile that is not global goes to
# profiles/games. Add a name here when a program shows up among the games.
$AppProfileNames = @(
    'Discord'
    'Ollama'
    'Steam Web Helper Service'
    'Valve Steam WebHelper'
)

$RepoRoot = Split-Path -Parent $PSScriptRoot
$ProfilesDir = Join-Path $RepoRoot 'profiles'
$SettingsDocPath = Join-Path $RepoRoot 'SETTINGS.md'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Status {
    param([Parameter(Mandatory)] [string] $Message)
    Write-Information -MessageData $Message -InformationAction Continue
}

function Resolve-LinkTarget {
    param([Parameter(Mandatory)] [string] $Path)

    $item = Get-Item -LiteralPath $Path -Force
    $target = $null
    if ($item.PSObject.Properties['LinkTarget'] -and $item.LinkTarget) {
        $target = $item.LinkTarget
    }
    elseif ($item.PSObject.Properties['Target'] -and $item.Target) {
        $target = @($item.Target)[0]
    }
    if (-not $target) {
        return $item.FullName
    }
    if (-not [System.IO.Path]::IsPathRooted($target)) {
        $target = Join-Path $item.DirectoryName $target
    }
    return (Resolve-Path -LiteralPath $target).ProviderPath
}

function Test-WritableFolder {
    param([Parameter(Mandatory)] [string] $Path)

    $probe = Join-Path $Path ([System.IO.Path]::GetRandomFileName())
    try {
        [System.IO.File]::WriteAllBytes($probe, [byte[]]@())
        Remove-Item -LiteralPath $probe -Force
        return $true
    }
    catch {
        return $false
    }
}

function Find-ProfileInspector {
    param([string] $Path)

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "NVIDIA Profile Inspector was not found at '$Path'."
        }
        $candidates.Add((Resolve-LinkTarget -Path (Resolve-Path -LiteralPath $Path).ProviderPath))
    }
    else {
        $wingetPackages = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
        if (Test-Path -LiteralPath $wingetPackages) {
            Get-ChildItem -LiteralPath $wingetPackages -Directory -Filter 'Orbmu2k.nvidiaProfileInspector*' |
                ForEach-Object { Join-Path $_.FullName 'nvidiaProfileInspector.exe' } |
                Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
                ForEach-Object { $candidates.Add($_) }
        }

        foreach ($name in 'nvidiaProfileInspector.exe', 'nvpi.exe') {
            $command = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if ($command) {
                $candidates.Add((Resolve-LinkTarget -Path $command.Source))
            }
        }

        $installerCopy = Join-Path $env:LOCALAPPDATA 'nvidia-profiles\tools'
        if (Test-Path -LiteralPath $installerCopy) {
            $found = Get-ChildItem -LiteralPath $installerCopy -Recurse -File -Filter 'nvidiaProfileInspector.exe' |
                Sort-Object -Property { $_.VersionInfo.FileMajorPart }, { $_.VersionInfo.FileMinorPart },
                    { $_.VersionInfo.FileBuildPart }, { $_.VersionInfo.FilePrivatePart } -Descending |
                Select-Object -First 1
            if ($found) {
                $candidates.Add($found.FullName)
            }
        }

        if ($candidates.Count -eq 0) {
            throw 'NVIDIA Profile Inspector was not found. Install it with: winget install --id Orbmu2k.nvidiaProfileInspector --exact'
        }
    }

    # Profile Inspector writes its export next to its executable. Where it may not, it shows an
    # error box and waits for an answer, which nobody gives in a scheduled task.
    foreach ($candidate in $candidates) {
        if (Test-WritableFolder -Path (Split-Path -Parent $candidate)) {
            return $candidate
        }
    }
    throw ("NVIDIA Profile Inspector writes its export next to its executable, and '$(Split-Path -Parent $candidates[0])' " +
        'is not writable without administrator rights, as with a winget install for all users. Copy that folder to a ' +
        'place you can write to and pass the copy with -InspectorPath, or run this script from an elevated terminal.')
}

function Invoke-ProfileInspector {
    param(
        [Parameter(Mandatory)] [string] $ExePath,
        [Parameter(Mandatory)] [string] $Argument,
        [Parameter(Mandatory)] [string] $WorkingDirectory
    )

    # The manifest asks for administrator rights, which reading the driver does not need.
    # RunAsInvoker skips the UAC prompt, so a scheduled task can run it too.
    $previousLayer = $env:__COMPAT_LAYER
    $env:__COMPAT_LAYER = 'RunAsInvoker'
    try {
        $process = Start-Process -FilePath $ExePath -ArgumentList $Argument -WorkingDirectory $WorkingDirectory -PassThru
    }
    finally {
        $env:__COMPAT_LAYER = $previousLayer
    }
    # Reading the handle now keeps ExitCode available after the process has ended.
    $null = $process.Handle
    if (-not $process.WaitForExit(120000)) {
        try { $process.Kill() } catch { Write-Verbose "Could not stop Profile Inspector: $_" }
        throw "NVIDIA Profile Inspector did not finish '$Argument' within two minutes."
    }
    if ($process.ExitCode -ne 0) {
        throw "NVIDIA Profile Inspector exited with code $($process.ExitCode) on '$Argument'."
    }
}

function Export-CustomizedProfile {
    param(
        [Parameter(Mandatory)] [string] $ExePath,
        [Parameter(Mandatory)] [string] $Destination
    )

    # Profile Inspector writes CustomProfiles_<timestamp>.nip next to its executable.
    $exeDir = Split-Path -Parent $ExePath
    $started = (Get-Date).AddSeconds(-5)
    Invoke-ProfileInspector -ExePath $ExePath -Argument '-exportCustomized' -WorkingDirectory $exeDir

    $export = Get-ChildItem -LiteralPath $exeDir -Filter 'CustomProfiles_*.nip' -File |
        Where-Object { $_.LastWriteTime -ge $started } |
        Sort-Object -Property LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $export) {
        throw "NVIDIA Profile Inspector finished, but no CustomProfiles_*.nip appeared in '$exeDir', where it writes its export."
    }

    $target = Join-Path $Destination $export.Name
    Move-Item -LiteralPath $export.FullName -Destination $target
    return $target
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
    return $null
}

function ConvertFrom-HexText {
    param([string] $Text)

    if (-not $Text) {
        return $null
    }
    try {
        return [Convert]::ToUInt32($Text.Trim(), 16)
    }
    catch {
        return $null
    }
}

function Read-NipDocument {
    param([Parameter(Mandatory)] [string] $Path)

    # Read as text, like Profile Inspector: its exports are UTF-8 but declare utf-16.
    # Only indentation is dropped, because some setting names are a single space.
    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $true
    $document.LoadXml([System.IO.File]::ReadAllText($Path))

    $indentation = @($document.SelectNodes('//text()[normalize-space(.) = ""]') |
            Where-Object { $_.ParentNode -and $_.ParentNode.SelectSingleNode('*') })
    foreach ($node in $indentation) {
        [void]$node.ParentNode.RemoveChild($node)
    }

    if (-not $document.DocumentElement -or $document.DocumentElement.Name -ne 'ArrayOfProfile') {
        throw "'$Path' is not a Profile Inspector export (no ArrayOfProfile root element)."
    }
    return $document
}

function Get-ProfileMap {
    param([Parameter(Mandatory)] [System.Xml.XmlDocument] $Document)

    $map = [ordered]@{}
    foreach ($profileNode in $Document.DocumentElement.SelectNodes('Profile')) {
        $name = Get-NodeText -Node $profileNode -XPath 'ProfileName'
        if (-not $name) {
            throw 'The export contains a profile without a name.'
        }
        if ($map.Contains($name)) {
            throw "The export contains the profile '$name' twice."
        }
        $map[$name] = $profileNode.OuterXml
    }
    return $map
}

function Write-NipFile {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode[]] $ProfileNode,
        [Parameter(Mandatory)] [string] $Path
    )

    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $true
    [void]$document.AppendChild($document.CreateXmlDeclaration('1.0', 'utf-8', $null))
    $root = $document.AppendChild($document.CreateElement('ArrayOfProfile'))
    foreach ($node in $ProfileNode) {
        [void]$root.AppendChild($document.ImportNode($node, $true))
    }

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Indent = $true
    $settings.IndentChars = '  '
    $settings.NewLineChars = "`n"
    $settings.Encoding = $Utf8NoBom

    $buffer = New-Object System.IO.MemoryStream
    $writer = [System.Xml.XmlWriter]::Create($buffer, $settings)
    try {
        $document.Save($writer)
    }
    finally {
        $writer.Dispose()
    }
    $text = $Utf8NoBom.GetString($buffer.ToArray()) + "`n"
    [System.IO.File]::WriteAllText($Path, $text, $Utf8NoBom)
}

function Get-SafeFileName {
    param([Parameter(Mandatory)] [string] $Name)

    $safe = $Name -replace '\s*:\s*', ' - '
    $safe = $safe -replace '[<>"/\\|?*\x00-\x1F]', '-'
    $safe = ($safe -replace '\s{2,}', ' ').Trim().TrimEnd('.')
    if (-not $safe) {
        $safe = 'profile'
    }
    if ($safe -match '^(CON|PRN|AUX|NUL|COM\d|LPT\d)$') {
        $safe = "_$safe"
    }
    return $safe
}

function Get-ProfileCategory {
    param([Parameter(Mandatory)] [string] $Name)

    # Display profiles are named after the monitor's EDID ID, such as 0x6C50:0x3401.
    if ($Name -eq 'Base Profile' -or $Name -match '^0x[0-9A-Fa-f]{4}:0x[0-9A-Fa-f]{4}$') {
        return 'global'
    }
    if ($AppProfileNames -contains $Name) {
        return 'apps'
    }
    return 'games'
}

function Get-SettingCatalog {
    param([string[]] $Path)

    # Later files win, so the list Profile Inspector shows in its UI goes last.
    $catalog = @{}
    foreach ($file in $Path) {
        if (-not $file -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
            continue
        }
        $document = New-Object System.Xml.XmlDocument
        $document.Load($file)
        foreach ($setting in $document.SelectNodes('/CustomSettingNames/Settings/CustomSetting')) {
            $id = ConvertFrom-HexText (Get-NodeText -Node $setting -XPath 'HexSettingID')
            if ($null -eq $id) {
                continue
            }
            $values = @{}
            foreach ($value in $setting.SelectNodes('SettingValues/CustomSettingValue')) {
                $number = ConvertFrom-HexText (Get-NodeText -Node $value -XPath 'HexValue')
                $label = Get-NodeText -Node $value -XPath 'UserfriendlyName'
                if ($null -ne $number -and $label) {
                    $values[$number] = $label
                }
            }
            $catalog[$id] = [pscustomobject]@{
                Name   = Get-NodeText -Node $setting -XPath 'UserfriendlyName'
                Values = $values
            }
        }
    }
    return $catalog
}

function Get-GpuInfo {
    $info = [pscustomobject]@{ Name = 'unknown'; Driver = 'unknown' }
    $smi = Get-Command -Name 'nvidia-smi.exe' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $smi) {
        return $info
    }
    # Windows PowerShell 5.1 turns redirected stderr into errors, so relax the preference here.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # Collect all output first: stopping the pipeline early leaves $LASTEXITCODE unset.
        $output = @(& $smi.Source --query-gpu=name,driver_version --format=csv,noheader 2>$null)
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    $line = $output | Where-Object { $_ -is [string] -and $_.Trim() } | Select-Object -First 1
    if ($exitCode -eq 0 -and $line) {
        $parts = $line -split ',', 2
        if ($parts.Count -eq 2) {
            $info.Name = $parts[0].Trim()
            $info.Driver = $parts[1].Trim()
        }
    }
    return $info
}

function ConvertTo-MarkdownCell {
    param([string] $Text)

    if ($null -eq $Text) {
        return ''
    }
    return (($Text -replace '\|', '\|') -replace '[\r\n]+', ' ').Trim()
}

function Get-MarkdownAnchor {
    param([Parameter(Mandatory)] [string] $Heading)

    # Same rule as GitHub: lower case, drop punctuation, spaces become hyphens.
    return (($Heading.ToLowerInvariant() -replace '[^\p{L}\p{Nd}\p{Mn}\p{Pc} -]', '') -replace ' ', '-')
}

function ConvertTo-UrlPath {
    param([Parameter(Mandatory)] [string] $RelativePath)

    # Percent-encode by hand: [uri]::EscapeDataString encodes parentheses in PowerShell 7
    # but not in Windows PowerShell 5.1, and the output must not depend on the version.
    $segments = foreach ($segment in ($RelativePath -split '/')) {
        $builder = New-Object System.Text.StringBuilder
        foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes($segment)) {
            if ($byte -lt 128 -and ([char]$byte) -match '[A-Za-z0-9._~-]') {
                [void]$builder.Append([char]$byte)
            }
            else {
                [void]$builder.Append(('%{0:X2}' -f $byte))
            }
        }
        $builder.ToString()
    }
    return ($segments -join '/')
}

function Get-SettingRow {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlNode] $Setting,
        [Parameter(Mandatory)] [hashtable] $Catalog
    )

    $id = [uint32](Get-NodeText -Node $Setting -XPath 'SettingID')
    $rawValue = Get-NodeText -Node $Setting -XPath 'SettingValue'
    $valueType = Get-NodeText -Node $Setting -XPath 'ValueType'
    $entry = $Catalog[$id]

    $name = $null
    if ($entry -and $entry.Name) {
        $name = $entry.Name
    }
    if (-not $name) {
        $name = (Get-NodeText -Node $Setting -XPath 'SettingNameInfo')
    }
    if (-not $name -or -not $name.Trim()) {
        $name = 'Unnamed setting'
    }

    $value = $rawValue
    $raw = ''
    if ($valueType -eq 'Dword') {
        $number = [uint32]$rawValue
        $raw = '0x{0:X8}' -f $number
        $value = "$number"
        if ($entry -and $entry.Values.ContainsKey($number)) {
            # Drop placeholders such as "(${DlssVersion})" that only make sense in the UI.
            $value = ($entry.Values[$number] -replace '\s*\(\$\{[^}]*\}\)', '').Trim()
        }
    }

    return [pscustomobject]@{
        Name  = $name.Trim()
        Value = $value
        Raw   = $raw
        Id    = '0x{0:X8}' -f $id
    }
}

function ConvertTo-SettingsMarkdown {
    param(
        [Parameter(Mandatory)] [object[]] $Entry,
        [Parameter(Mandatory)] [pscustomobject] $Gpu,
        [Parameter(Mandatory)] [string] $InspectorVersion
    )

    $sections = @(
        @{ Key = 'global'; Title = 'Global' }
        @{ Key = 'games'; Title = 'Games' }
        @{ Key = 'apps'; Title = 'Programs' }
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# Settings in every profile')
    $lines.Add('')
    $lines.Add('Generated by `scripts/Export-NvidiaProfiles.ps1` from NVIDIA Profile Inspector''s export. Do not edit it by hand.')
    $lines.Add('')
    $lines.Add("- GPU: $($Gpu.Name)")
    $lines.Add("- NVIDIA driver: $($Gpu.Driver)")
    $lines.Add("- NVIDIA Profile Inspector: $InspectorVersion")
    $lines.Add('')
    $lines.Add('Each profile lists the settings that were changed from NVIDIA''s predefined values, by the NVIDIA App, the NVIDIA Control Panel or Profile Inspector. A game gets every setting that is not listed from NVIDIA''s own defaults for that game, and otherwise from the global profile (Base Profile).')
    $lines.Add('')
    $lines.Add('Setting and value names come from Profile Inspector. "Raw" is the value stored in the driver.')

    foreach ($section in $sections) {
        $members = @($Entry | Where-Object { $_.Category -eq $section.Key })
        if ($members.Count -eq 0) {
            continue
        }
        $lines.Add('')
        $lines.Add("## $($section.Title)")
        $lines.Add('')
        $lines.Add('| Profile | Settings | File |')
        $lines.Add('| --- | ---: | --- |')
        foreach ($item in $members) {
            $anchor = Get-MarkdownAnchor -Heading $item.Name
            $link = ConvertTo-UrlPath -RelativePath $item.RelativePath
            $lines.Add("| [$(ConvertTo-MarkdownCell $item.Name)](#$anchor) | $($item.SettingCount) | [$(ConvertTo-MarkdownCell $item.FileName)]($link) |")
        }

        foreach ($item in $members) {
            $lines.Add('')
            $lines.Add("### $($item.Name)")
            $lines.Add('')
            if ($item.Name -match '^0x[0-9A-Fa-f]{4}:0x[0-9A-Fa-f]{4}$') {
                $lines.Add('Display profile: the driver keeps settings for one monitor here, named after its EDID ID.')
                $lines.Add('')
            }
            elseif ($item.Executables.Count -gt 0) {
                $exeList = ($item.Executables | ForEach-Object { '`' + $_ + '`' }) -join ', '
                $lines.Add("Applies to: $exeList")
                $lines.Add('')
            }
            if ($item.Rows.Count -eq 0) {
                $lines.Add('No changed settings; the profile only exists.')
                continue
            }
            $lines.Add('| Setting | Value | Raw | ID |')
            $lines.Add('| --- | --- | --- | --- |')
            foreach ($row in ($item.Rows | Sort-Object -Property Name, Id)) {
                $rawCell = ''
                if ($row.Raw) {
                    $rawCell = '`' + $row.Raw + '`'
                }
                $lines.Add("| $(ConvertTo-MarkdownCell $row.Name) | $(ConvertTo-MarkdownCell $row.Value) | $rawCell | ``$($row.Id)`` |")
            }
        }
    }

    return (($lines -join "`n") + "`n")
}

$exe = Find-ProfileInspector -Path $InspectorPath
$inspectorVersion = (Get-Item -LiteralPath $exe).VersionInfo.FileVersion
Write-Status "NVIDIA Profile Inspector $inspectorVersion : $exe"

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ('nvidia-profiles-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir | Out-Null
try {
    $exportPath = Export-CustomizedProfile -ExePath $exe -Destination $workDir
    Write-Status "Exported: $(Split-Path -Leaf $exportPath)"

    $source = Read-NipDocument -Path $exportPath
    $sourceMap = Get-ProfileMap -Document $source
    if ($sourceMap.Count -eq 0) {
        throw 'The export contains no profiles.'
    }
    if (-not $sourceMap.Contains('Base Profile')) {
        Write-Warning 'The export has no Base Profile, so the global profile is unchanged from NVIDIA''s defaults.'
    }

    # A clean driver install wipes the profiles. Exporting before restoring would then
    # overwrite the backup, so stop when profiles vanish or many settings are gone.
    $allProfilesPath = Join-Path $ProfilesDir 'all-profiles.nip'
    if (Test-Path -LiteralPath $allProfilesPath -PathType Leaf) {
        $backup = Read-NipDocument -Path $allProfilesPath
        $backupMap = Get-ProfileMap -Document $backup
        $missing = @($backupMap.Keys | Where-Object { -not $sourceMap.Contains($_) })
        $backupSettings = $backup.SelectNodes('/ArrayOfProfile/Profile/Settings/ProfileSetting').Count
        $exportSettings = $source.SelectNodes('/ArrayOfProfile/Profile/Settings/ProfileSetting').Count
        $settingsDropped = $exportSettings -lt [math]::Floor($backupSettings * 0.8)
        if (($missing.Count -gt 0 -or $settingsDropped) -and -not $AllowRemoval) {
            $details = @()
            if ($missing.Count -gt 0) {
                $details += "profiles in the backup but not in the driver: $($missing -join ', ')"
            }
            if ($settingsDropped) {
                $details += "settings: $backupSettings in the backup, $exportSettings in the driver"
            }
            throw ("The driver holds less than the backup ($($details -join '; ')). Nothing was written. " +
                'After a clean driver install, restore first with .\install.ps1. ' +
                'If you removed the settings on purpose, run the script again with -AllowRemoval.')
        }
    }

    # Setting names for SETTINGS.md: Reference.xml ships next to the executable, and
    # -createCSN writes the list Profile Inspector shows into the working directory.
    try {
        Invoke-ProfileInspector -ExePath $exe -Argument '-createCSN' -WorkingDirectory $workDir
    }
    catch {
        Write-Warning "Could not read Profile Inspector's setting names, so SETTINGS.md shows fewer names: $_"
    }
    $catalog = Get-SettingCatalog -Path @(
        (Join-Path (Split-Path -Parent $exe) 'Reference.xml')
        (Join-Path $workDir 'CustomSettingNames.xml')
    )

    foreach ($folder in 'global', 'games', 'apps') {
        New-Item -ItemType Directory -Path (Join-Path $ProfilesDir $folder) -Force | Out-Null
    }

    $written = @{}
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($profileNode in $source.DocumentElement.SelectNodes('Profile')) {
        $name = Get-NodeText -Node $profileNode -XPath 'ProfileName'
        $category = Get-ProfileCategory -Name $name
        $baseName = Get-SafeFileName -Name $name
        $fileName = "$baseName.nip"
        $suffix = 2
        while ($written.ContainsKey("$category/$fileName".ToLowerInvariant())) {
            $fileName = "$baseName ($suffix).nip"
            $suffix++
        }
        $relativePath = "profiles/$category/$fileName"
        $written["$category/$fileName".ToLowerInvariant()] = $name

        Write-NipFile -ProfileNode $profileNode -Path (Join-Path (Join-Path $ProfilesDir $category) $fileName)

        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($setting in $profileNode.SelectNodes('Settings/ProfileSetting')) {
            $rows.Add((Get-SettingRow -Setting $setting -Catalog $catalog))
        }
        $executables = @($profileNode.SelectNodes('Executeables/string') | ForEach-Object { $_.InnerText })

        $entries.Add([pscustomobject]@{
                Name         = $name
                Category     = $category
                FileName     = $fileName
                RelativePath = $relativePath
                SettingCount = $rows.Count
                Rows         = $rows
                Executables  = $executables
            })
    }

    $everyProfile = [System.Xml.XmlNode[]]@($source.DocumentElement.SelectNodes('Profile'))
    Write-NipFile -ProfileNode $everyProfile -Path $allProfilesPath

    # Remove files of profiles that no longer exist. Git history keeps them.
    foreach ($folder in 'global', 'games', 'apps') {
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $ProfilesDir $folder) -Filter '*.nip' -File) {
            if (-not $written.ContainsKey("$folder/$($file.Name)".ToLowerInvariant())) {
                Remove-Item -LiteralPath $file.FullName
                Write-Status "Removed (profile no longer exists): profiles/$folder/$($file.Name)"
            }
        }
    }

    # Read everything back and compare it with Profile Inspector's own export.
    $allMap = Get-ProfileMap -Document (Read-NipDocument -Path $allProfilesPath)
    $splitMap = [ordered]@{}
    foreach ($entry in $entries) {
        $fileMap = Get-ProfileMap -Document (Read-NipDocument -Path (Join-Path $RepoRoot $entry.RelativePath))
        foreach ($key in $fileMap.Keys) {
            $splitMap[$key] = $fileMap[$key]
        }
    }
    foreach ($check in @(@{ Label = 'profiles/all-profiles.nip'; Map = $allMap }, @{ Label = 'the per-profile files'; Map = $splitMap })) {
        if ($check.Map.Count -ne $sourceMap.Count) {
            throw "$($check.Label) holds $($check.Map.Count) profiles, but the export holds $($sourceMap.Count)."
        }
        foreach ($key in $sourceMap.Keys) {
            if (-not $check.Map.Contains($key) -or $check.Map[$key] -cne $sourceMap[$key]) {
                throw "The profile '$key' in $($check.Label) differs from Profile Inspector's export."
            }
        }
    }

    $gpu = Get-GpuInfo
    $orderedEntries = @($entries | Sort-Object -Property @{ Expression = { $_.Name.ToLowerInvariant() } })
    $markdown = ConvertTo-SettingsMarkdown -Entry $orderedEntries -Gpu $gpu -InspectorVersion $inspectorVersion
    [System.IO.File]::WriteAllText($SettingsDocPath, $markdown, $Utf8NoBom)

    $counts = $entries | Group-Object -Property Category | Sort-Object -Property Name | ForEach-Object { "$($_.Name): $($_.Count)" }
    Write-Status "Saved $($entries.Count) profiles ($($counts -join ', ')). Driver $($gpu.Driver). Every file matches the export."
}
finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($Commit) {
    $null = Get-Command -Name git -CommandType Application
    Push-Location -LiteralPath $RepoRoot
    try {
        # Only these paths are staged and committed; anything else you have staged stays out.
        git add -- profiles SETTINGS.md
        if ($LASTEXITCODE -ne 0) { throw 'git add failed.' }
        git diff --cached --quiet -- profiles SETTINGS.md
        if ($LASTEXITCODE -eq 0) {
            Write-Status 'No changes since the last backup; nothing to commit.'
        }
        else {
            git commit --quiet -m "Back up NVIDIA profiles ($(Get-Date -Format 'yyyy-MM-dd'), driver $($gpu.Driver))" -- profiles SETTINGS.md
            if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }
            Write-Status 'Committed the changes.'
        }

        # Push whenever the branch is ahead, so a commit whose push failed earlier goes out now.
        $branchRef = git symbolic-ref -q HEAD
        $upstream = $null
        if ($LASTEXITCODE -eq 0 -and $branchRef) {
            $upstream = git for-each-ref --format='%(upstream:short)' $branchRef
        }
        if (-not $upstream) {
            Write-Warning 'The branch has no upstream, so nothing was pushed.'
        }
        else {
            $ahead = git rev-list --count "$upstream..HEAD"
            if ($LASTEXITCODE -ne 0) { throw "git could not compare the branch with $upstream." }
            if ([int]$ahead -gt 0) {
                git push --quiet
                if ($LASTEXITCODE -ne 0) { throw 'git push failed. The commit is saved locally, and the next run with -Commit pushes it.' }
                Write-Status "Pushed $ahead commit(s) to $upstream."
            }
        }
    }
    finally {
        Pop-Location
    }
}
else {
    Write-Status 'Review the changes with "git status" and "git diff", then commit them (or run again with -Commit).'
}
