# Private helpers for Invoke-ComputeJob.ps1. No startup or system configuration.
function Get-ComputeMemory {
    # Use commit counters directly. Pagefile capacity is not extra physical RAM.
    $memory = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Memory -Property AvailableBytes, CommitLimit, CommittedBytes -ErrorAction Stop
    if ($null -eq $memory.AvailableBytes -or $null -eq $memory.CommittedBytes -or !$memory.CommitLimit) {
        throw 'Missing Windows memory counters.'
    }
    $free = 0L
    $total = 0L
    foreach ($file in (Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction Stop)) {
        if ($null -eq $file.AllocatedBaseSize -or $null -eq $file.CurrentUsage) {
            throw 'Missing pagefile counters.'
        }
        $total += $file.AllocatedBaseSize
        $free += ([long]$file.AllocatedBaseSize - $file.CurrentUsage)
    }
    [pscustomobject]@{
        AvailableMiB = [math]::Floor($memory.AvailableBytes / 1MB)
        CommitFreeMiB = [math]::Floor(([long]$memory.CommitLimit - $memory.CommittedBytes) / 1MB)
        PageFileTotalMiB = $total
        PageFileFreeMiB = $free
    }
}

function ConvertFrom-GuestMemory {
    param([string[]]$Lines)
    $values = @{}
    foreach ($line in $Lines) {
        if ($line -cmatch '^(MemAvailable|SwapFree|SwapTotal):\s+(\d+)\s+kB\s*$') {
            $values[$Matches[1]] = [long]$Matches[2]
        }
    }
    if ($values.Count -ne 3 -or $values.SwapFree -gt $values.SwapTotal) {
        throw 'Missing or inconsistent WSL memory counters.'
    }
    [pscustomobject]@{
        AvailableMiB = [math]::Floor($values.MemAvailable / 1024)
        SwapTotalMiB = [math]::Ceiling($values.SwapTotal / 1024)
        SwapFreeMiB = [math]::Floor($values.SwapFree / 1024)
    }
}

function Get-ComputePlan {
    param($Memory, $Guest, $Request, [object[]]$Active)
    $reserved = 0L
    $guestReserved = 0L
    $busy = 0L
    $limit = $Request.WorkerLimit
    $margin = $Request.ReserveMiB
    foreach ($job in $Active) {
        $reserved += $job.MemoryMiB
        # Older leases lack a guest flag. Count those conservatively.
        if ($job['IsWsl'] -ne $false) { $guestReserved += $job.MemoryMiB }
        $busy += $job.Workers
        $limit = [math]::Min([long]$limit, [long]$job.WorkerLimit)
        $margin = [math]::Max([long]$margin, [long]$job.ReserveMiB)
    }

    # Charge the entire estimate until exit. A job may have yet to reach its peak.
    $needed = $reserved + $Request.MemoryMiB + $margin
    $reasons = @(
        if ($busy + $Request.Workers -gt $limit) { 'workers' }
        if ($Memory.AvailableMiB -lt $needed) { 'RAM' }
        if ($Memory.CommitFreeMiB -lt $needed) { 'commit' }
        if ($Memory.PageFileTotalMiB -gt 0 -and $Memory.PageFileFreeMiB -le 0) { 'pagefile' }
        if ($null -ne $Guest) {
            if ($Guest.AvailableMiB -lt ($guestReserved + $Request.MemoryMiB + $margin)) { 'WSL RAM' }
            if ($Guest.SwapTotalMiB -gt 0 -and $Guest.SwapFreeMiB -le 0) { 'WSL swap' }
        }
    )
    [pscustomobject]@{
        Allowed = $reasons.Count -eq 0
        Reasons = $reasons
        HostMemory = $Memory
        GuestMemory = $Guest
        RequestedMiB = $Request.MemoryMiB
        ReservedMiB = $reserved
        GuestReservedMiB = $guestReserved
        ReserveMiB = $margin
        RequestedWorkers = $Request.Workers
        ReservedWorkers = $busy
        WorkerLimit = $limit
    }
}

function Invoke-WithComputeLock {
    param([string]$Directory, [scriptblock]$Operation)
    # Serialize snapshot + admission across independent shells and user sessions.
    # The lock closes on process exit. Never retire an interrupted job by age.
    $null = [IO.Directory]::CreateDirectory($Directory)
    $gate = [IO.Path]::Combine($Directory, 'admission.lock')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            $lock = [IO.File]::Open($gate, 'OpenOrCreate', 'ReadWrite', 'None')
            break
        }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -ne 32 -or $timer.Elapsed.TotalSeconds -ge 10) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
    try { & $Operation }
    finally { $lock.Dispose() }
}

function Request-ComputeSlot {
    param([string]$Directory, $Request, $Guest, [switch]$CheckOnly)
    Invoke-WithComputeLock -Directory $Directory -Operation {
        $jobs = foreach ($path in [IO.Directory]::GetFiles($Directory, '*.lease')) {
            $job = [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
            if ($job -isnot [Collections.IDictionary] -or ($job.Contains('IsWsl') -and $job['IsWsl'] -isnot [bool])) {
                throw "Invalid compute reservation. Reconcile $path before continuing."
            }
            foreach ($key in 'Workers', 'WorkerLimit', 'MemoryMiB', 'ReserveMiB') {
                if ($job[$key] -isnot [long] -or $job[$key] -lt 1 -or $job[$key] -gt [int]::MaxValue) {
                    throw "Invalid compute reservation. Reconcile $path before continuing."
                }
            }
            $job
        }
        $plan = Get-ComputePlan -Memory (Get-ComputeMemory) -Guest $Guest -Request $Request -Active $jobs
        $lease = $null
        if ($plan.Allowed -and !$CheckOnly) {
            $lease = [IO.Path]::Combine($Directory, "$PID-$([guid]::NewGuid().ToString('N')).lease")
            [IO.File]::WriteAllText($lease, ($Request | ConvertTo-Json -Compress))
        }
        [pscustomobject]@{ Plan = $plan; Lease = $lease }
    }
}
