# Simulates NVIDIA Profile Inspector and the driver's profile database for the tests.
#
# The database is an XML file in Profile Inspector's format (FAKE_NPI_STATE). Profiles with
# Predefined="true" ship with the driver and get their <PredefinedExecuteables> back on a
# reset. Settings are the values that differ from NVIDIA's defaults. FAKE_NPI_NOT_FOUND lists
# setting IDs the driver refuses, FAKE_NPI_CONFLICTS programs that belong to another profile,
# FAKE_NPI_EXPORT a file to hand out as the export, and FAKE_NPI_LOG gets each command line.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$arguments = @("$env:FAKE_NPI_ARGS" -split "`n" | Where-Object { $_ })
if ($env:FAKE_NPI_LOG) {
    Add-Content -LiteralPath $env:FAKE_NPI_LOG -Value ($arguments -join ' ')
}

function Read-Xml {
    param([Parameter(Mandatory)] [string] $Path)
    $document = New-Object System.Xml.XmlDocument
    $document.LoadXml([System.IO.File]::ReadAllText($Path))
    return $document
}

function Get-ChildElement {
    param([Parameter(Mandatory)] [System.Xml.XmlElement] $Parent, [Parameter(Mandatory)] [string] $Name)
    $child = $Parent.SelectSingleNode($Name)
    if (-not $child) {
        $child = $Parent.AppendChild($Parent.OwnerDocument.CreateElement($Name))
    }
    return $child
}

if ($arguments -contains '-exportCustomized') {
    $target = Join-Path $env:FAKE_NPI_DIR ('CustomProfiles_{0:yyyy-MM-dd_HH-mm-ss}.nip' -f (Get-Date))
    if ($env:FAKE_NPI_EXPORT) {
        [System.IO.File]::WriteAllBytes($target, [System.IO.File]::ReadAllBytes($env:FAKE_NPI_EXPORT))
        exit 0
    }
    $state = Read-Xml -Path $env:FAKE_NPI_STATE
    $export = New-Object System.Xml.XmlDocument
    $root = $export.AppendChild($export.CreateElement('ArrayOfProfile'))
    foreach ($node in $state.DocumentElement.SelectNodes('Profile')) {
        if ($node.GetAttribute('Predefined') -eq 'true' -and $node.SelectNodes('Settings/ProfileSetting').Count -eq 0) {
            continue
        }
        $copy = $export.ImportNode($node, $true)
        $copy.RemoveAttribute('Predefined')
        $predefinedApps = $copy.SelectSingleNode('PredefinedExecuteables')
        if ($predefinedApps) {
            [void]$copy.RemoveChild($predefinedApps)
        }
        [void]$root.AppendChild($copy)
    }
    # Like Profile Inspector: UTF-8 with a BOM and CRLF, but an XML declaration that says utf-16.
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Indent = $true
    $builder = New-Object System.Text.StringBuilder
    $writer = [System.Xml.XmlWriter]::Create($builder, $settings)
    $export.Save($writer)
    $writer.Dispose()
    [System.IO.File]::WriteAllText($target, $builder.ToString(), (New-Object System.Text.UTF8Encoding $true))
    exit 0
}

$files = @($arguments | Where-Object { $_ -like '*.nip' -and (Test-Path -LiteralPath $_ -PathType Leaf) })
if ($files.Count -eq 0) {
    exit 0
}

# The import rules of Profile Inspector's DrsImportService: merge adds programs and writes the
# listed settings; replace first resets the profile, then keeps exactly the listed programs.
$replace = $arguments -notcontains '-mergeImport'
$notFound = @("$env:FAKE_NPI_NOT_FOUND" -split ',' | Where-Object { $_ })
$conflicts = @("$env:FAKE_NPI_CONFLICTS" -split ',' | Where-Object { $_ })
$state = Read-Xml -Path $env:FAKE_NPI_STATE
foreach ($file in $files) {
    foreach ($imported in (Read-Xml -Path $file).DocumentElement.SelectNodes('Profile')) {
        $name = $imported.SelectSingleNode('ProfileName').InnerText
        $target = $null
        foreach ($node in $state.DocumentElement.SelectNodes('Profile')) {
            if ($node.SelectSingleNode('ProfileName').InnerText -eq $name) {
                $target = $node
            }
        }
        $created = -not $target
        if ($created) {
            $target = $state.DocumentElement.AppendChild($state.CreateElement('Profile'))
            (Get-ChildElement -Parent $target -Name 'ProfileName').InnerText = $name
        }
        $apps = Get-ChildElement -Parent $target -Name 'Executeables'
        $settings = Get-ChildElement -Parent $target -Name 'Settings'

        if ($replace) {
            $settings.RemoveAll()
            if ($target.GetAttribute('Predefined') -eq 'true') {
                $apps.RemoveAll()
                foreach ($app in $target.SelectNodes('PredefinedExecuteables/string')) {
                    [void]$apps.AppendChild($app.Clone())
                }
            }
            $listed = @($imported.SelectNodes('Executeables/string') | ForEach-Object { $_.InnerText })
            foreach ($app in @($apps.SelectNodes('string'))) {
                if ($listed -notcontains $app.InnerText) {
                    [void]$apps.RemoveChild($app)
                }
            }
        }

        $present = @($apps.SelectNodes('string') | ForEach-Object { $_.InnerText })
        $failed = $false
        foreach ($app in $imported.SelectNodes('Executeables/string')) {
            if ($present -contains $app.InnerText) {
                continue
            }
            if ($conflicts -contains $app.InnerText) {
                $failed = $true
                break
            }
            [void]$apps.AppendChild($state.ImportNode($app, $true))
        }
        if ($failed) {
            if ($created) {
                [void]$state.DocumentElement.RemoveChild($target)
            }
            continue
        }

        foreach ($setting in $imported.SelectNodes('Settings/ProfileSetting')) {
            $id = $setting.SelectSingleNode('SettingID').InnerText
            if ($notFound -contains $id) {
                continue
            }
            $copy = $state.ImportNode($setting, $true)
            $existing = $settings.SelectSingleNode("ProfileSetting[SettingID='$id']")
            if ($existing) {
                [void]$settings.ReplaceChild($copy, $existing)
            }
            else {
                [void]$settings.AppendChild($copy)
            }
        }
    }
}
$state.Save($env:FAKE_NPI_STATE)
exit 0
