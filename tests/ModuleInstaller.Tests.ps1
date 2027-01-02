BeforeAll {
    Import-Module "$PSScriptRoot\..\Core\ModuleInstaller.ps1" -Force
    $script:moduleInstallerText = Get-Content "$PSScriptRoot\..\Core\ModuleInstaller.ps1" -Raw
}

Describe 'Targeted module installation' {
    BeforeEach {
        Mock Initialize-ModuleInstallationEnvironment {}
        Mock Install-Module {}
        Mock Test-ModuleInstalled { $ModuleName -eq 'PSReadLine' }
        Mock Get-Module { @() } -ParameterFilter { $ListAvailable }
        Mock Write-ModuleCacheEntry {}
    }

    It 'installs only the missing request at its minimum version for the current user' {
        Install-RequiredModule -Name PSReadLine, PSFzf

        Should -Invoke Install-Module -Exactly -Times 1
        Should -Invoke Install-Module -Exactly -Times 1 -ParameterFilter {
            $Name -eq 'PSFzf' -and $MinimumVersion -eq '2.5.0' -and $Scope -eq 'CurrentUser'
        }
    }

    It 'rejects a mixed request before preparing NuGet or probing modules' {
        { Install-RequiredModule -Name PSFzf, ArbitraryModule } | Should -Throw '*Unknown required module*'
        Should -Invoke Initialize-ModuleInstallationEnvironment -Times 0
        Should -Invoke Test-ModuleInstalled -Times 0
        Should -Invoke Install-Module -Times 0
    }

    It 'warns on a failed installation and continues with the next request' {
        Mock Install-Module { throw 'offline' } -ParameterFilter { $Name -eq 'PSFzf' }
        Mock Write-Warning {}
        Install-RequiredModule -Name PSFzf, posh-git

        Should -Invoke Write-Warning -Exactly -Times 1 -ParameterFilter { $Message -like '*PSFzf*offline*' }
        Should -Invoke Install-Module -Exactly -Times 1 -ParameterFilter { $Name -eq 'posh-git' }
    }

    It 'iterates only over explicitly requested names' {
        $script:moduleInstallerText | Should -Match 'foreach \(\$moduleName in \$Name\)'
        $script:moduleInstallerText | Should -Not -Match 'foreach \(\$module in \$requiredModules\.GetEnumerator\(\)\)'
    }

    It 'rejects modules outside the required-module allowlist before installation' {
        { Install-RequiredModule -Name ArbitraryModule } |
            Should -Throw '*Unknown required module*'
    }
}

Describe 'Test-ModuleInstalled cache' {
    BeforeEach {
        $script:previousTemp = $env:TEMP
        $env:TEMP = (New-Item -ItemType Directory -Path "$TestDrive\$([guid]::NewGuid())").FullName
        $script:PSModuleCache = $null
        $script:cache = Join-Path $env:TEMP 'PSModuleCache.json'
        $path = (New-Item -ItemType File -Path "$env:TEMP\PSFzf.psm1").FullName
        Mock Get-Module {
            [pscustomobject]@{ Version = [version]'2.6.0'; Path = $path }
        } -ParameterFilter { $ListAvailable -and $Name -eq 'PSFzf' }
    }

    AfterEach {
        $env:TEMP = $previousTemp
        $script:PSModuleCache = $null
    }

    It 'checks the minimum version on a healthy disk hit without probing' {
        @{ PSFzf = @{ Version = '2.5.0'; Path = $path } } | ConvertTo-Json | Set-Content $cache
        Test-ModuleInstalled PSFzf '2.5.0' | Should -BeTrue
        Test-ModuleInstalled PSFzf '2.5.1' | Should -BeFalse
        Should -Invoke Get-Module -Times 0 -ParameterFilter { $ListAvailable -and $Name -eq 'PSFzf' }
    }

    It 'rebuilds a <Reason> disk entry and reuses it in memory' -ForEach @(
        @{ Reason = 'stale'; Data = '{"PSFzf":{"Version":"2.5.0","Path":""}}' }
        @{ Reason = 'corrupt'; Data = '{' }
    ) {
        Set-Content $cache $Data
        Test-ModuleInstalled PSFzf '2.5.0' | Should -BeTrue
        $entry = (Get-Content $cache -Raw | ConvertFrom-Json).PSFzf
        $entry.Path | Should -Be $path
        $entry.Version | Should -Be '2.6.0'
        Test-ModuleInstalled PSFzf '2.6.0' | Should -BeTrue
        Should -Invoke Get-Module -Exactly -Times 1 -ParameterFilter { $ListAvailable -and $Name -eq 'PSFzf' }
    }
}

Describe 'Profile lazy loading' {
    It 'passes the requested module name to the installer' {
        $profileText = Get-Content "$PSScriptRoot\..\Microsoft.PowerShell_profile.ps1" -Raw

        $profileText | Should -Match 'Install-RequiredModule -Name \$Name'
        $profileText | Should -Match '& \$script:LazyLoadModule -Name \$moduleName'
    }
}
