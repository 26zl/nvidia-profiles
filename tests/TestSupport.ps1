# Helpers for the tests. Dot-source this file in BeforeAll.

function Build-FakeInspector {
    # Compiles a stand-in nvidiaProfileInspector.exe, file version 3.0.2.3, into $Directory.
    param([Parameter(Mandatory)] [string] $Directory)
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $exe = Join-Path $Directory 'nvidiaProfileInspector.exe'
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $output = & $csc /nologo /target:winexe "/out:$exe" (Join-Path $PSScriptRoot 'FakeInspector.cs') 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "csc.exe could not build the fake Profile Inspector: $output"
    }
    $env:FAKE_NPI_SCRIPT = Join-Path $PSScriptRoot 'FakeInspector.ps1'
    return $exe
}

function Write-FakeDriver {
    param([Parameter(Mandatory)] [string] $Xml)
    [System.IO.File]::WriteAllText($env:FAKE_NPI_STATE, $Xml)
}

function Get-FakeDriverProfile {
    param([Parameter(Mandatory)] [string] $ProfileName)
    $state = New-Object System.Xml.XmlDocument
    $state.Load($env:FAKE_NPI_STATE)
    foreach ($node in $state.DocumentElement.SelectNodes('Profile')) {
        if ($node.SelectSingleNode('ProfileName').InnerText -eq $ProfileName) {
            return $node
        }
    }
    return $null
}

function Get-FakeDriverSetting {
    # The settings of one profile in the fake driver as @{ id = value }, or $null without that profile.
    param([Parameter(Mandatory)] [string] $ProfileName)
    $node = Get-FakeDriverProfile -ProfileName $ProfileName
    if (-not $node) {
        return $null
    }
    $values = @{}
    foreach ($setting in $node.SelectNodes('Settings/ProfileSetting')) {
        $values[$setting.SelectSingleNode('SettingID').InnerText] = $setting.SelectSingleNode('SettingValue').InnerText
    }
    return $values
}

function Get-FakeDriverProgram {
    param([Parameter(Mandatory)] [string] $ProfileName)
    $node = Get-FakeDriverProfile -ProfileName $ProfileName
    if (-not $node) {
        return $null
    }
    return @($node.SelectNodes('Executeables/string') | ForEach-Object { $_.InnerText } | Sort-Object)
}

function ConvertTo-SettingXml {
    param([Parameter(Mandatory)] [hashtable] $Setting)
    $xml = foreach ($id in $Setting.Keys) {
        "<ProfileSetting><SettingNameInfo>test</SettingNameInfo><SettingID>$id</SettingID><SettingValue>$($Setting[$id])</SettingValue><ValueType>Dword</ValueType></ProfileSetting>"
    }
    return ($xml -join '')
}
