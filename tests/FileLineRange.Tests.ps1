Describe 'Get-FileLineRange' {
    BeforeAll {
        . "$PSScriptRoot\..\Core\Utils\Get-FileLineRange.ps1"
        $script:path = Join-Path $TestDrive '[sample] file.txt'
        [IO.File]::WriteAllText($script:path, "first`r`n`n日本語`rlast")
    }

    It 'reads literal names relative to the PowerShell location and preserves empty lines' {
        Push-Location $TestDrive
        try {
            $lines = @(Get-FileLineRange '[sample] file.txt' -Skip 1 -First 2)
            $lines.Count | Should -Be 2
            $lines[0] | Should -BeExactly ''
            $lines[1] | Should -BeExactly '日本語'
        }
        finally { Pop-Location }
    }

    It 'agrees with Get-Content on a BOM-marked file and a short final window' {
        $other = Join-Path $TestDrive 'unicode.txt'
        [IO.File]::WriteAllText($other, "ñ`nß", [Text.Encoding]::Unicode)
        @(Get-FileLineRange $other -Skip 1 -First 10) | Should -Be @(Get-Content -LiteralPath $other | Select-Object -Skip 1 -First 10)
        Get-FileLineRange $script:path -Skip 3 -First 4 | Should -BeExactly 'last'
    }

    It 'handles empty files, no skip, and skips beyond EOF' {
        $empty = Join-Path $TestDrive 'empty.txt'
        [IO.File]::WriteAllText($empty, '')
        @(Get-FileLineRange $empty -First 1).Count | Should -Be 0
        Get-FileLineRange $script:path -First 1 | Should -BeExactly 'first'
        @(Get-FileLineRange $script:path -Skip 99 -First 1).Count | Should -Be 0
    }

    It 'closes the file even when the consumer stops early' {
        Get-FileLineRange $script:path -First 3 | Select-Object -First 1 | Should -BeExactly 'first'
        $handle = [IO.File]::Open($script:path, 'Open', 'ReadWrite', 'None')
        $handle.Dispose()
    }

    It 'reads an active log without blocking its writer' {
        $log = Join-Path $TestDrive 'active.log'
        $stream = [IO.File]::Open($log, 'Create', 'Write', 'ReadWrite')
        try {
            $stream.Write([Text.Encoding]::UTF8.GetBytes("header`nready`n"))
            $stream.Flush()
            Get-FileLineRange $log -Skip 1 -First 1 | Should -BeExactly 'ready'
        }
        finally { $stream.Dispose() }
    }

    It 'allows a writer to open and append while the reader is still active' {
        $log = Join-Path $TestDrive 'reader-first.log'
        # Leave another batch unread when the writer opens.
        [IO.File]::WriteAllLines($log, [string[]](1..2048))
        $lines = @(Get-FileLineRange $log -First 2048 | ForEach-Object {
            if ($_ -eq '1') {
                [IO.File]::AppendAllText($log, "appended`n")
            }
            $_
        })
        $lines.Count | Should -Be 2048
        $lines[-1] | Should -BeExactly '2048'
        [IO.File]::ReadAllLines($log)[-1] | Should -BeExactly 'appended'
    }

    It 'skips whole and partial batches and stops at the requested line' {
        $log = Join-Path $TestDrive 'batches.log'
        [IO.File]::WriteAllLines($log, [string[]](1..2100))
        Get-FileLineRange $log -Skip 1024 -First 1 | Should -BeExactly '1025'
        @(Get-FileLineRange $log -Skip 2046 -First 4) | Should -Be @('2047','2048','2049','2050')
        @(Get-FileLineRange $log -Skip 2099 -First ([int]::MaxValue)) | Should -Be @('2100')
    }

    It 'keeps line and encoding semantics when loaded directly with <Setting> set' -ForEach @(
        @{ Setting = 'Get-Content:Raw'; Value = $true }
        @{ Setting = 'Get-Content:Encoding'; Value = 'ascii' }
    ) {
        $PSDefaultParameterValues = @{ $Setting = $Value }
        Get-FileLineRange $script:path -Skip 2 -First 1 | Should -BeExactly '日本語'
        $PSDefaultParameterValues[$Setting] | Should -Be $Value
        $PSDefaultParameterValues.Count | Should -Be 1
    }

    It 'rejects invalid ranges, missing files and other providers' {
        { Get-FileLineRange $script:path -First 0 } | Should -Throw
        { Get-FileLineRange $script:path -Skip -1 -First 2 } | Should -Throw
        { Get-FileLineRange "$TestDrive\missing" -First 1 -ErrorAction Stop } | Should -Throw
        { Get-FileLineRange Env:PATH -First 1 } | Should -Throw '*filesystem*'
    }
}
