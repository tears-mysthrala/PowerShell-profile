#Requires -Version 7.0
<#
.SYNOPSIS
    Check headroom or reserve workers and memory for a foreground build.
.DESCRIPTION
    PowerShell 7 on Windows. All cooperating shells for this user share one
    budget. MemoryMiB is the estimated peak increase across the process tree.
    Pass {workers} as a separate argument to the project's worker flag. Stay in
    the foreground until all work finishes. See docs/Compute.md for recovery.
.EXAMPLE
    .\Invoke-ComputeJob.ps1 -CheckOnly -Workers 4 -MemoryMiB 4096
.EXAMPLE
    .\Invoke-ComputeJob.ps1 -MemoryMiB 2048 -Workers 3 -FilePath cargo.exe -ArgumentList @('build','--locked','--jobs','{workers}')
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$MemoryMiB,
    [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Workers,
    [ValidateRange(1, 2147483647)][int]$ReserveMiB = 1024,
    [ValidateRange(1, 65535)][int]$WorkerLimit = [Environment]::ProcessorCount,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_.-]*$')][string]$WslDistribution,
    [Parameter(Mandatory, ParameterSetName = 'Check')][switch]$CheckOnly,
    [Parameter(Mandatory, ParameterSetName = 'Run')][ValidateNotNullOrEmpty()][string]$FilePath,
    [Parameter(ParameterSetName = 'Run')][string[]]$ArgumentList = @(),
    [Parameter(ParameterSetName = 'Run')][ValidateRange(0, 86400)][int]$WaitSeconds = 0
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$PSNativeCommandArgumentPassing = 'Standard'
. "$PSScriptRoot/ComputeBudget.ps1"
if (!$IsWindows) { throw 'Invoke this script on a Windows host using PowerShell 7.' }
if ($Workers -gt $WorkerLimit -or $WorkerLimit -gt [Environment]::ProcessorCount) {
    throw 'Requested workers must fit the worker limit and available processor count.'
}
if ($WslDistribution) {
    $wsl = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'
}

if (!$CheckOnly) {
    if ($PSVersionTable.PSVersion -lt [version]'7.3') {
        foreach ($arg in $ArgumentList) {
            if (!$arg -or $arg.Contains('"')) { throw 'Empty arguments and literal quotes require PowerShell 7.3 or later.' }
        }
    }
    $commandArgs = @(
        foreach ($arg in $ArgumentList) {
            if ($arg -ceq '{workers}') { [string]$Workers } else { $arg }
        }
    )
    if ($WslDistribution) {
        if (!$FilePath.StartsWith('/')) { throw 'Use an absolute guest executable path.' }
        $program = $wsl
        $commandArgs = @('--distribution', $WslDistribution, '--cd', (Get-Location -PSProvider FileSystem).ProviderPath, '--exec', $FilePath) + $commandArgs
    }
    else {
        $app = Get-Command -Name ([WildcardPattern]::Escape($FilePath)) -CommandType Application -ErrorAction Stop | Select-Object -First 1
        if (!$app -or $app.Extension -ne '.exe' -or $app.Name -eq 'wsl.exe') {
            throw 'Use a native .exe or select a guest with -WslDistribution.'
        }
        $program = $app.Source
    }
}

$directory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PowerShell/Compute/v1'
$request = @{
    Workers = $Workers
    WorkerLimit = $WorkerLimit
    MemoryMiB = $MemoryMiB
    ReserveMiB = $ReserveMiB
    IsWsl = [bool]$WslDistribution
}
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
    $guest = $null
    if ($WslDistribution) {
        $lines = & $wsl --distribution $WslDistribution --exec /bin/cat /proc/meminfo
        if ($LASTEXITCODE -ne 0) { throw 'WSL memory probe failed.' }
        $guest = ConvertFrom-GuestMemory -Lines $lines
    }
    $slot = Request-ComputeSlot -Directory $directory -Request $request -Guest $guest -CheckOnly:$CheckOnly
    if ($CheckOnly) { return $slot.Plan }
    if ($slot.Plan.Allowed) { break }
    $left = $WaitSeconds * 1000 - $timer.ElapsedMilliseconds
    if ($left -le 0) { throw "Job not launched. Insufficient capacity: $($slot.Plan.Reasons -join ', ')." }
    Start-Sleep -Milliseconds ([math]::Min(2000L, $left))
}

$releaseLease = $false
try {
    Write-Verbose "Reserved $Workers workers and $MemoryMiB MiB after $($timer.ElapsedMilliseconds) ms. Lease $($slot.Lease)"
    # Native PowerShell invocation keeps the two pipes separate, also for
    # persistent hosts, and lets pipeline cancellation interrupt a silent child.
    & $program @commandArgs
    $result = $LASTEXITCODE
    $releaseLease = $true
}
catch [System.Management.Automation.CommandNotFoundException] {
    # Resolution can fail if the application vanished while waiting for capacity.
    $releaseLease = $_.Exception.CommandName -eq $program
    throw
}
catch [System.Management.Automation.ApplicationFailedException] {
    # Windows can reject the image, or Process.Start can reject the launch
    # options when PowerShell attempts a shell fallback for an invalid image.
    $cause = $_.Exception.InnerException
    $releaseLease = ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -in 2, 3, 193, 216, 740) -or
        ($cause -is [InvalidOperationException] -and $null -ne $cause.TargetSite -and
            $cause.TargetSite.DeclaringType -eq [Diagnostics.Process] -and $cause.TargetSite.Name -eq 'Start')
    throw
}
finally {
    # Never free an unconfirmed running child's allocation on interruption.
    if ($releaseLease) {
        Invoke-WithComputeLock -Directory $directory -Operation { [IO.File]::Delete($slot.Lease) }
    }
}
exit $result
