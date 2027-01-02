BeforeAll {
    # Load only the definition, without starting the interactive profile.
    $profileText = Get-Content "$PSScriptRoot\..\Microsoft.PowerShell_profile.ps1" -Raw
    $functionAst = [scriptblock]::Create($profileText).Ast.Find(
        { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-CachedToolInit' },
        $true
    )
    . ([scriptblock]::Create($functionAst.Extent.Text))
}

Describe 'Initialize-CachedToolInit' {
    BeforeEach {
        $ProfileDir = Join-Path $TestDrive ([guid]::NewGuid())
        $config = New-Item -ItemType Directory -Path "$ProfileDir\Config" -Force
        $script:cachePath = Join-Path $config 'fixture.ps1'
        $script:metaPath = Join-Path $config 'fixture.meta.clixml'
        # Get-Command resolves this file but never needs to run it.
        $tool = New-Item -ItemType File -Path "$ProfileDir\tool.exe"
        $settings = New-Item -ItemType File -Path "$ProfileDir\settings.toml"
        $state = @{ Calls = 0 }
        $script:params = @{
            ToolName = $tool.FullName
            ConfigPath = $settings.FullName
            CacheBaseName = 'fixture'
            InitCommand = {
                $state.Calls++
                "'generation-$($state.Calls)'"
            }
        }
    }

    It 'creates a missing cache and runs the cached script on the next call' {
        $params.Remove('ConfigPath')
        Initialize-CachedToolInit @params | Should -Be 'generation-1'
        $cachePath | Should -Exist
        (Import-Clixml $metaPath).ToolExe | Should -Be $tool.FullName
        Initialize-CachedToolInit @params | Should -Be 'generation-1'
        $state.Calls | Should -Be 1
    }

    It 'regenerates once after <Change>' -ForEach @(
        @{ Change = 'binary timestamp change'; Mutate = { $tool.LastWriteTime = $tool.LastWriteTime.AddMinutes(-1) } }
        @{ Change = 'binary relocation'; Mutate = { $params.ToolName = (Move-Item $tool "$ProfileDir\other.exe" -PassThru).FullName } }
        @{ Change = 'configuration edit'; Mutate = { $settings.LastWriteTime = $settings.LastWriteTime.AddMinutes(1) } }
        @{ Change = 'configuration relocation'; Mutate = { $params.ConfigPath = (Move-Item $settings "$ProfileDir\other.toml" -PassThru).FullName } }
        @{ Change = 'configuration removal'; Mutate = { Remove-Item -LiteralPath $settings.FullName } }
        @{ Change = 'missing script'; Mutate = { Remove-Item -LiteralPath $cachePath } }
        @{ Change = 'missing metadata'; Mutate = { Remove-Item -LiteralPath $metaPath } }
        @{ Change = 'corrupt metadata'; Mutate = { Set-Content $metaPath '<broken' } }
        @{ Change = 'obsolete metadata'; Mutate = {
            $meta = Import-Clixml $metaPath
            $meta.CacheFormatVersion = 0
            $meta | Export-Clixml $metaPath
        } }
    ) {
        Initialize-CachedToolInit @params | Should -Be 'generation-1'
        Initialize-CachedToolInit @params | Should -Be 'generation-1'
        & $Mutate
        Initialize-CachedToolInit @params | Should -Be 'generation-2'
        Initialize-CachedToolInit @params | Should -Be 'generation-2'
        $state.Calls | Should -Be 2
    }

    It 'falls back to live initialization when the cached script cannot parse' {
        Initialize-CachedToolInit @params | Should -Be 'generation-1'
        Set-Content $cachePath 'if ('
        Initialize-CachedToolInit @params | Should -Be 'generation-2'
    }
}
