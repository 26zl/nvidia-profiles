[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares variables between blocks.')]
param()

BeforeDiscovery {
    $root = Split-Path -Parent $PSScriptRoot
    $ProfileFiles = @(Get-ChildItem -LiteralPath (Join-Path $root 'profiles') -Recurse -Filter '*.nip' -File |
            ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($root.Length + 1) } })
    # Not -Include: Windows PowerShell 5.1 ignores it together with -LiteralPath.
    $ScriptFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File |
            Where-Object { $_.Extension -in '.ps1', '.cs' -and $_.FullName -notlike '*\.git\*' } |
            ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($root.Length + 1) } })
    # The scripts with a help comment, each with the first line of its synopsis.
    $HelpFiles = @(foreach ($file in $ScriptFiles) {
            $synopsis = [regex]::Match([System.IO.File]::ReadAllText($file.Path), '(?m)^\.SYNOPSIS\r?\n\s*(\S.*?)\s*$')
            if ($synopsis.Success) {
                @{ Path = $file.Path; Name = $file.Name; Synopsis = $synopsis.Groups[1].Value }
            }
        })
}

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot

    function Get-ProfileXml {
        # Profile name to XML, without indentation, so that files compare by content.
        param([Parameter(Mandatory)] [string] $Path)
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml([System.IO.File]::ReadAllText($Path))
        $map = @{}
        foreach ($node in $document.DocumentElement.SelectNodes('Profile')) {
            $map[$node.SelectSingleNode('ProfileName').InnerText] = $node.OuterXml
        }
        return $map
    }
}

Describe 'Profile files' {
    It '<Name> is UTF-8 without a BOM and ends lines with LF' -ForEach $ProfileFiles {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        $bytes -contains [byte]13 | Should -BeFalse
        $bytes[-1] | Should -Be 10
    }

    It '<Name> is a Profile Inspector file' -ForEach $ProfileFiles {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml([System.IO.File]::ReadAllText($Path))
        $document.DocumentElement.Name | Should -Be 'ArrayOfProfile'
        foreach ($node in $document.DocumentElement.SelectNodes('Profile')) {
            $node.SelectSingleNode('ProfileName').InnerText | Should -Not -BeNullOrEmpty
            foreach ($setting in $node.SelectNodes('Settings/ProfileSetting')) {
                $setting.SelectSingleNode('SettingID').InnerText | Should -Match '^\d{1,10}$'
                $type = $setting.SelectSingleNode('ValueType').InnerText
                $type | Should -BeIn @('Dword', 'AnsiString', 'String', 'Binary', 'Qword')
                if ($type -eq 'Dword') {
                    $setting.SelectSingleNode('SettingValue').InnerText | Should -Match '^\d{1,10}$'
                }
            }
        }
    }

    It 'all-profiles.nip holds exactly the profiles of the other files, one per file' {
        $all = Get-ProfileXml -Path (Join-Path $RepoRoot 'profiles\all-profiles.nip')
        $split = @{}
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'profiles') -Recurse -Filter '*.nip' -File) {
            if ($file.Name -eq 'all-profiles.nip') {
                continue
            }
            $map = Get-ProfileXml -Path $file.FullName
            $map.Count | Should -Be 1 -Because $file.Name
            foreach ($key in $map.Keys) {
                $split.ContainsKey($key) | Should -BeFalse -Because "$key is in more than one file"
                $split[$key] = $map[$key]
            }
        }
        @($split.Keys | Sort-Object) | Should -Be @($all.Keys | Sort-Object)
        foreach ($key in $all.Keys) {
            $split[$key] | Should -BeExactly $all[$key] -Because $key
        }
    }

    It 'global holds the Base Profile and display profiles only' {
        $names = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'profiles\global') -Filter '*.nip' -File |
                ForEach-Object { (Get-ProfileXml -Path $_.FullName).Keys })
        $names | Should -Contain 'Base Profile'
        foreach ($name in $names | Where-Object { $_ -ne 'Base Profile' }) {
            $name | Should -Match '^0x[0-9A-Fa-f]{4}:0x[0-9A-Fa-f]{4}$'
        }
    }

    It 'SETTINGS.md has a section for every profile' {
        $settings = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'SETTINGS.md'))
        foreach ($name in (Get-ProfileXml -Path (Join-Path $RepoRoot 'profiles\all-profiles.nip')).Keys) {
            $settings | Should -Match ('(?m)^### ' + [regex]::Escape($name) + '$')
        }
    }
}

Describe 'Scripts' {
    It '<Name> is plain ASCII' -ForEach $ScriptFiles {
        # Windows PowerShell 5.1 reads a file without a BOM as ANSI, so anything else would break.
        @([System.IO.File]::ReadAllBytes($Path) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }

    It '<Name> parses' -ForEach ($ScriptFiles | Where-Object { $_.Name -like '*.ps1' }) {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }

    It '<Name> shows its help with Get-Help' -ForEach $HelpFiles {
        # Without a help text Get-Help shows the syntax instead, and it finds none in a help
        # comment that starts on the line right under a "#Requires" line.
        (Get-Help -Name $Path).Synopsis.Trim() | Should -Match ('^' + [regex]::Escape($Synopsis))
    }
}
