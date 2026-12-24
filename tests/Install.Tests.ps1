[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares variables between blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingInvokeExpression', '', Justification = 'Tests the "irm | iex" install.')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $Installer = Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1'
    $FakeExe = Build-FakeInspector -Directory (Join-Path $TestDrive 'inspector')
    $SavedLocalAppData = $env:LOCALAPPDATA
    Remove-Item -LiteralPath Env:\FAKE_NPI_EXPORT -ErrorAction SilentlyContinue

    $IntegratedGpu = [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_1002&DEV_13C0'; ConfigManagerErrorCode = 0; CurrentRefreshRate = $null }
    $IntegratedCard = '\\?\PCI#VEN_1002&DEV_13C0&SUBSYS_00000000&REV_C1#4&0&0041#{5b45201d-f2f2-4f3b-85bb-30ff1f953599}'
    $NvidiaCard = '\\?\PCI#VEN_10DE&DEV_2F04&SUBSYS_00000000&REV_A1#4&0&0009#{5b45201d-f2f2-4f3b-85bb-30ff1f953599}'
    # The profiles of a fork that only changed the global profile, and set no frame rate cap in it.
    $GlobalOnly = '<ArrayOfProfile><Profile><ProfileName>Base Profile</ProfileName><Executeables /><Settings>' +
        (ConvertTo-SettingXml @{ 11041231 = 1 }) + '</Settings></Profile></ArrayOfProfile>'
    # Two values of the Vertical Sync setting (11041231): "Force on" and "Use the 3D application setting".
    $VSyncForcedOn = '1199655232'
    $VSyncByGame = '1620202130'

    # Stands in for the type install.ps1 compiles to ask Windows which screens are on.
    Add-Type -TypeDefinition @'
public static class FakeDisplayQuery
{
    public static string[] Displays;

    public static string[] GetActiveDisplays()
    {
        if (Displays == null) { throw new System.InvalidOperationException("This session has no desktop."); }
        return Displays;
    }
}
'@

    function Set-VideoController {
        # Decides which graphics cards install.ps1 sees.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Only sets up a mock.')]
        param([object[]] $Controller)
        $fake = @($Controller)
        Mock Get-CimInstance { $fake }.GetNewClosure()
    }

    function Set-ActiveDisplay {
        # Decides which screens install.ps1 sees as on, each as 'refresh rate|graphics card'.
        # Without -Display, Windows cannot list them, as in a remote session.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Only sets up a mock.')]
        param([string[]] $Display)
        [FakeDisplayQuery]::Displays = $Display
        Mock Add-Type { [FakeDisplayQuery] } -ParameterFilter { $TypeDefinition }
    }

    function Invoke-Installer {
        param([hashtable] $Parameters = @{})
        $output = & $Installer -InspectorPath $FakeExe @Parameters 3>&1 6>&1
        return (@($output | ForEach-Object { "$_" }) -join "`n")
    }

    function Invoke-InstallerFromWeb {
        # Runs install.ps1 as from GitHub with parameters, with $ProfileXml as the profiles there.
        param([Parameter(Mandatory)] [string] $ProfileXml, [hashtable] $Parameters = @{})
        $served = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.nip')
        [System.IO.File]::WriteAllText($served, $ProfileXml)
        Mock Invoke-WebRequest { param($OutFile) Copy-Item -LiteralPath $served -Destination $OutFile }.GetNewClosure()
        $script = [scriptblock]::Create([System.IO.File]::ReadAllText($Installer))
        $output = & $script -InspectorPath $FakeExe @Parameters 3>&1 6>&1
        return (@($output | ForEach-Object { "$_" }) -join "`n")
    }

    function Invoke-InstallerWithoutImport {
        # Runs install.ps1 with a Profile Inspector in $Directory that is gone by the time the
        # import starts, which stands in for a declined administrator prompt.
        param([Parameter(Mandatory)] [string] $Directory)
        Copy-Item -LiteralPath (Split-Path -Parent $FakeExe) -Destination $Directory -Recurse
        $exe = Join-Path $Directory 'nvidiaProfileInspector.exe'
        Mock Copy-Item {
            param($LiteralPath, $Destination)
            Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination
            Remove-Item -LiteralPath $exe
        }.GetNewClosure() -ParameterFilter { "$Destination" -like '*backup-*.nip' }
        & $Installer -InspectorPath $exe 6>$null
    }

    function Get-ImportCount {
        if (-not (Test-Path -LiteralPath $env:FAKE_NPI_LOG)) {
            return 0
        }
        return @(Get-Content -LiteralPath $env:FAKE_NPI_LOG | Where-Object { $_ -match 'Import' }).Count
    }

    function Install-CachedInspector {
        # Puts the fake Profile Inspector where install.ps1 keeps its download, with stand-ins for the
        # other pinned files, and returns install.ps1 with the pinned hashes of those files.
        param([Parameter(Mandatory)] [string] $ToolDirectory)
        New-Item -ItemType Directory -Path $ToolDirectory -Force | Out-Null
        Copy-Item -LiteralPath $FakeExe -Destination $ToolDirectory
        Set-Content -LiteralPath (Join-Path $ToolDirectory 'nvidiaProfileInspector.exe.config') -Value '<configuration />'
        Set-Content -LiteralPath (Join-Path $ToolDirectory 'nvidiaProfileInspector.pdb') -Value 'symbols'
        Set-Content -LiteralPath (Join-Path $ToolDirectory 'Reference.xml') -Value '<Settings />'
        $text = [System.IO.File]::ReadAllText($Installer)
        foreach ($name in 'nvidiaProfileInspector.exe', 'nvidiaProfileInspector.exe.config', 'nvidiaProfileInspector.pdb', 'Reference.xml') {
            $hash = (Get-FileHash -LiteralPath (Join-Path $ToolDirectory $name) -Algorithm SHA256).Hash
            $text = $text -replace ("('" + [regex]::Escape($name) + "'\s*=\s*)'[0-9A-F]{64}'"), ('${1}''' + $hash + '''')
        }
        return $text
    }

    function Format-Setting {
        param([hashtable] $Setting)
        return (($Setting.GetEnumerator() | Sort-Object -Property Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ';')
    }
}

AfterAll {
    $env:LOCALAPPDATA = $SavedLocalAppData
    foreach ($name in 'SCRIPT', 'STATE', 'LOG', 'NOT_FOUND', 'CONFLICTS') {
        Remove-Item -LiteralPath "Env:\FAKE_NPI_$name" -ErrorAction SilentlyContinue
    }
}

Describe 'install.ps1' {
    BeforeEach {
        $run = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $run | Out-Null
        $env:LOCALAPPDATA = Join-Path $run 'appdata'
        $env:FAKE_NPI_STATE = Join-Path $run 'driver.xml'
        $env:FAKE_NPI_LOG = Join-Path $run 'calls.log'
        $env:FAKE_NPI_NOT_FOUND = '6505105'
        $env:FAKE_NPI_CONFLICTS = ''
        # A "144 Hz" monitor runs at 143.972 Hz, which WMI reports as 143.
        Set-VideoController -Controller @(
            $IntegratedGpu
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_10DE&DEV_2F04'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 143 }
        )
        Set-ActiveDisplay -Display "143.972|$NvidiaCard"
        Write-FakeDriver -Xml '<ArrayOfProfile><Profile Predefined="true"><ProfileName>Base Profile</ProfileName><Executeables /><Settings /></Profile></ArrayOfProfile>'
        $DataDir = Join-Path $env:LOCALAPPDATA 'nvidia-profiles'
    }

    It 'imports the profiles and caps the frame rate at 97% of the refresh rate' {
        $output = Invoke-Installer

        $output | Should -Match 'Frame rate cap: 140 FPS \(97% of 144 Hz, the fastest screen on the NVIDIA card\)'
        $output | Should -Match 'Done\. \d+ profiles updated\.'
        Get-ImportCount | Should -Be 1
        $base = Get-FakeDriverSetting -ProfileName 'Base Profile'
        $base['277041154'] | Should -Be '140'
        $base['277041162'] | Should -Be '140'
        $base.ContainsKey('6505105') | Should -BeFalse
        (Get-FakeDriverSetting -ProfileName 'Counter-strike 2')['11041231'] | Should -Be '1199655232'
        Get-FakeDriverProgram -ProfileName 'Counter-strike 2' | Should -Be @('cs2.exe', 'csgos2.exe')
        @(Get-ChildItem -LiteralPath $DataDir -Filter 'backup-*.nip').Count | Should -Be 1
        Get-Content -LiteralPath (Join-Path $DataDir 'install.log') -Raw | Should -Match '=== .* install ==='
    }

    It 'changes nothing on a second run' {
        Invoke-Installer | Out-Null
        $driver = Get-Content -LiteralPath $env:FAKE_NPI_STATE -Raw

        Invoke-Installer | Should -Match 'Nothing to do'
        Get-ImportCount | Should -Be 1
        Get-Content -LiteralPath $env:FAKE_NPI_STATE -Raw | Should -BeExactly $driver
    }

    It 'changes nothing with -WhatIf' {
        $driver = Get-Content -LiteralPath $env:FAKE_NPI_STATE -Raw

        Invoke-Installer -Parameters @{ WhatIf = $true } | Should -Match 'profiles change'
        Get-ImportCount | Should -Be 0
        Get-Content -LiteralPath $env:FAKE_NPI_STATE -Raw | Should -BeExactly $driver
        Test-Path -LiteralPath $DataDir | Should -BeFalse
    }

    It 'refuses a frame rate cap above 1000' {
        { Invoke-Installer -Parameters @{ FrameRateCap = 1001 } } | Should -Throw '*between 0*and 1000*'
        Test-Path -LiteralPath $env:FAKE_NPI_LOG | Should -BeFalse
    }

    It 'turns the cap off with -FrameRateCap 0' {
        Invoke-Installer -Parameters @{ FrameRateCap = 0 } | Should -Match 'Frame rate cap: off'
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['277041154'] | Should -Be '0'
    }

    It 'leaves V-Sync to each game with -NoVSync' {
        $output = Invoke-Installer -Parameters @{ NoVSync = $true }

        $output | Should -Match 'V-Sync: left to each game'
        $base = Get-FakeDriverSetting -ProfileName 'Base Profile'
        $base['11041231'] | Should -Be $VSyncByGame
        (Get-FakeDriverSetting -ProfileName 'Counter-strike 2')['11041231'] | Should -Be $VSyncByGame
        # The other settings come along as without the switch.
        $base['277041154'] | Should -Be '140'
    }

    It 'takes forced V-Sync off again with -NoVSync after an install without it' {
        Invoke-Installer | Should -Not -Match 'V-Sync'
        (Get-FakeDriverSetting -ProfileName 'Counter-strike 2')['11041231'] | Should -Be $VSyncForcedOn

        Invoke-Installer -Parameters @{ NoVSync = $true } | Should -Match 'Done\. \d+ profiles updated\.'

        (Get-FakeDriverSetting -ProfileName 'Base Profile')['11041231'] | Should -Be $VSyncByGame
        (Get-FakeDriverSetting -ProfileName 'Counter-strike 2')['11041231'] | Should -Be $VSyncByGame
        Invoke-Installer -Parameters @{ NoVSync = $true } | Should -Match 'Nothing to do'
    }

    It 'says so when the profiles hold no V-Sync setting for -NoVSync to change' {
        $profiles = '<ArrayOfProfile><Profile><ProfileName>Base Profile</ProfileName><Executeables /><Settings>' +
            (ConvertTo-SettingXml @{ 8102046 = 1 }) + '</Settings></Profile></ArrayOfProfile>'

        $output = Invoke-InstallerFromWeb -ProfileXml $profiles -Parameters @{ NoVSync = $true }

        $output | Should -Match 'hold no V-Sync setting'
        $output | Should -Not -Match 'V-Sync: left to each game'
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['8102046'] | Should -Be '1'
    }

    It 'takes the cap from the screens on the NVIDIA card, not from a faster screen on another card' {
        # A laptop: its own 180 Hz panel hangs on the integrated GPU, the monitors on the NVIDIA card.
        Set-ActiveDisplay -Display "180|$IntegratedCard", "59.951|$NvidiaCard", "143.972|$NvidiaCard"

        Invoke-Installer | Should -Match 'Frame rate cap: 140 FPS'
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['277041154'] | Should -Be '140'
    }

    It 'ignores the refresh rate of a graphics card whose screens are off' {
        # A docked laptop with its own panel off: WMI still reports the 180 Hz mode of that panel.
        Set-VideoController -Controller @(
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_1002&DEV_13C0'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 180 }
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_10DE&DEV_2F04'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 143 }
        )

        Invoke-Installer | Should -Match 'Frame rate cap: 140 FPS'
    }

    It 'takes the cap from the fastest screen in use when the NVIDIA card drives none' {
        Set-ActiveDisplay -Display "60|$IntegratedCard", "165.003|$IntegratedCard"

        Invoke-Installer | Should -Match 'Frame rate cap: 160 FPS \(97% of 165 Hz, the highest refresh rate in use\)'
    }

    It 'asks WMI for the refresh rate when Windows cannot list the screens' {
        # WMI still reports the 180 Hz mode of a laptop panel that is off.
        Set-ActiveDisplay
        Set-VideoController -Controller @(
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_1002&DEV_13C0'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 180 }
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_10DE&DEV_2F04'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 170 }
        )

        Invoke-Installer | Should -Match 'Frame rate cap: 165 FPS \(97% of 170 Hz, the fastest screen on the NVIDIA card\)'
    }

    It 'takes the cap from another graphics card when WMI has no refresh rate for the NVIDIA card' {
        Set-ActiveDisplay
        Set-VideoController -Controller @(
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_1002&DEV_13C0'; ConfigManagerErrorCode = 0; CurrentRefreshRate = 165 }
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_10DE&DEV_2F04'; ConfigManagerErrorCode = 0; CurrentRefreshRate = $null }
        )

        Invoke-Installer | Should -Match 'Frame rate cap: 160 FPS \(97% of 165 Hz, the highest refresh rate in use\)'
    }

    It 'leaves the cap alone when no refresh rate can be read' {
        Write-FakeDriver -Xml ('<ArrayOfProfile><Profile Predefined="true"><ProfileName>Base Profile</ProfileName><Executeables /><Settings>' +
            (ConvertTo-SettingXml @{ 277041154 = 60 }) + '</Settings></Profile></ArrayOfProfile>')
        Set-ActiveDisplay
        Set-VideoController -Controller @(
            $IntegratedGpu
            [pscustomobject]@{ PNPDeviceID = 'PCI\VEN_10DE&DEV_2F04'; ConfigManagerErrorCode = 0; CurrentRefreshRate = $null }
        )

        Invoke-Installer | Should -Match 'cap stays as it is'
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['277041154'] | Should -Be '60'
    }

    It 'installs profiles that hold a single profile' {
        $output = Invoke-InstallerFromWeb -ProfileXml $GlobalOnly

        $output | Should -Match 'Done\. 1 profiles updated'
        $output | Should -Not -Match 'Frame rate cap'
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['11041231'] | Should -Be '1'
    }

    It 'says so when the profiles hold no frame rate cap for -FrameRateCap to change' {
        $output = Invoke-InstallerFromWeb -ProfileXml $GlobalOnly -Parameters @{ FrameRateCap = 141 }

        $output | Should -Match 'hold no global frame rate cap'
        $output | Should -Not -Match 'Frame rate cap: 141'
        (Get-FakeDriverSetting -ProfileName 'Base Profile').ContainsKey('277041154') | Should -BeFalse
    }

    It 'undo removes every setting it imported into a driver without custom settings' {
        Invoke-Installer | Out-Null

        Invoke-Installer -Parameters @{ Undo = $true } | Should -Match 'Done\. \d+ profiles are back'
        ([xml](Get-Content -LiteralPath $env:FAKE_NPI_STATE -Raw)).SelectNodes('//ProfileSetting').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $DataDir 'undo.nip') | Should -BeFalse
        Invoke-Installer -Parameters @{ Undo = $true } | Should -Match 'Nothing to undo'
    }

    It 'undo brings back the settings and programs from before the first run' {
        Write-FakeDriver -Xml ('<ArrayOfProfile>' +
            '<Profile Predefined="true"><ProfileName>Base Profile</ProfileName><Executeables /><Settings>' +
            (ConvertTo-SettingXml @{ 277041154 = 60; 6505105 = 1; 999 = 7 }) + '</Settings></Profile>' +
            '<Profile Predefined="true"><ProfileName>Counter-strike 2</ProfileName><Executeables><string>cs2.exe</string></Executeables><Settings>' +
            (ConvertTo-SettingXml @{ 11041231 = 0; 1234 = 5 }) + '</Settings><PredefinedExecuteables><string>cs2.exe</string></PredefinedExecuteables></Profile>' +
            '<Profile Predefined="true"><ProfileName>Other Game</ProfileName><Executeables><string>other.exe</string></Executeables><Settings>' +
            (ConvertTo-SettingXml @{ 42 = 1 }) + '</Settings><PredefinedExecuteables><string>other.exe</string></PredefinedExecuteables></Profile>' +
            '</ArrayOfProfile>')

        # The second run changes the cap again; the undo record must keep the state from before the first.
        Invoke-Installer -Parameters @{ FrameRateCap = 100 } | Out-Null
        Invoke-Installer | Out-Null
        (Get-FakeDriverSetting -ProfileName 'Base Profile')['277041154'] | Should -Be '140'
        Get-FakeDriverProgram -ProfileName 'Counter-strike 2' | Should -Be @('cs2.exe', 'csgos2.exe')
        $output = Invoke-Installer -Parameters @{ Undo = $true }

        $output | Should -Match 'Pick it again in the NVIDIA App'
        Format-Setting (Get-FakeDriverSetting -ProfileName 'Base Profile') | Should -Be '277041154=60;999=7'
        Format-Setting (Get-FakeDriverSetting -ProfileName 'Counter-strike 2') | Should -Be '11041231=0;1234=5'
        Get-FakeDriverProgram -ProfileName 'Counter-strike 2' | Should -Be @('cs2.exe')
        Format-Setting (Get-FakeDriverSetting -ProfileName 'Other Game') | Should -Be '42=1'
    }

    It 'keeps no undo record of an import that never started' {
        { Invoke-InstallerWithoutImport -Directory (Join-Path $run 'inspector') } | Should -Throw

        # The run got as far as the backup, and Profile Inspector was not started for the import.
        @(Get-ChildItem -LiteralPath $DataDir -Filter 'backup-*.nip').Count | Should -Be 1
        Get-ImportCount | Should -Be 0
        Get-ChildItem -LiteralPath $DataDir -Filter 'undo*' | Should -BeNullOrEmpty
    }

    It 'puts an earlier undo record back when the import never started' {
        New-Item -ItemType Directory -Path $DataDir | Out-Null
        $undo = Join-Path $DataDir 'undo.nip'
        $reset = Join-Path $DataDir 'undo-reset.txt'
        [System.IO.File]::WriteAllText($undo, '<ArrayOfProfile />')
        [System.IO.File]::WriteAllText($reset, 'Some Game')

        { Invoke-InstallerWithoutImport -Directory (Join-Path $run 'inspector') } | Should -Throw

        @(Get-ChildItem -LiteralPath $DataDir -Filter 'backup-*.nip').Count | Should -Be 1
        Get-ImportCount | Should -Be 0
        [System.IO.File]::ReadAllText($undo) | Should -BeExactly '<ArrayOfProfile />'
        [System.IO.File]::ReadAllText($reset) | Should -BeExactly 'Some Game'
    }

    It 'reports settings the driver does not take' {
        $env:FAKE_NPI_NOT_FOUND = '6505105,8102046'

        Invoke-Installer | Should -Match 'Counter-strike 2 did not take: Maximum pre-rendered frames \(0x007BA09E\)'
    }

    It 'reports a profile whose program belongs to another profile' {
        $env:FAKE_NPI_CONFLICTS = 'cs2.exe'

        Invoke-Installer | Should -Match 'Counter-strike 2 was not imported'
        Get-FakeDriverSetting -ProfileName 'Counter-strike 2' | Should -BeNullOrEmpty
    }

    It 'stops without an NVIDIA graphics card' {
        Set-VideoController -Controller @($IntegratedGpu)

        { Invoke-Installer } | Should -Throw '*No NVIDIA graphics card*'
        Test-Path -LiteralPath $env:FAKE_NPI_LOG | Should -BeFalse
    }

    It 'refuses a Profile Inspector without a version of 3.0.2.3 or newer' {
        $unknown = Join-Path $TestDrive 'unknown.txt'
        Set-Content -LiteralPath $unknown -Value 'not a program'

        { & $Installer -InspectorPath $unknown } | Should -Throw '*is not NVIDIA Profile Inspector 3.0.2.3 or newer*'
    }

    It 'downloads Profile Inspector again when the copy in the tools folder is not the pinned one' {
        $tools = Join-Path $env:LOCALAPPDATA 'nvidia-profiles\tools\nvidiaProfileInspector-3.0.2.3'
        New-Item -ItemType Directory -Path $tools | Out-Null
        Copy-Item -LiteralPath $FakeExe -Destination $tools
        Mock Invoke-WebRequest { param($OutFile) Set-Content -LiteralPath $OutFile -Value 'not the release' }

        { & ([scriptblock]::Create([System.IO.File]::ReadAllText($Installer))) } | Should -Throw '*does not have the expected SHA-256*'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -like '*nvidiaProfileInspector.zip' }
        Test-Path -LiteralPath $env:FAKE_NPI_LOG | Should -BeFalse
    }

    It 'downloads Profile Inspector again when another file lies beside it' -TestCases @(
        @{ Extra = 'nvapi64.dll' }
        @{ Extra = 'CustomSettingNames.xml' }
    ) {
        param($Extra)
        $tools = Join-Path $env:LOCALAPPDATA 'nvidia-profiles\tools\nvidiaProfileInspector-3.0.2.3'
        $installerText = Install-CachedInspector -ToolDirectory $tools
        Set-Content -LiteralPath (Join-Path $tools $Extra) -Value 'planted'
        Mock Invoke-WebRequest { param($OutFile) Set-Content -LiteralPath $OutFile -Value 'not the release' }

        { & ([scriptblock]::Create($installerText)) } | Should -Throw '*does not have the expected SHA-256*'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -like '*nvidiaProfileInspector.zip' }
        Test-Path -LiteralPath $env:FAKE_NPI_LOG | Should -BeFalse
    }

    It 'works when piped from irm to iex' {
        $tools = Join-Path $env:LOCALAPPDATA 'nvidia-profiles\tools\nvidiaProfileInspector-3.0.2.3'
        $installerText = Install-CachedInspector -ToolDirectory $tools
        $profiles = Join-Path (Split-Path -Parent $Installer) 'profiles\all-profiles.nip'
        Mock Invoke-WebRequest {
            param($Uri, $OutFile)
            $Uri | Should -Be 'https://raw.githubusercontent.com/26zl/nvidia-profiles/main/profiles/all-profiles.nip'
            Copy-Item -LiteralPath $profiles -Destination $OutFile
        }.GetNewClosure()

        $output = @(Invoke-Expression $installerText 3>&1 6>&1 | ForEach-Object { "$_" }) -join "`n"

        $output | Should -Match 'Done\. \d+ profiles updated'
        $output | Should -Match ([regex]::Escape('To undo: & ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -Undo'))
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        Get-Variable -Name Undo, InspectorPath, DryRun -Scope Local -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}
