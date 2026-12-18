[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares variables between blocks.')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $FakeExe = Build-FakeInspector -Directory (Join-Path $TestDrive 'inspector')

    function Copy-Repository {
        $copy = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $copy | Out-Null
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'scripts'), (Join-Path $RepoRoot 'profiles') -Destination $copy -Recurse
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'SETTINGS.md') -Destination $copy
        return $copy
    }

    function Write-InspectorExport {
        # Hands out the committed all-profiles.nip the way Profile Inspector writes an export:
        # UTF-8 with a BOM, CRLF and an XML declaration that says utf-16.
        param([string[]] $Without = @())
        $document = New-Object System.Xml.XmlDocument
        $document.PreserveWhitespace = $true
        $document.Load((Join-Path $RepoRoot 'profiles\all-profiles.nip'))
        foreach ($node in @($document.DocumentElement.SelectNodes('Profile'))) {
            if ($Without -contains $node.SelectSingleNode('ProfileName').InnerText) {
                [void]$document.DocumentElement.RemoveChild($node)
            }
        }
        $text = $document.OuterXml.Replace('encoding="utf-8"', 'encoding="utf-16"').Replace("`n", "`r`n")
        $env:FAKE_NPI_EXPORT = Join-Path $TestDrive 'export.nip'
        [System.IO.File]::WriteAllText($env:FAKE_NPI_EXPORT, $text, (New-Object System.Text.UTF8Encoding $true))
    }

    function New-LockedInspector {
        # A copy of the fake Profile Inspector in a folder where this account may not create
        # files, like a winget install for all users seen from a terminal that is not elevated.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Only builds a folder for a test.')]
        param()
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath (Split-Path -Parent $FakeExe) -Destination $directory -Recurse
        $account = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = Get-Acl -LiteralPath $directory
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule $account, 'CreateFiles', 'Deny'))
        Set-Acl -LiteralPath $directory -AclObject $acl
        return (Join-Path $directory 'nvidiaProfileInspector.exe')
    }

    function Get-FileHashTable {
        param([string] $Root)
        $table = @{}
        $sha = [System.Security.Cryptography.SHA256]::Create()
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Root 'profiles') -Recurse -File) {
            $hash = $sha.ComputeHash([System.IO.File]::ReadAllBytes($file.FullName))
            $table[$file.FullName.Substring($Root.Length)] = [System.BitConverter]::ToString($hash)
        }
        $sha.Dispose()
        return $table
    }
}

AfterAll {
    foreach ($name in 'SCRIPT', 'EXPORT') {
        Remove-Item -LiteralPath "Env:\FAKE_NPI_$name" -ErrorAction SilentlyContinue
    }
}

Describe 'Export-NvidiaProfiles.ps1' {
    BeforeEach {
        $copy = Copy-Repository
        $exporter = Join-Path $copy 'scripts\Export-NvidiaProfiles.ps1'
    }

    It 'writes the same files from an export of the same profiles' {
        Write-InspectorExport
        $expected = Get-FileHashTable -Root $RepoRoot

        & $exporter -InspectorPath $FakeExe 6>$null

        $actual = Get-FileHashTable -Root $copy
        $actual.Keys | Sort-Object | Should -Be ($expected.Keys | Sort-Object)
        foreach ($key in $expected.Keys) {
            $actual[$key] | Should -Be $expected[$key] -Because $key
        }
    }

    It 'writes nothing when the driver has lost a profile' {
        Write-InspectorExport -Without 'Valheim'
        $expected = Get-FileHashTable -Root $copy

        { & $exporter -InspectorPath $FakeExe 6>$null } | Should -Throw '*driver holds less than the backup*Valheim*'
        $actual = Get-FileHashTable -Root $copy
        foreach ($key in $expected.Keys) {
            $actual[$key] | Should -Be $expected[$key] -Because $key
        }
    }

    It 'removes the file of a deleted profile with -AllowRemoval' {
        Write-InspectorExport -Without 'Valheim'

        & $exporter -InspectorPath $FakeExe -AllowRemoval 6>$null

        Test-Path -LiteralPath (Join-Path $copy 'profiles\games\Valheim.nip') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $copy 'profiles\all-profiles.nip') -Raw | Should -Not -Match 'Valheim'
    }

    It 'stops before it starts a Profile Inspector that it may not write next to' {
        Write-InspectorExport

        { & $exporter -InspectorPath (New-LockedInspector) 6>$null } | Should -Throw '*writes its export next to its executable*'
    }

    It 'passes over a Profile Inspector in PATH that it may not write next to' {
        Write-InspectorExport -Without 'Valheim'
        $savedPath = $env:PATH
        $savedLocalAppData = $env:LOCALAPPDATA
        try {
            $env:PATH = Split-Path -Parent (New-LockedInspector)
            $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            # The copy that install.ps1 downloads.
            $tools = Join-Path $env:LOCALAPPDATA 'nvidia-profiles\tools'
            New-Item -ItemType Directory -Path $tools | Out-Null
            Copy-Item -LiteralPath (Split-Path -Parent $FakeExe) -Destination (Join-Path $tools 'nvidiaProfileInspector-3.0.2.3') -Recurse

            & $exporter -AllowRemoval 6>$null
        }
        finally {
            $env:PATH = $savedPath
            $env:LOCALAPPDATA = $savedLocalAppData
        }

        Test-Path -LiteralPath (Join-Path $copy 'profiles\games\Valheim.nip') | Should -BeFalse
    }
}
