Describe 'Recursive directory listing' {
    BeforeAll {
        . "$PSScriptRoot\..\Core\System\linuxLike.ps1"
        $script:root = Join-Path $TestDrive 'mixed tree'
        foreach ($name in 'a', 'b.ps1', 'c', 'c\deep') {
            $folder = Join-Path $script:root $name
            $null = New-Item -ItemType Directory -Path $folder -Force
            Set-Content -LiteralPath (Join-Path $folder 'nested.ps1') -Value 'nested'
        }
        foreach ($file in 'z.PS1', 'a.ps1', 'b.ps1x', 'abc.txt', '[test].ps1', 'é.ps1',
            'kelvin.K', 'dotted.İ', 'script.Kts') {
            Set-Content -LiteralPath (Join-Path $script:root $file) -Value 'fixture'
        }
    }

    BeforeEach { Push-Location -LiteralPath $script:root }
    AfterEach { Pop-Location }

    It 'preserves include order and full paths for <Pattern>' -ForEach @(
        @{ Pattern = '*.ps1' }
        @{ Pattern = '*.PS1' }
        @{ Pattern = '*.txt' }
        @{ Pattern = '*.k' }
        @{ Pattern = '*.i' }
        @{ Pattern = '*.Kts' }
        @{ Pattern = '*.none' }
        @{ Pattern = '*.[pt]*' }
        @{ Pattern = '?.ps1' }
        @{ Pattern = '*.*' }
    ) {
        $expected = @(Get-ChildItem -Recurse -Include $Pattern | ForEach-Object FullName)
        $actual = @(dirs $Pattern)
        $actual.Count | Should -Be $expected.Count
        ($actual -join "\n") | Should -BeExactly ($expected -join "\n")
    }

    It 'leaves unfiltered enumeration unchanged' {
        $expected = @(Get-ChildItem -Recurse | ForEach-Object FullName)
        @(dirs) | Should -Be $expected
    }
}
