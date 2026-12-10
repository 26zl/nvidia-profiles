Describe 'NVIDIA Profile Inspector download' -Tag 'Network' {
    It 'still matches the SHA-256 hash in install.ps1' {
        $text = [System.IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1'))
        $version = [regex]::Match($text, "\`$InspectorVersion = \[version\]'([\d.]+)'").Groups[1].Value
        $url = [regex]::Match($text, '\$InspectorZipUrl = "([^"]+)"').Groups[1].Value.Replace('$InspectorVersion', $version)
        $expected = [regex]::Match($text, "\`$InspectorZipSha256 = '([0-9A-F]{64})'").Groups[1].Value
        $url | Should -Match '^https://github\.com/Orbmu2k/nvidiaProfileInspector/releases/download/v\d'
        $expected | Should -Not -BeNullOrEmpty

        $zip = Join-Path $TestDrive 'nvidiaProfileInspector.zip'
        Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 120
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::OpenRead($zip)
        try {
            $actual = [System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', ''
        }
        finally {
            $stream.Dispose()
            $sha.Dispose()
        }
        $actual | Should -Be $expected
    }
}
