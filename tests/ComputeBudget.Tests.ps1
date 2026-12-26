Describe 'Compute reservations' {
    BeforeAll {
        . "$PSScriptRoot/../tools/compute/ComputeBudget.ps1"
        $script:launcher = Join-Path $PSScriptRoot '../tools/compute/Invoke-ComputeJob.ps1'
    }
    BeforeEach {
        $script:request = @{ Workers = 3; WorkerLimit = 6; MemoryMiB = 1536; ReserveMiB = 512 }
        $script:memory = @{ AvailableMiB = 4096; CommitFreeMiB = 4096; PageFileFreeMiB = 256; PageFileTotalMiB = 512 }
    }

    It 'checks <Reason> independently of other resources' -ForEach @(
        @{ Key = 'AvailableMiB'; Reason = 'RAM'; Value = 2047 }
        @{ Key = 'CommitFreeMiB'; Reason = 'commit'; Value = 2047 }
        @{ Key = 'PageFileFreeMiB'; Reason = 'pagefile'; Value = 0 }
    ) {
        $memory[$Key] = $Value
        $result = Get-ComputePlan -Memory $memory -Request $request
        $result.Allowed | Should -BeFalse
        $result.Reasons | Should -Be @($Reason)
    }

    It 'accepts exact headroom without relying on a pagefile' {
        $memory.PageFileFreeMiB = $memory.PageFileTotalMiB = 0
        $memory.AvailableMiB = $memory.CommitFreeMiB = 2048
        (Get-ComputePlan -Memory $memory -Request $request).Allowed | Should -BeTrue
    }

    It 'checks WSL capacity separately and detects exhausted configured swap' {
        $guest = ConvertFrom-GuestMemory -Lines @('MemAvailable: 335872 kB', 'SwapTotal: 3145728 kB', 'SwapFree: 0 kB')
        (Get-ComputePlan -Memory $memory -Request $request -Guest $guest).Reasons | Should -Be @('WSL RAM', 'WSL swap')
        $guest = ConvertFrom-GuestMemory -Lines @('MemAvailable: 4194304 kB', 'SwapTotal: 0 kB', 'SwapFree: 0 kB')
        (Get-ComputePlan -Memory $memory -Request $request -Guest $guest).Allowed | Should -BeTrue
    }

    It 'charges only guest reservations to WSL and charges both to Windows' {
        $native = $request.Clone()
        $native.IsWsl = $false
        $guest = @{ AvailableMiB = 2048; SwapTotalMiB = 0; SwapFreeMiB = 0 }
        $result = Get-ComputePlan -Memory $memory -Request $request -Guest $guest -Active @($native)
        $result.Allowed | Should -BeTrue
        $result.ReservedMiB | Should -Be 1536
        $result.GuestReservedMiB | Should -Be 0
        $native.IsWsl = $true
        (Get-ComputePlan -Memory $memory -Request $request -Guest $guest -Active @($native)).Reasons | Should -Be @('WSL RAM')
    }

    It 'rejects incomplete counters' {
        { ConvertFrom-GuestMemory -Lines @('MemAvailable: 4194304 kB') } | Should -Throw
        Mock Get-CimInstance { [pscustomobject]@{ AvailableBytes = 1GB } }
        { Get-ComputeMemory } | Should -Throw '*memory counters*'
    }

    It 'keeps the most restrictive active budget and the largest margin' {
        $earlier = @{ Workers = 2; WorkerLimit = 4; MemoryMiB = 1536; ReserveMiB = 1025 }
        $plan = Get-ComputePlan -Memory $memory -Request $request -Active @($earlier)
        $plan.Reasons | Should -Be @('workers', 'RAM', 'commit')
        $plan.ReservedMiB | Should -Be 1536
        $plan.ReservedWorkers | Should -Be 2
    }

    It 'counts live estimates, releases the gate and never allocates from a probe' {
        Mock Get-ComputeMemory { $memory }
        $one = Request-ComputeSlot -Directory $TestDrive -Request $request
        $probe = Request-ComputeSlot -Directory $TestDrive -Request $request -CheckOnly
        $probe.Plan.Allowed | Should -BeTrue
        $probe.Lease | Should -BeNullOrEmpty
        $two = Request-ComputeSlot -Directory $TestDrive -Request $request
        $three = Request-ComputeSlot -Directory $TestDrive -Request $request
        $three.Lease | Should -BeNullOrEmpty
        $three.Plan.ReservedWorkers | Should -Be 6
        [IO.File]::Delete($one.Lease)
        $last = Request-ComputeSlot -Directory $TestDrive -Request $request -CheckOnly
        $last.Plan.ReservedWorkers | Should -Be 3
        $last.Plan.Allowed | Should -BeTrue
        [IO.File]::Delete($two.Lease)
    }

    It 'accounts for older reservations without a WSL marker in strict mode' {
        Mock Get-ComputeMemory { $memory }
        $one = Request-ComputeSlot -Directory $TestDrive -Request $request
        try {
            $probe = & {
                Set-StrictMode -Version Latest
                Request-ComputeSlot -Directory $TestDrive -Request $request -CheckOnly
            }
            $probe.Plan.GuestReservedMiB | Should -Be 1536
        }
        finally { [IO.File]::Delete($one.Lease) }
    }

    It 'fails closed on a malformed reservation and releases the lock on errors' {
        Mock Get-ComputeMemory { $memory }
        $path = Join-Path $TestDrive 'stale.lease'
        [IO.File]::WriteAllText($path, '{"Workers":-1}')
        { Request-ComputeSlot -Directory $TestDrive -Request $request } | Should -Throw '*Invalid compute reservation*'
        [IO.File]::Exists($path) | Should -BeTrue
        [IO.File]::Delete($path)
        (Request-ComputeSlot -Directory $TestDrive -Request $request -CheckOnly).Plan.Allowed | Should -BeTrue
    }

    It 'admits only one of two simultaneous requests for the whole budget' {
        $action = {
            param($Core, $Directory, $Ready)
            . $Core
            function Get-ComputeMemory {
                @{ AvailableMiB = 4096; CommitFreeMiB = 4096; PageFileFreeMiB = 0; PageFileTotalMiB = 0 }
            }
            $job = @{ Workers = 2; WorkerLimit = 2; MemoryMiB = 1024; ReserveMiB = 512 }
            if (!$Ready.SignalAndWait(10000)) { throw 'Worker rendezvous timed out.' }
            Request-ComputeSlot -Directory $Directory -Request $job
        }
        $barrier = [Threading.Barrier]::new(2)
        $runners = @([powershell]::Create(), [powershell]::Create())
        try {
            $handles = foreach ($runner in $runners) {
                $null = $runner.AddScript($action).AddArgument((Join-Path $PSScriptRoot '../tools/compute/ComputeBudget.ps1')).AddArgument($TestDrive).AddArgument($barrier)
                $runner.BeginInvoke()
            }
            $slots = foreach ($i in 0, 1) {
                $runners[$i].EndInvoke($handles[$i])
                $runners[$i].Streams.Error.Count | Should -Be 0
            }
            $slots.Count | Should -Be 2
            $granted = @($slots | Where-Object Lease)
            $granted.Count | Should -Be 1
            @($slots | Where-Object { !$_.Plan.Allowed }).Plan.Reasons | Should -Be @('workers')
            [IO.File]::Delete($granted[0].Lease)
        }
        finally {
            foreach ($runner in $runners) { $runner.Dispose() }
            $barrier.Dispose()
        }
    }

    Context 'launching commands' {
        BeforeEach {
            Mock Join-Path {
                if ($ChildPath -eq 'PowerShell/Compute/v1') { return $TestDrive }
                [IO.Path]::Combine(@($Path)[0], $ChildPath)
            }
            Mock Get-CimInstance {
                if ($ClassName -eq 'Win32_PerfRawData_PerfOS_Memory') {
                    [pscustomobject]@{ AvailableBytes = 4GB; CommitLimit = 8GB; CommittedBytes = 3GB }
                }
            }
        }

        It 'refuses a request above capacity without starting the child' {
            $marker = Join-Path $TestDrive 'unexpected'
            $sample = Join-Path $TestDrive 'should-not-run.ps1'
            Set-Content -LiteralPath $sample -Value '[IO.File]::WriteAllText($args[0], "started")'
            { & $script:launcher -Workers 1 -MemoryMiB 5000 -FilePath pwsh.exe -ArgumentList @('-NoProfile','-File',$sample,$marker) } |
                Should -Throw '*Insufficient capacity*'
            Test-Path -LiteralPath $marker | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $TestDrive 'admission.lock') | Should -BeTrue
        }

        It 'releases the reservation when the executable disappears during admission' {
            $program = Join-Path $TestDrive 'removed.exe'
            [IO.File]::WriteAllText($program, 'placeholder')
            Mock Get-CimInstance {
                [IO.File]::Delete([IO.Path]::Combine($TestDrive, 'removed.exe'))
                [pscustomobject]@{ AvailableBytes = 4GB; CommitLimit = 8GB; CommittedBytes = 3GB }
            } -ParameterFilter { $ClassName -eq 'Win32_PerfRawData_PerfOS_Memory' }
            { & $script:launcher -Workers 1 -MemoryMiB 128 -FilePath $program } |
                Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
            Test-Path -LiteralPath (Join-Path $TestDrive 'admission.lock') | Should -BeTrue
            [IO.Directory]::GetFiles($TestDrive, '*.lease').Length | Should -Be 0
        }

        It 'releases the reservation when Windows rejects an invalid executable' {
            $program = Join-Path $TestDrive 'invalid.exe'
            [IO.File]::WriteAllText($program, 'invalid executable')
            { & $script:launcher -Workers 1 -MemoryMiB 128 -FilePath $program } |
                Should -Throw -ExceptionType ([System.Management.Automation.ApplicationFailedException])
            Test-Path -LiteralPath (Join-Path $TestDrive 'admission.lock') | Should -BeTrue
            [IO.Directory]::GetFiles($TestDrive, '*.lease').Length | Should -Be 0
        }

        It 'binds worker flags, preserves literal arguments and releases a failed job' {
            $sample = Join-Path $TestDrive 'echo job.ps1'
            Set-Content -LiteralPath $sample -Value '$args.Count; $args; exit 13'
            $literal = 'text with spaces & $input'
            $output = & $script:launcher -Workers 1 -MemoryMiB 128 -FilePath pwsh.exe -ArgumentList @('-NoProfile','-File',$sample,$literal,'--option','{workers}','-{workers}')
            $LASTEXITCODE | Should -Be 13
            $output | Should -Be @('4',$literal,'--option','1','-{workers}')
            [IO.Directory]::GetFiles($TestDrive, '*.lease').Length | Should -Be 0
            Test-Path -LiteralPath (Join-Path $TestDrive 'admission.lock') | Should -BeTrue
        }

        It 'keeps empty and quoted native arguments under a legacy caller' -Skip:($PSVersionTable.PSVersion -lt [version]'7.3') {
            $PSNativeCommandArgumentPassing = 'Legacy'
            $sample = Join-Path $TestDrive 'quoted.ps1'
            Set-Content -LiteralPath $sample -Value '$args.Count; $args -join "|"'
            $output = & $script:launcher -Workers 1 -MemoryMiB 128 -FilePath pwsh.exe -ArgumentList @('-NoProfile','-File',$sample,'','x"y"z','last')
            $output | Should -Be @('3','|x"y"z|last')
            $PSNativeCommandArgumentPassing | Should -Be 'Legacy'
        }
    }
}
